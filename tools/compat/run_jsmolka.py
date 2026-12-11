# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Run every ROM in a pinned gba-tests checkout with HLE."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

from run_baseline import frame_pixels, sha

PASS = "All tests passed"
FAIL = "Failed test "


def read_font(path, expected_sha):
    source = path.read_text(encoding="ascii")
    if sha(source.encode("ascii")) != expected_sha:
        raise ValueError("glyph source SHA-256 does not match the pinned suite")
    words = [int(word, 16) for word in re.findall(r"0x[0-9a-fA-F]{8}", source)]
    return {
        chr(ord(" ") + i): lo | (hi << 32)
        for i, (lo, hi) in enumerate(zip(words[::2], words[1::2]))
    }


def classify(pixels, font):
    ink = {i for i, color in enumerate(pixels) if color == 0}
    if not ink or any(color not in (0, 0x7FFF) for color in pixels):
        return {"status": "undetermined"}

    def decode(x, alphabet, count):
        positions = [76 * 240 + x + 8 * i for i in range(count)]
        tiles = [
            [pos + (bit // 8) * 240 + bit % 8 for bit in range(64)] for pos in positions
        ]
        if ink - {pos for tile in tiles for pos in tile}:
            return ""
        glyphs = {font[char]: char for char in alphabet}
        return "".join(
            glyphs.get(sum(1 << bit for bit, pos in enumerate(tile) if pos in ink), "?")
            for tile in tiles
        )

    if decode(56, set(PASS), len(PASS)) == PASS:
        return {"status": "pass"}
    failure = decode(60, set(FAIL + "0123456789"), len(FAIL) + 3)
    if re.fullmatch(FAIL + r"[0-9]{3}", failure) and failure[-3:] != "000":
        return {"status": "fail", "first_failed_test": int(failure[-3:])}
    return {"status": "undetermined"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", type=Path, required=True)
    parser.add_argument(
        "--profile", choices=("jsmolka", "alyosha", "png183"), default="jsmolka"
    )
    parser.add_argument("--core", type=Path, required=True)
    parser.add_argument(
        "--out", type=Path, required=True, help="new artifact directory"
    )
    parser.add_argument(
        "--revision", required=True, help="core revision or dirty build label"
    )
    args = parser.parse_args()
    core = args.core.resolve(strict=True)
    suite = args.suite.resolve()
    manifest = json.loads(
        Path(__file__)
        .with_name(f"{args.profile}-roms.json")
        .read_text(encoding="utf-8")
    )
    roms = manifest["roms"]
    font = read_font(suite / "lib/glyphs.asm", manifest["glyph_sha256"])
    for name, digest in roms.items():
        if sha((suite / name).read_bytes()) != digest:
            raise ValueError(f"ROM SHA-256 mismatch: {name}")
    args.out.mkdir(parents=True, exist_ok=False)
    report = {
        "suite": args.profile,
        "suite_revision": manifest["revision"],
        "revision": args.revision,
        "core_sha256": sha(core.read_bytes()),
        "bios": "built-in HLE",
        "frames": 120,
        "results": {},
    }
    for name, digest in roms.items():
        frame = args.out / Path(name).with_suffix(".rgb555")
        frame.parent.mkdir(parents=True, exist_ok=True)
        try:
            run = subprocess.run(
                [str(core), str(suite / name), str(frame), *(["0"] * report["frames"])],
                capture_output=True,
                timeout=15,
                check=False,
            )
            if run.returncode:
                frame.with_suffix(".stderr").write_bytes(run.stderr)
                result = {"status": "runner-error", "exit_code": run.returncode}
            else:
                result = classify(frame_pixels(frame), font)
        except subprocess.TimeoutExpired as error:
            frame.with_suffix(".stderr").write_bytes(error.stderr or b"")
            result = {"status": "timeout"}

        report["results"][name] = {"rom_sha256": digest, **result}
        print(f"{name}: {result}", flush=True)

    summary = {}
    for result in report["results"].values():
        status = result["status"]
        summary[status] = summary.get(status, 0) + 1
    report["summary"] = summary
    print(f"Summary: {summary}")
    (args.out / "report.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8"
    )
    return int(any(r["status"] != "pass" for r in report["results"].values()))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        sys.exit(2)
