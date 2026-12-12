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


class RamTraceTests(unittest.TestCase):
    def test_reference_indexes_are_one_based_and_padding_is_ignored(self):
        from run_screen_suite import RAM_CYCLES, ram_sample

        measured = bytes(RAM_CYCLES)
        self.assertEqual(ram_sample(measured, measured + b"\xff")["status"], "pass")
        result = ram_sample(measured, b"\x01" + bytes(RAM_CYCLES - 2) + b"\x01")
        self.assertEqual(result["status"], "fail")
        self.assertEqual(result["first_difference"], 1)
        self.assertEqual(result["different_cycles"], 2)
        self.assertEqual(ram_sample(measured, measured[:-1] + b"\x01")["first_difference"], RAM_CYCLES)
        for bad in (b"", bytes([255]) * RAM_CYCLES):
            with self.assertRaises(ValueError):
                ram_sample(measured, bad)

    def test_erased_and_partial_traces_are_not_measurements(self):
        from run_screen_suite import RAM_CYCLES, ram_sample

        for data in (bytes(RAM_CYCLES - 1), bytes([255]) * RAM_CYCLES):
            self.assertNotIn("stalls", ram_sample(data))
        sample = ram_sample(bytes(RAM_CYCLES - 1) + bytes([1, 255]))
        self.assertEqual(sample["stalls"], 1)
        self.assertEqual(sample["status"], "undetermined")


class StatusPageTests(unittest.TestCase):
    def test_all_pages_require_complete_results(self):
        from run_screen_suite import STATUS_PAGES, summarize_pages

        pages = {key: {"status": "pass", "passed": len(labels)}
                 for key, labels in STATUS_PAGES.items()}
        self.assertEqual(summarize_pages(pages)["passed"], 12)
        self.assertEqual(summarize_pages(pages)["status"], "pass")
        pages.pop("dma")
        self.assertEqual(summarize_pages(pages)["status"], "undetermined")
        pages["dma"] = {"status": "runner-error", "exit_code": 1}
        self.assertEqual(summarize_pages(pages)["status"], "runner-error")

    def test_page_labels_are_not_interchangeable(self):
        from run_screen_suite import classify_status_page

        lines = ["VCOUNT INC: PASS 144"]
        self.assertEqual(classify_status_page(lines, "vcount")["status"], "pass")
        self.assertEqual(classify_status_page(lines, "if")["status"], "undetermined")

    def test_page_requires_three_distinct_measurements(self):
        from run_screen_suite import classify_status_page

        lines = [
            "HBLANK DMA: PASS 1137",
            "VBLANK DMA: PASS 1362",
            "VIDEO DMA: PASS 22069",
        ]
        self.assertEqual(classify_status_page(lines, "dma")["status"], "pass")
        for partial in ([], lines[:2], lines + lines[:1], ["DMA"]):
            self.assertEqual(
                classify_status_page(partial, "dma")["status"], "undetermined"
            )
        lines[2] = "VIDEO DMA: FAIL 22065"
        verdict = classify_status_page(lines, "dma")
        self.assertEqual(verdict["status"], "fail")
        self.assertEqual(verdict["passed"], 2)
        self.assertEqual(verdict["cycles"]["VIDEO DMA"], 22065)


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
