"""Tests for the golden model. Run: python3 -m unittest discover -s spec."""

import random
import unittest

from golden import (
    DMA_LIMIT,
    ERR_BAD_DIM,
    ERR_BUS,
    ERR_MISALIGNED,
    ERR_NOT_OWNED,
    OWN,
    SENTINEL,
    STATUS_DONE,
    STATUS_ERR,
    Case,
    build_chain,
    checksum,
    dims_valid,
    error_scenarios,
    firmware_cases,
    matvec,
    run_chain,
    split_bursts,
    unit_scenarios,
)


def by_name(name):
    return next(s for s in error_scenarios() if s.name == name)


class MatvecTest(unittest.TestCase):
    def test_extremes(self):
        cases = firmware_cases()
        self.assertEqual(matvec(cases[0]), [131072] * 8)
        self.assertEqual(matvec(cases[1]), [-130048] * 8)
        self.assertEqual(matvec(cases[2]), [0] * 8)

    def test_cols_limit_ignores_tail(self):
        row = (1, 2, 3, 4, 100, 100, 100, 100)
        case = Case(1, 4, tuple([row] * 8), (1, 1, 1, 1, 9, 9, 9, 9))
        self.assertEqual(matvec(case), [10])

    def test_invalid_dims(self):
        self.assertFalse(dims_valid(9, 1))
        with self.assertRaises(ValueError):
            matvec(Case(0, 1, tuple([tuple([0] * 8)] * 8), tuple([0] * 8)))

    def test_checksum_order_sensitive(self):
        self.assertNotEqual(checksum([1, 2]), checksum([2, 1]))
        self.assertEqual(checksum([-1]), 0xFFFFFFFF)


class BurstTest(unittest.TestCase):
    def test_split_at_4k_and_16_beats(self):
        self.assertEqual(split_bursts(0x0FF8, 5), [(0x0FF8, 2), (0x1000, 3)])
        self.assertEqual(split_bursts(0x2000, 20), [(0x2000, 16), (0x2040, 4)])
        self.assertEqual(split_bursts(0x1FFC, 1), [(0x1FFC, 1)])

    def test_no_burst_crosses_a_page(self):
        rng = random.Random(1)
        for _ in range(2000):
            addr, n = 4 * rng.randint(0, 0x3FFF), rng.randint(1, 40)
            bursts = split_bursts(addr, n)
            self.assertEqual(sum(b for _, b in bursts), n)
            for start, beats in bursts:
                self.assertLessEqual(beats, 16)
                self.assertEqual(start // 4096, (start + 4 * beats - 1) // 4096)


class ChainTest(unittest.TestCase):
    def test_valid_chain_results_and_write_back(self):
        rng = random.Random(3)
        cases = firmware_cases()[:4]
        sc = build_chain(rng, cases, cross_prob=0.5)
        res, mem = run_chain(sc.mem, sc.desc)
        self.assertEqual((res.status, res.done_count), (STATUS_DONE, 4))
        d = sc.desc
        for case in cases:
            ctl, dst = mem[d], mem[d + 12]
            self.assertEqual(ctl & OWN, 0)
            self.assertEqual(ctl >> 24, 0)
            got = [mem[dst + 4 * r] for r in range(case.rows)]
            self.assertEqual(got, [y & 0xFFFFFFFF for y in matvec(case)])
            d = mem[d + 16]

    def test_error_codes_and_addresses(self):
        expect = {
            "bad_rows_0": ERR_BAD_DIM,
            "bad_cols_9": ERR_BAD_DIM,
            "not_owned": ERR_NOT_OWNED,
            "mat_misaligned": ERR_MISALIGNED,
            "vec_misaligned": ERR_MISALIGNED,
            "dst_misaligned": ERR_MISALIGNED,
            "next_misaligned": ERR_MISALIGNED,
            "mat_bus_error": ERR_BUS,
            "vec_bus_error": ERR_BUS,
            "dst_bus_error": ERR_BUS,
            "next_bus_error": ERR_BUS,
            "mat_split_second_half": ERR_BUS,
            "first_desc_bus_error": ERR_BUS,
            "first_desc_misaligned": ERR_MISALIGNED,
            "dst_split_second_half": ERR_BUS,
            "desc_split_second_half": ERR_BUS,
            "vec_split": None,       # split cases that succeed, kept as regressions
            "desc_split_ok": None,
        }
        for sc in error_scenarios():
            res, _ = run_chain(sc.mem, sc.desc)
            if expect[sc.name] is None:
                self.assertEqual(res.status, STATUS_DONE, sc.name)
                continue
            self.assertEqual(res.status, STATUS_ERR, sc.name)
            self.assertEqual(res.err_code, expect[sc.name], sc.name)
        for name in ("dst_split_second_half", "desc_split_second_half"):
            self.assertEqual(run_chain(by_name(name).mem, by_name(name).desc)[0].err_addr,
                             DMA_LIMIT, name)
        self.assertEqual(run_chain(by_name("mat_split_second_half").mem,
                                   by_name("mat_split_second_half").desc)[0].err_addr, DMA_LIMIT)
        self.assertEqual(run_chain({}, 0x3_0000)[0].err_addr, 0x3_0000)
        self.assertEqual(run_chain(by_name("next_misaligned").mem,
                                   by_name("next_misaligned").desc)[0].err_addr, 0x6006)

    def test_error_mid_chain_keeps_earlier_results_and_dst(self):
        sc = by_name("mat_bus_error")
        res, mem = run_chain(sc.mem, sc.desc)
        self.assertEqual(res.done_count, 2)
        d2 = mem[mem[sc.desc + 16] + 16]
        self.assertEqual(mem[d2] >> 24, ERR_BUS)
        self.assertEqual(mem[d2] & OWN, 0)
        self.assertEqual(mem[mem[d2 + 12]], SENTINEL)  # nothing written to DST

    def test_not_owned_writes_nothing(self):
        sc = by_name("not_owned")
        res, mem = run_chain(sc.mem, sc.desc)
        d2 = mem[mem[sc.desc + 16] + 16]
        self.assertEqual(mem[d2], sc.mem[d2])
        self.assertNotIn("w", [k for k, a, _ in res.bursts if a == d2])

    def test_scenarios_are_deterministic(self):
        a = [(s.name, s.desc, sorted(s.mem.items())) for s in unit_scenarios(20)]
        b = [(s.name, s.desc, sorted(s.mem.items())) for s in unit_scenarios(20)]
        self.assertEqual(a, b)


if __name__ == "__main__":
    unittest.main()
