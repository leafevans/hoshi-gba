# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Read the libgba console screens that the hw-test and Hades ROMs print."""

import argparse
import hashlib
import importlib
import json
import pathlib
import re
import subprocess
import sys

# The GS-button cases need the emulated cheat device's button held; Hades maps
# that button to SELECT, so those runs hold it for every frame.
ROM_KEYS = {
    "cheat-gameshark-advance.gba": 0x04,
    "cheat-codebreaker-advance.gba": 0x04,
    "cheat-parv3-advance.gba": 0x04,
}

FRAME_WIDTH = 240
FRAME_HEIGHT = 160
CELL = 8
COLUMNS = FRAME_WIDTH // CELL
ROWS = FRAME_HEIGHT // CELL
INK = 0x7FFF
GLYPHS = 96
# libgba's consoleDemoInit prints 8x8 glyphs in ASCII order starting at space.
FIRST_CHAR = 32


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def cell_glyphs(frame):
    """Split the frame into 8x8 cells, one row of bits per glyph row."""
    if len(frame) != FRAME_WIDTH * FRAME_HEIGHT * 2:
        raise ValueError("frame is not 240x160 RGB555")
    pixels = [
        int.from_bytes(frame[i : i + 2], "little") for i in range(0, len(frame), 2)
    ]
    cells = []
    for row in range(ROWS):
        line = []
        for column in range(COLUMNS):
            glyph = bytearray()
            for y in range(CELL):
                bits = 0
                base = (row * CELL + y) * FRAME_WIDTH + column * CELL
                for x in range(CELL):
                    if pixels[base + x] == INK:
                        bits |= 0x80 >> x
                glyph.append(bits)
            line.append(bytes(glyph))
        cells.append(line)
    return cells


def find_font(rom, cells):
    """Locate the console font: 96 glyphs in ASCII order after the blank space.

    The ROM embeds the glyphs verbatim, so the screen's own bitmaps identify the
    table without a hard-coded copy of libgba's font.
    """
    needed = {glyph for line in cells for glyph in line if any(glyph)}
    blank = bytes(CELL)
    best = (-1, None)
    offset = rom.find(blank)
    limit = len(rom) - GLYPHS * CELL
    while 0 <= offset <= limit:
        # The table starts at the blank space glyph and '!' follows it, which
        # rules out the padding bytes in front of the real table.
        if not any(rom[offset + CELL : offset + 2 * CELL]):
            offset = rom.find(blank, offset + 1)
            continue
        table = {
            rom[offset + CELL * i : offset + CELL * (i + 1)]: chr(FIRST_CHAR + i)
            for i in range(GLYPHS)
        }
        # A shifted candidate can cover every visible glyph but map padding
        # to a printable character. The actual ASCII space must remain blank.
        if table.get(blank) != " ":
            offset = rom.find(blank, offset + 1)
            continue
        covered = sum(1 for glyph in needed if glyph in table)
        if covered > best[0]:
            best = (covered, table)
            if covered == len(needed):
                break
        offset = rom.find(blank, offset + 1)
    # A screen may draw graphics next to the console, so a couple of inked cells
    # can be sprites rather than glyphs. A screen with no console text at all
    # (a pure pixel test or a menu) has no font to find.
    if best[1] is None or best[0] < len(needed) - 2:
        return None
    return best[1]


def decode(cells, table):
    return ["".join(table.get(glyph, "?") for glyph in line).rstrip() for line in cells]


def classify(lines):
    """Turn the console text into a pass/fail verdict and its counts."""
    text = "\n".join(lines)
    failures = [line.strip() for line in lines if re.search(r"\bFAIL\b", line)]
    passed = re.search(r"pass:\s*(\d+)", text)
    total = re.search(r"total:\s*(\d+)", text)
    if passed and total:
        counts = (int(passed.group(1)), int(total.group(1)))
    else:
        counts = None
        totals = re.search(r"Total:\s*(\d+)/(\d+)", text)
        if totals:
            counts = (int(totals.group(1)), int(totals.group(2)))
    if failures:
        status = "fail"
    elif counts and counts[1] > 0:
        status = "pass" if counts[0] == counts[1] else "fail"
    elif re.search(r"\bPASS\b", text):
        status = "pass"
    else:
        status = "undetermined"
    return {
        "status": status,
        "passed": counts[0] if counts else None,
        "total": counts[1] if counts else None,
        "failures": failures[:8],
    }


def cheat_file(suite, name):
    """A decrypted GameShark code list shipped beside the suite, if any.

    The Hades repository keeps one per cheat ROM under cheat/; the ROM names
    them without the .decrypted suffix, so try both spellings.
    """
    stem = pathlib.Path(name).stem
    for candidate in (f"{stem}.decrypted.hex", f"{stem}.hex"):
        path = suite / "cheat" / candidate
        if path.exists():
            return path
    return None


STATUS_ROM = "ppu/status-irq-dma/status-irq-dma.gba"


STATUS_PAGES = {
    "dispstat": ("HBLANK=0", "HBLANK=1", "VBLANK=0", "VBLANK=1", "VMATCH=1"),
    "vcount": ("VCOUNT INC",),
    "if": ("HBLANK", "VBLANK", "VMATCH"),
    "dma": ("HBLANK DMA", "VBLANK DMA", "VIDEO DMA"),
}


def classify_status_page(lines, page) -> dict:
    labels = STATUS_PAGES[page]
    rows = []
    for line in lines:
        match = re.fullmatch(r"([^:]+): (PASS|FAIL) +(-?[0-9]+)", line.strip())
        if match:
            rows.append(match.groups())
    if sorted(label for label, _, _ in rows) != sorted(labels):
        return {
            "status": "undetermined",
            "reason": "incomplete or duplicate status results",
        }
    result = classify(lines)
    result["passed"] = sum(status == "PASS" for _, status, _ in rows)
    result["total"] = len(labels)
    result["cycles"] = {label: int(value) for label, _, value in rows}
    return result


PAGE_FRAMES = {"dispstat": 2200, "vcount": 450, "if": 1500, "dma": 450}


RAM_ROM = "ppu/ram-access-timing/ram-access-timing.gba"
RAM_CASES = {"mode0-bg0-4bpp": (0, 3), "mode3": (2, 1), "mode4": (3, 1), "mode5": (4, 1)}
RAM_CYCLES = 1231


def ram_sample(data: bytes, reference=None) -> dict:
    samples = data[:RAM_CYCLES]
    if len(samples) != RAM_CYCLES or not set(samples) <= {0, 1}:
        return {"status": "undetermined", "reason": "incomplete or invalid SRAM capture"}
    result = {
        "cycles": len(samples),
        "stalls": sum(samples),
        "sha256": hashlib.sha256(samples).hexdigest(),
    }
    if reference is None:
        return dict(result, status="undetermined", reason="hardware reference required")
    expected = reference[:RAM_CYCLES]
    if len(expected) != RAM_CYCLES or not set(expected) <= {0, 1}:
        raise ValueError("invalid hardware SRAM reference")
    # The guest records cycles 1 through 1231 at byte offsets 0 through 1230.
    differences = [i for i, (a, b) in enumerate(zip(samples, expected), 1) if a != b]
    return dict(result, status="fail" if differences else "pass",
                reference_sha256=hashlib.sha256(expected).hexdigest(),
                different_cycles=len(differences),
                first_difference=differences[0] if differences else None)


def run_ram_pages(core, rom, out, reference_dir=None):
    pages = {}
    for name, (index, confirmations) in RAM_CASES.items():
        save = out / (name + ".sav")
        reference = (reference_dir / save.name).read_bytes() if reference_dir else None
        keys = [0] * 15 + [128, 0, 0] * index + [1, 0, 0, 0] * confirmations + [0] * 1350
        code = subprocess.run([str(core), "--sram", str(rom), str(save), *map(str, keys)], check=False).returncode
        if code:
            pages[name] = {"status": "runner-error", "exit_code": code}
        else:
            pages[name] = ram_sample(save.read_bytes(), reference)
    states = {p["status"] for p in pages.values()}
    status = next((s for s in ("runner-error", "fail", "undetermined") if s in states), "pass")
    return {"status": status, "pages": pages}


def run_status_pages(core, rom, out):
    pages = {}
    data = rom.read_bytes()
    for page, frames in PAGE_FRAMES.items():
        frame = out / f"{page}.rgb555"
        code = run_rom(core, rom, frame, frames, None, page=page)
        if code:
            pages[page] = {"status": "runner-error", "exit_code": code}
            continue
        cells = cell_glyphs(frame.read_bytes())
        font = find_font(data, cells)
        lines = decode(cells, font) if font else []
        pages[page] = {**classify_status_page(lines, page), "text": "\n".join(lines).strip()}
    return summarize_pages(pages)


def summarize_pages(pages):
    states = {value["status"] for value in pages.values()}
    if pages.keys() != STATUS_PAGES.keys():
        states.add("undetermined")
    status = next((s for s in ("runner-error", "fail", "undetermined") if s in states), "pass")
    return {
        "status": status,
        "passed": sum(result.get("passed", 0) for result in pages.values()),
        "total": sum(map(len, STATUS_PAGES.values())),
        "pages": pages,
    }


def run_rom(core, rom, frame_path, frames, cheats, key_mask=0, *, page=None):
    """Run one ROM; a guest fault leaves no frame and is reported by the caller."""
    keys = [str(key_mask)] * frames
    if page:
        index = list(STATUS_PAGES).index(page)
        keys = ["0"] * 15 + ["128", "0", "0"] * index + ["1", "0", "0", "0"] + keys
    prefix = ["--cheats", str(cheats)] if cheats else []
    completed = subprocess.run(
        [str(core), *prefix, str(rom), str(frame_path), *keys],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return completed.returncode


def load_image_module():
    """Keep Pillow optional for console-only runs."""
    return importlib.import_module("PIL.Image")


def compare_frame(frame, reference, digest):
    try:
        image_module = load_image_module()
    except ModuleNotFoundError as exc:
        raise SystemExit(
            "--compare-frames requires Pillow: python -m pip install Pillow"
        ) from exc

    if sha256(reference) != digest:
        raise ValueError(f"reference SHA-256 mismatch: {reference}")
    data = frame.read_bytes()
    size = FRAME_WIDTH * FRAME_HEIGHT
    if len(data) != size * 2:
        raise ValueError("invalid RGB555 frame length")
    with image_module.open(reference) as image:
        if image.size != (FRAME_WIDTH, FRAME_HEIGHT):
            return {
                "status": "undetermined",
                "reason": "non-native reference requires visual review",
                "reference_size": list(image.size),
                "reference_sha256": digest,
                "frame_sha256": sha256(frame),
            }
        pixels = image.convert("RGB").tobytes()
    different = 0
    for i in range(size):
        r, g, b = pixels[i * 3 : i * 3 + 3]
        expected = (r >> 3) | ((g >> 3) << 5) | ((b >> 3) << 10)
        actual = data[i * 2] | ((data[i * 2 + 1] & 127) << 8)
        different += actual != expected
    return {
        "status": "fail" if different else "pass",
        "different_pixels": different,
        "reference_sha256": digest,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", type=pathlib.Path, required=True)
    parser.add_argument("--profile", choices=("hw-test", "hades"), required=True)
    parser.add_argument("--core", type=pathlib.Path, required=True)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--frames", type=int, default=600)
    parser.add_argument("--only", help="run one ROM by its manifest path")
    parser.add_argument(
        "--compare-frames",
        action="store_true",
        help="compare pinned hw-test PNGs (requires Pillow)",
    )
    menu = parser.add_mutually_exclusive_group()
    menu.add_argument(
        "--status-page",
        choices=[*STATUS_PAGES, "all"],
        help="select hw-test page before waiting --frames",
    )
    menu.add_argument(
        "--status-dma",
        dest="status_page",
        action="store_const",
        const="dma",
        help="alias for --status-page dma",
    )
    menu.add_argument("--ram-pages", action="store_true", help="capture four RAM timing SRAM traces")
    parser.add_argument("--ram-reference", type=pathlib.Path, help="directory of matching hardware SRAM traces")
    args = parser.parse_args()
    if args.ram_reference and not args.ram_pages:
        parser.error("--ram-reference requires --ram-pages")
    if args.ram_pages:
        if args.profile != "hw-test" or args.only not in (None, RAM_ROM):
            parser.error("--ram-pages requires hw-test and the ram-access-timing ROM")
        args.only = RAM_ROM
    if args.status_page:
        if args.profile != "hw-test" or args.only not in (None, STATUS_ROM):
            parser.error("status pages require hw-test and the status-irq-dma ROM")
        args.only = STATUS_ROM
    references = {}
    if args.compare_frames and args.profile == "hw-test":
        references = json.loads(
            pathlib.Path(__file__)
            .with_name("screen-references.json")
            .read_text(encoding="utf-8")
        )

    core = args.core.resolve(strict=True)
    suite = args.suite.resolve(strict=True)
    manifest = json.loads(
        pathlib.Path(__file__)
        .with_name("screen-suite-roms.json")
        .read_text(encoding="utf-8")
    )
    entry = manifest[args.profile]
    args.out.mkdir(parents=True, exist_ok=False)

    results = {}
    for name, digest in sorted(entry["roms"].items()):
        if args.only and name != args.only:
            continue
        rom = suite / name
        if sha256(rom) != digest:
            raise ValueError(f"ROM SHA-256 mismatch: {name}")
        if args.ram_pages:
            results[name] = run_ram_pages(core, rom, args.out, args.ram_reference)
            continue
        if args.status_page == "all":
            results[name] = run_status_pages(core, rom, args.out)
            continue
        frame_path = args.out / (name.replace("/", "--") + ".rgb555")
        exit_code = run_rom(
            core,
            rom,
            frame_path,
            args.frames,
            cheat_file(suite, name),
            ROM_KEYS.get(rom.name, 0),
            page=args.status_page,
        )
        if exit_code != 0:
            results[name] = {"status": "runner-error", "exit_code": exit_code}
            continue
        if name in references:
            results[name] = compare_frame(
                frame_path, rom.with_name("expected.png"), references[name]
            )
            if results[name]["status"] == "pass":
                frame_path.unlink()
            continue
        cells = cell_glyphs(frame_path.read_bytes())
        table = find_font(rom.read_bytes(), cells)
        if table is None:
            results[name] = {"status": "undetermined", "reason": "no console text"}
            frame_path.unlink()
            continue
        lines = decode(cells, table)
        verdict = (
            classify_status_page(lines, args.status_page)
            if args.status_page
            else classify(lines)
        )
        verdict["text"] = "\n".join(lines).strip()
        results[name] = verdict
        if not args.status_page:
            frame_path.unlink()

    summary = {"pass": 0, "fail": 0, "undetermined": 0, "runner-error": 0}
    for verdict in results.values():
        summary[verdict["status"]] += 1
    report = {
        "profile": args.profile,
        "input_mode": "ram-pages" if args.ram_pages else f"status-{args.status_page}" if args.status_page else "default",
        "repo": entry["repo"],
        "commit": entry["commit"],
        "revision": args.revision,
        "core_sha256": sha256(core),
        "frames": 1350 if args.ram_pages else PAGE_FRAMES if args.status_page == "all" else args.frames,
        "results": results,
        "summary": summary,
    }
    (args.out / "report.json").write_text(
        json.dumps(report, indent=2), encoding="utf-8"
    )
    print(f"Summary: {summary}")
    for name, verdict in sorted(results.items()):
        if verdict["status"] == "pass":
            continue
        counts = ""
        if verdict.get("total"):
            counts = f" {verdict['passed']}/{verdict['total']}"
        print(f"  {verdict['status']:12s} {name}{counts}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
