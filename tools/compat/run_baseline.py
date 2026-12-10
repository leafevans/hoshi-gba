# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Replay the official r94 baseline with the built-in BIOS implementation."""

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

ROM_SHA = "8cf68cd31c5468a70aca8a1c5b63dc372fe755c40b446cf6aa6d0fc6e3a1f035"
SECTIONS = (
    ("Memory", 250),
    ("I/O read", 250),
    ("Timing", 600),
    ("Timer count-up", 500),
    ("Timer IRQ", 500),
    ("Shifter", 250),
    ("Carry", 250),
    ("Multiply long", 250),
    ("BIOS math", 250),
    ("DMA", 250),
    ("SIO read", 250),
    ("SIO timing", 400),
    ("Misc Edge", 400),
)
VIDEO = (
    "Basic Mode 3",
    "Basic Mode 4",
    "Degenerate OBJ transforms",
    "Layer toggle",
    "Layer toggle 2",
    "OAM Update Delay",
    "Window offscreen reset",
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def scored_results(text, baseline):
    rows = re.findall(r"^(PASS|FAIL): ([^\r\n]+)$", text, re.MULTILINE)
    ids = sorted(name for _, name in rows)
    if (
        len(ids) != baseline["count"]
        or len(set(ids)) != len(ids)
        or sha("\n".join(ids).encode()) != baseline["ids_sha256"]
    ):
        raise ValueError("incomplete, duplicate, or unexpected scored cases")
    failed = {name for status, name in rows if status == "FAIL"}
    known = set(baseline["failed"])
    if not known <= set(ids):
        raise ValueError("baseline contains unknown case IDs")
    return {
        "passed": len(ids) - len(failed),
        "total": len(ids),
        "new_passes": sorted(known - failed),
        "regressions": sorted(failed - known),
        "failed": sorted(failed),
    }


def frame_pixels(path):
    data = path.read_bytes()
    if len(data) != 240 * 160 * 2:
        raise ValueError(f"invalid RGB555 frame size: {path}")
    return [lo | ((hi & 127) << 8) for lo, hi in zip(data[::2], data[1::2])]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rom", type=Path, required=True)
    parser.add_argument("--core", type=Path, required=True)
    parser.add_argument(
        "--out", type=Path, required=True, help="new artifact directory"
    )
    parser.add_argument(
        "--revision", required=True, help="source revision or dirty build label"
    )
    args = parser.parse_args()
    baseline = json.loads(
        Path(__file__).with_name("r94-baseline.json").read_text(encoding="utf-8")
    )
    if sha(args.rom.read_bytes()) != ROM_SHA:
        raise ValueError("ROM SHA-256 does not match official r94")
    core = args.core.resolve(strict=True)
    rom = args.rom.resolve()
    out = args.out.resolve()
    core_sha = sha(core.read_bytes())
    out.mkdir(parents=True, exist_ok=False)

    def run(*argv):
        subprocess.run([str(core), *map(str, argv)], check=True, timeout=120)

    report = {
        "revision": args.revision,
        "core_sha256": core_sha,
        "rom_sha256": ROM_SHA,
        "bios": "built-in HLE",
        "scored": {},
        "video": {},
    }
    for i, (name, frames) in enumerate(SECTIONS):
        console = out / f"{i:02}.console"
        keys = [0] * 20 + [128, 0, 0] * i + [1, 0, 0] + [0] * frames
        run("--sram-debug", rom, out / f"{i:02}.sav", console, *keys)
        try:
            result = scored_results(
                console.read_text(encoding="utf-8"), baseline["scored"][str(i)]
            )
        except ValueError as error:
            raise ValueError(f"{name}: {error}") from error
        report["scored"][name] = result
        print(
            f"{name}: {result['passed']}/{result['total']} "
            f"(+{len(result['new_passes'])}, -{len(result['regressions'])}, "
            f"{len(result['failed'])} failing)",
            flush=True,
        )

    for i, name in enumerate(VIDEO):
        keys = [0] * 20 + [64, 0, 0, 1] + [0] * 8 + [128, 0, 0] * i
        keys += [1] + [0] * 20 + [8] + [0] * 14
        actual, expected = (
            out / f"video-{i}-{view}.rgb555" for view in ("actual", "expected")
        )
        run(rom, actual, *keys)
        run(rom, expected, *keys, 16, *([0] * 20))
        a, b = frame_pixels(actual), frame_pixels(expected)
        if min(len(set(a)), len(set(b))) < 2:
            raise ValueError(f"{name}: flat frame; check viewer replay")
        # The Expected view is guest-rendered too. Compare it with a pinned capture.
        expected_sha = sha(expected.read_bytes())
        known = baseline["video"][i]
        changed = expected_sha != known["expected_sha256"]
        different = sum(x != y for x, y in zip(a, b))
        report["video"][name] = {
            "different_pixels": different,
            "expected_view_changed": changed,
            "regression": changed or different > known["different_pixels"],
            "improvement": not changed and different < known["different_pixels"],
        }
        print(
            f"{name}: {different} differing pixels"
            + (" (Expected view changed)" if changed else ""),
            flush=True,
        )

    (out / "report.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8"
    )
    print(f"Report: {out / 'report.json'}")
    return int(
        any(item["regressions"] for item in report["scored"].values())
        or any(item["regression"] for item in report["video"].values())
    )


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        sys.exit(2)
