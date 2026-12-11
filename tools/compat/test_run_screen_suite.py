# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Unit tests for the console-screen reader; no ROM or core is needed."""

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from run_screen_suite import classify, decode  # noqa: E402


class ClassifyTests(unittest.TestCase):
    def test_reference_suite_lines_pass(self):
        verdict = classify(["HBL DMA: PASS 993", "pass:  2", "total: 6"])
        self.assertEqual(verdict["status"], "fail")
        self.assertEqual((verdict["passed"], verdict["total"]), (2, 6))

    def test_all_pass_line(self):
        verdict = classify(["BIOS 01: PASS", "Total: 12/12"])
        self.assertEqual(verdict["status"], "pass")
        self.assertEqual(verdict["failures"], [])

    def test_fail_line_wins_over_counts(self):
        verdict = classify(["DMA LATCH 2: FAIL 0x1badf00d", "Total: 1/4"])
        self.assertEqual(verdict["status"], "fail")
        self.assertEqual(len(verdict["failures"]), 1)

    def test_menu_without_results_is_undetermined(self):
        self.assertEqual(
            classify(["Mode 0", "Sprite", "DISPSTAT"])["status"], "undetermined"
        )


class DecodeTests(unittest.TestCase):
    def test_unknown_glyphs_become_question_marks(self):
        cells = [[b"\x01" * 8] * 8]
        self.assertEqual(decode(cells, {}), ["????????"])


if __name__ == "__main__":
    unittest.main()
