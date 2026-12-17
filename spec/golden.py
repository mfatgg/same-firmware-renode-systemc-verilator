"""Golden model of the MVU (see spec/mvu.md) and the shared test vectors.

Pure functions only; gen_vectors.py does the file output.
"""

from dataclasses import dataclass
import random

MAX_DIM = 8
ROW_STRIDE = 8


@dataclass(frozen=True)
class Case:
    """One MVU job: an 8x8 int8 matrix buffer, an 8-entry vector and the dims."""

    rows: int
    cols: int
    mat: tuple[tuple[int, ...], ...]  # 8 rows of 8 int8
    vec: tuple[int, ...]  # 8 int8


def dims_valid(rows: int, cols: int) -> bool:
    return 1 <= rows <= MAX_DIM and 1 <= cols <= MAX_DIM


def addrs_valid(mat_addr: int, vec_addr: int, dst_addr: int) -> bool:
    return all(a % 4 == 0 for a in (mat_addr, vec_addr, dst_addr))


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


def _filled(value: int) -> Case:
    row = tuple([value] * 8)
    return Case(8, 8, tuple([row] * 8), tuple([value] * 8))


def _random_case(rng: random.Random, rows: int, cols: int) -> Case:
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
        _random_case(rng, 1, 1),
        _random_case(rng, 8, 1),
        _random_case(rng, 1, 8),
    ]
    for rows, cols in [(8, 8), (3, 5), (5, 3), (7, 2), (2, 7), (4, 4)]:
        cases.append(_random_case(rng, rows, cols))
    return cases


# Error cases: (rows, cols, mat_offset, vec_offset, dst_offset); offsets add to
# aligned buffer addresses in the firmware.
ERROR_CASES = [
    (0, 4, 0, 0, 0),
    (4, 0, 0, 0, 0),
    (9, 4, 0, 0, 0),
    (4, 9, 0, 0, 0),
    (4, 4, 1, 0, 0),
    (4, 4, 0, 2, 0),
    (4, 4, 0, 0, 3),
]
