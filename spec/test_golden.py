"""Tests for the golden model. Run: python3 -m pytest spec (or python3 spec/test_golden.py)."""

import unittest

from golden import (
    ERROR_CASES,
    Case,
    addrs_valid,
    checksum,
    dims_valid,
    firmware_cases,
    matvec,
)


class GoldenTest(unittest.TestCase):
    def test_extremes(self):
        cases = firmware_cases()
        self.assertEqual(matvec(cases[0]), [131072] * 8)
        self.assertEqual(matvec(cases[1]), [-130048] * 8)
        self.assertEqual(matvec(cases[2]), [0] * 8)

    def test_cols_limit_ignores_tail(self):
        row = (1, 2, 3, 4, 100, 100, 100, 100)
        case = Case(1, 4, tuple([row] * 8), (1, 1, 1, 1, 9, 9, 9, 9))
        self.assertEqual(matvec(case), [10])

    def test_known_small(self):
        mat = tuple([(2, -3, 0, 0, 0, 0, 0, 0)] * 8)
        case = Case(2, 2, mat, (5, 7, 0, 0, 0, 0, 0, 0))
        self.assertEqual(matvec(case), [-11, -11])

    def test_invalid_dims_raise(self):
        with self.assertRaises(ValueError):
            matvec(Case(0, 1, tuple([tuple([0] * 8)] * 8), tuple([0] * 8)))

    def test_validity_rules(self):
        self.assertTrue(dims_valid(1, 8))
        self.assertFalse(dims_valid(9, 1))
        self.assertTrue(addrs_valid(0, 4, 8))
        self.assertFalse(addrs_valid(0, 4, 9))

    def test_error_cases_are_errors(self):
        for rows, cols, mo, vo, do in ERROR_CASES:
            self.assertFalse(dims_valid(rows, cols) and addrs_valid(mo, vo, do))

    def test_checksum_order_sensitive(self):
        self.assertNotEqual(checksum([1, 2]), checksum([2, 1]))
        self.assertEqual(checksum([]), 0)
        self.assertEqual(checksum([-1]), 0xFFFFFFFF)


if __name__ == "__main__":
    unittest.main()
