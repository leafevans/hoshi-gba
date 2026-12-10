# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0

import unittest
from typing import ClassVar

from run_baseline import scored_results, sha
from run_jsmolka import FAIL, PASS, classify


class BaselineTests(unittest.TestCase):
    baseline: ClassVar[dict] = {
        "count": 2,
        "ids_sha256": sha(b"A\nB"),
        "failed": ["B"],
    }

    def test_detects_a_regression_even_when_total_is_unchanged(self):
        result = scored_results("FAIL: A\nPASS: B\n", self.baseline)
        self.assertEqual(result["passed"], 1)
        self.assertEqual(result["regressions"], ["A"])
        self.assertEqual(result["new_passes"], ["B"])
        self.assertEqual(result["failed"], ["A"])

    def test_rejects_incomplete_duplicate_and_unknown_cases(self):
        for capture in ("PASS: A", "PASS: A\nFAIL: A", "PASS: A\nFAIL: C"):
            with self.subTest(capture=capture), self.assertRaises(ValueError):
                scored_results(capture, self.baseline)


class StandaloneResultTests(unittest.TestCase):
    font: ClassVar[dict] = {
        char: 1 << i
        for i, char in enumerate(sorted(set(PASS + FAIL + "0123456789") - {" "}))
    }
    font[" "] = 0

    def frame(self, x, message):
        pixels = [0x7FFF] * (240 * 160)
        for i, char in enumerate(message):
            for bit in range(64):
                if self.font[char] & (1 << bit):
                    pixels[(76 + bit // 8) * 240 + x + 8 * i + bit % 8] = 0
        return pixels

    def test_recognizes_only_complete_result_messages(self):
        self.assertEqual(classify(self.frame(56, PASS), self.font), {"status": "pass"})
        self.assertEqual(
            classify(self.frame(60, FAIL + "001"), self.font),
            {"status": "fail", "first_failed_test": 1},
        )
        for text in ("", PASS[:-1], FAIL + "000"):
            with self.subTest(text=text):
                self.assertEqual(
                    classify(
                        self.frame(56 if text != FAIL + "000" else 60, text), self.font
                    ),
                    {"status": "undetermined"},
                )


if __name__ == "__main__":
    unittest.main()
