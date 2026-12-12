# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Unit tests for the console-screen reader; no ROM or core is needed."""

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from run_screen_suite import classify, decode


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


class ComparisonTests(unittest.TestCase):
    def test_equal_totals_do_not_hide_regressions(self):
        from compare_reports import compare

        a = {"results": {"a": {"status": "pass"}, "b": {"status": "fail"}}}
        b = {"results": {"b": {"status": "pass"}, "a": {"status": "fail"}}}
        self.assertEqual(
            [c["kind"] for c in compare("hades", a, b)], ["regression", "gain"]
        )
        with self.assertRaises(ValueError):
            compare("hades", a, {"results": {}})

    def test_native_reference_and_non_native_review(self):
        import tempfile

        from run_screen_suite import compare_frame, load_image_module, sha256

        try:
            image_module = load_image_module()
        except ModuleNotFoundError:
            self.skipTest("Pillow is optional")
        with tempfile.TemporaryDirectory() as tmp:
            frame = pathlib.Path(tmp) / "frame.rgb555"
            ref = pathlib.Path(tmp) / "expected.png"
            frame.write_bytes(bytes(240 * 160 * 2))
            image = image_module.new("RGB", (240, 160))
            image.save(ref)
            self.assertEqual(compare_frame(frame, ref, sha256(ref))["status"], "pass")
            image.putpixel((0, 0), (255, 0, 0))
            image.save(ref)
            self.assertEqual(
                compare_frame(frame, ref, sha256(ref))["different_pixels"], 1
            )
            image.resize((480, 320)).save(ref)
            self.assertEqual(
                compare_frame(frame, ref, sha256(ref))["status"], "undetermined"
            )
            with self.assertRaises(ValueError):
                compare_frame(frame, ref, "bad digest")


class DecodeTests(unittest.TestCase):
    def test_shifted_font_with_padding_does_not_replace_spaces(self):
        from run_screen_suite import find_font

        blank = bytes(8)
        glyphs = [blank] + [bytes([i]) * 8 for i in range(1, 96)]
        rom = blank + bytes([255]) * 8 + b"".join(glyphs)
        cells = [[glyphs[33], blank, glyphs[34]]]
        table = find_font(rom, cells)
        self.assertEqual(decode(cells, table), ["A B"])

    def test_unknown_glyphs_become_question_marks(self):
        cells = [[b"\x01" * 8] * 8]
        self.assertEqual(decode(cells, {}), ["????????"])


if __name__ == "__main__":
    unittest.main()
