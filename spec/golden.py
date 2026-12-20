"""Golden model of the MVU v2 (see spec/mvu.md) and the shared test data.

Pure functions only; gen_vectors.py does the file output. The chain model is the
executable form of the spec: the SystemC and SystemVerilog tests compare against
scenarios produced here, including the exact sequence of bus bursts.
"""

from dataclasses import dataclass, field
import random

MAX_DIM = 8
ROW_STRIDE = 8
DMA_LIMIT = 0x1_0000  # SRAM size; the interconnect answers DECERR at and above it
MAX_BEATS = 16
PAGE = 4096
OWN = 1 << 31

STATUS_DONE, STATUS_ERR, STATUS_ABORTED = 2, 4, 8
ERR_NONE, ERR_BAD_DIM, ERR_MISALIGNED, ERR_BUS, ERR_NOT_OWNED = 0, 1, 2, 3, 4


@dataclass(frozen=True)
class Case:
    """One MVU job: an 8x8 int8 matrix buffer, an 8-entry vector and the dims."""

    rows: int
    cols: int
    mat: tuple[tuple[int, ...], ...]  # 8 rows of 8 int8
    vec: tuple[int, ...]  # 8 int8


def dims_valid(rows: int, cols: int) -> bool:
    return 1 <= rows <= MAX_DIM and 1 <= cols <= MAX_DIM


def matvec(case: Case) -> list[int]:
    """Return y (int32 values) for a valid case."""
    if not dims_valid(case.rows, case.cols):
        raise ValueError("invalid dims")
    return [
        sum(case.mat[r][c] * case.vec[c] for c in range(case.cols))
        for r in range(case.rows)
    ]


def checksum(values: list[int]) -> int:
    """Order-sensitive 32-bit checksum, same as fw/main.c."""
    acc = 0
    for v in values:
        acc = ((acc << 5) | (acc >> 27)) & 0xFFFFFFFF
        acc ^= v & 0xFFFFFFFF
    return acc


def sext8(b: int) -> int:
    return b - 256 if b & 0x80 else b


def pack_bytes(values: list[int]) -> list[int]:
    """int8 values (multiple of 4) -> little-endian 32-bit words."""
    words = []
    for i in range(0, len(values), 4):
        w = 0
        for k in range(4):
            w |= (values[i + k] & 0xFF) << (8 * k)
        words.append(w)
    return words


def split_bursts(addr: int, nwords: int) -> list[tuple[int, int]]:
    """Split a word access into (start, beats) bursts: max 16 beats, no 4 KB crossing."""
    bursts = []
    while nwords > 0:
        to_page_end = (PAGE - addr % PAGE) // 4
        beats = min(nwords, MAX_BEATS, to_page_end)
        bursts.append((addr, beats))
        addr += 4 * beats
        nwords -= beats
    return bursts


# ---- chain model -----------------------------------------------------------------


@dataclass
class Result:
    status: int = 0
    err_code: int = ERR_NONE
    err_addr: int = 0
    done_count: int = 0
    bursts: list[tuple[str, int, int]] = field(default_factory=list)  # (r|w, addr, beats)


class _BusError(Exception):
    def __init__(self, addr: int):
        super().__init__(hex(addr))
        self.addr = addr


class _Bus:
    """Word memory behind the interconnect rules of the spec; records every burst."""

    def __init__(self, mem: dict[int, int], result: Result):
        self.mem = mem
        self.result = result

    def read(self, addr: int, nwords: int) -> list[int]:
        out = []
        for start, beats in split_bursts(addr, nwords):
            self.result.bursts.append(("r", start, beats))
            if start >= DMA_LIMIT:
                raise _BusError(start)
            out += [self.mem.get(start + 4 * i, 0) for i in range(beats)]
        return out

    def write(self, addr: int, words: list[int]) -> None:
        pos = 0
        for start, beats in split_bursts(addr, len(words)):
            self.result.bursts.append(("w", start, beats))
            if start >= DMA_LIMIT:
                raise _BusError(start)
            for i in range(beats):
                self.mem[start + 4 * i] = words[pos + i] & 0xFFFFFFFF
            pos += beats


def run_chain(mem: dict[int, int], desc: int, max_desc: int = 64) -> tuple[Result, dict[int, int]]:
    """Run a chain from `desc` on a copy of `mem`. Returns (result, final memory)."""
    mem = dict(mem)
    res = Result()
    bus = _Bus(mem, res)

    def fail(code: int, addr: int) -> tuple[Result, dict[int, int]]:
        res.status, res.err_code, res.err_addr = STATUS_ERR, code, addr
        return res, mem

    for _ in range(max_desc):
        if desc % 4:
            return fail(ERR_MISALIGNED, desc)
        try:
            ctl, mat, vec, dst, nxt = bus.read(desc, 5)
        except _BusError as e:
            return fail(ERR_BUS, e.addr)
        if not ctl & OWN:
            return fail(ERR_NOT_OWNED, desc)
        rows, cols = ctl & 0xF, (ctl >> 8) & 0xF

        def write_back(code: int) -> None:
            bus.write(desc, [(ctl & 0x0F0F) | (code << 24)])

        if not dims_valid(rows, cols):
            write_back(ERR_BAD_DIM)
            return fail(ERR_BAD_DIM, desc)
        for a in (mat, vec, dst):
            if a % 4:
                write_back(ERR_MISALIGNED)
                return fail(ERR_MISALIGNED, a)
        try:
            mwords = bus.read(mat, 2 * rows)
            vwords = bus.read(vec, 2)
            vbytes = [sext8((vwords[c // 4] >> (8 * (c % 4))) & 0xFF) for c in range(8)]
            y = []
            for r in range(rows):
                row = mwords[2 * r: 2 * r + 2]
                y.append(sum(sext8((row[c // 4] >> (8 * (c % 4))) & 0xFF) * vbytes[c]
                             for c in range(cols)))
            bus.write(dst, y)
        except _BusError as e:
            write_back(ERR_BUS)
            return fail(ERR_BUS, e.addr)
        write_back(ERR_NONE)
        res.done_count += 1
        if nxt == 0:
            res.status = STATUS_DONE
            return res, mem
        desc = nxt
    raise ValueError("chain too long (loop?)")


# ---- jobs and scenarios ---------------------------------------------------------------


def case_words(case: Case) -> tuple[list[int], list[int]]:
    """Matrix (16 words) and vector (2 words) of a case as memory words."""
    mat = pack_bytes([v for row in case.mat for v in row])
    return mat, pack_bytes(list(case.vec))


def descriptor(rows: int, cols: int, mat: int, vec: int, dst: int, nxt: int, own: bool = True) -> list[int]:
    ctl = (rows & 0xF) | ((cols & 0xF) << 8) | (OWN if own else 0)
    return [ctl, mat, vec, dst, nxt]


def _filled(value: int) -> Case:
    row = tuple([value] * 8)
    return Case(8, 8, tuple([row] * 8), tuple([value] * 8))


def random_case(rng: random.Random, rows: int, cols: int) -> Case:
    mat = tuple(tuple(rng.randint(-128, 127) for _ in range(8)) for _ in range(8))
    vec = tuple(rng.randint(-128, 127) for _ in range(8))
    return Case(rows, cols, mat, vec)


def firmware_cases(seed: int = 2026) -> list[Case]:
    """Fixed list used by the firmware: edge cases first, then random sizes."""
    rng = random.Random(seed)
    cases = [
        _filled(-128),  # largest positive result: 8 * 16384
        Case(8, 8, tuple([tuple([127] * 8)] * 8), tuple([-128] * 8)),  # most negative
        _filled(0),
        random_case(rng, 1, 1),
        random_case(rng, 8, 1),
        random_case(rng, 1, 8),
    ]
    for rows, cols in [(8, 8), (3, 5), (5, 3), (7, 2), (2, 7), (4, 4)]:
        cases.append(random_case(rng, rows, cols))
    return cases


SENTINEL = 0x5A5A5A5A


@dataclass
class Scenario:
    name: str
    desc: int
    mem: dict[int, int]


class _Layout:
    """Places objects in the DMA window; can force an object across a 4 KB boundary."""

    def __init__(self, rng: random.Random, base: int = 0x4000, top: int = DMA_LIMIT):
        self.rng, self.cursor, self.top = rng, base, top

    def place(self, nwords: int, cross_page: bool = False) -> int:
        self.cursor += 4 * self.rng.randint(0, 8)
        if cross_page and nwords > 1:
            boundary = (self.cursor // PAGE + 1) * PAGE
            if boundary - 4 * (nwords - 1) < self.cursor:
                boundary += PAGE  # stepping back would overlap the previous object
            self.cursor = boundary - 4 * self.rng.randint(1, nwords - 1)
        addr = self.cursor
        self.cursor += 4 * nwords
        if self.cursor > self.top:
            raise ValueError("layout overflow")
        return addr


def build_chain(rng: random.Random, cases: list[Case], cross_prob: float = 0.0,
                base: int = 0x4000) -> Scenario:
    """A valid chain of `cases`; objects cross 4 KB boundaries with `cross_prob`."""
    lay = _Layout(rng, base)
    mem: dict[int, int] = {}
    descs = [lay.place(5, rng.random() < cross_prob) for _ in cases]
    for i, case in enumerate(cases):
        mwords, vwords = case_words(case)
        mat = lay.place(2 * case.rows, rng.random() < cross_prob)
        vec = lay.place(2, rng.random() < cross_prob)
        dst = lay.place(case.rows, rng.random() < cross_prob)
        for k in range(2 * case.rows):
            mem[mat + 4 * k] = mwords[k]
        mem[vec], mem[vec + 4] = vwords
        for k in range(case.rows):
            mem[dst + 4 * k] = SENTINEL
        nxt = descs[i + 1] if i + 1 < len(cases) else 0
        for k, w in enumerate(descriptor(case.rows, case.cols, mat, vec, dst, nxt)):
            mem[descs[i] + 4 * k] = w
    return Scenario("chain", descs[0], mem)


def _patched(sc: Scenario, name: str, index: int, field_no: int, value: int) -> Scenario:
    """Copy of a chain scenario with word `field_no` of descriptor `index` replaced."""
    mem = dict(sc.mem)
    d = sc.desc
    for _ in range(index):
        d = mem[d + 16]
    mem[d + 4 * field_no] = value & 0xFFFFFFFF
    return Scenario(name, sc.desc, mem)


def error_scenarios(seed: int = 11) -> list[Scenario]:
    """One scenario per error path, most in the middle of a 4-descriptor chain."""
    rng = random.Random(seed)
    cases = [random_case(rng, 4, 6) for _ in range(4)]
    base = build_chain(rng, cases)

    def ctl(rows: int, cols: int, own: bool = True) -> int:
        return descriptor(rows, cols, 0, 0, 0, 0, own)[0]

    out = [
        _patched(base, "bad_rows_0", 2, 0, ctl(0, 4)),
        _patched(base, "bad_cols_9", 2, 0, ctl(4, 9)),
        _patched(base, "not_owned", 2, 0, ctl(4, 6, own=False)),
        _patched(base, "mat_misaligned", 2, 1, base.mem[base.mem[base.mem[base.desc + 16] + 16] + 4] + 1),
        _patched(base, "vec_misaligned", 2, 2, 0x6002),
        _patched(base, "dst_misaligned", 2, 3, 0x6003),
        _patched(base, "next_misaligned", 1, 4, 0x6006),
        _patched(base, "mat_bus_error", 2, 1, 0x2000_0000),
        _patched(base, "vec_bus_error", 2, 2, 0x1_0000),
        _patched(base, "dst_bus_error", 2, 3, 0x8000_0000),
        _patched(base, "next_bus_error", 1, 4, 0x1_2340),
        # matrix of 8 rows starting 8 bytes below the end of SRAM: the 4 KB split puts
        # the second burst at 0x10000, so the error address is exactly 0x10000
        _patched(_patched(base, "mat_split_second_half", 2, 0, ctl(8, 8)),
                 "mat_split_second_half", 2, 1, DMA_LIMIT - 8),
    ]
    out.append(_patched(_patched(base, "dst_split_second_half", 2, 0, ctl(4, 6)),
                        "dst_split_second_half", 2, 3, DMA_LIMIT - 8))
    out.append(_patched(base, "vec_split", 2, 2, 0x4FFC))
    m = dict(base.mem); d1 = m[base.desc + 16]
    for k in range(4): m[0xFFF0 + 4 * k] = m.get(d1 + 4 * k, 0)
    m[base.desc + 16] = 0xFFF0
    out.append(Scenario("desc_split_second_half", base.desc, m))
    m2 = dict(base.mem)
    for k in range(5): m2[0xFFC + 4 * k] = m2.get(d1 + 4 * k, 0)
    m2[base.desc + 16] = 0xFFC
    out.append(Scenario("desc_split_ok", base.desc, m2))
    out.append(Scenario("first_desc_bus_error", 0x3_0000, {}))
    out.append(Scenario("first_desc_misaligned", base.desc + 2, dict(base.mem)))
    return out


def unit_scenarios(n_random: int, seed: int = 7) -> list[Scenario]:
    """Scenarios for the SystemC and SV unit tests: single jobs, chains, 4 KB splits, errors."""
    rng = random.Random(seed)
    out = []
    for i, case in enumerate(firmware_cases()):
        sc = build_chain(rng, [case])
        sc.name = f"fw_case_{i:02d}"
        out.append(sc)
    whole = build_chain(rng, firmware_cases())
    whole.name = "fw_chain"
    out.append(whole)
    for i in range(n_random):
        n = rng.randint(1, 6)
        cases = [random_case(rng, rng.randint(1, 8), rng.randint(1, 8)) for _ in range(n)]
        base = rng.choice([0x1000, 0x4000, 0x6000])
        try:
            sc = build_chain(rng, cases, cross_prob=0.3, base=base)
        except ValueError:  # page jumps ran past the end of SRAM: same jobs, packed
            sc = build_chain(rng, cases, cross_prob=0.0, base=base)
        sc.name = f"random_{i:03d}"
        out.append(sc)
    out += error_scenarios()
    return out
