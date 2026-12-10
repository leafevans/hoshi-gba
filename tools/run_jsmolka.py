# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Run the pinned jsmolka CPU, memory, BIOS, and save ROMs with HLE."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

from run_baseline import frame_pixels, sha

REVISION = "a7113b67e63f83a9b321696ddd7042ccfad6c881"
GLYPH_SHA = "538beb37f40b1fd56beed9253e0e9eab25444c748adba7440a2093f49e3cbcc9"
ROMS = {
    "arm/arm.gba": "77ee88662552bdc885c1080c0172ff119d54db791bd73b21808cf1ff1fe5b40e",
    "thumb/thumb.gba": "b5cb2291df4ab314b31c598acd9bff2ccfa0b38efff29daadfe97422ce369b67",
    "memory/memory.gba": "21024fb6aae6343f5f0466dd54e3149de1fbeb23f78e7d85a015c983684d2f87",
    "bios/bios.gba": "9d7b369fa1aa661ff03692b3d79c6f644b623d72983d0fc890e6d87a0409a3c9",
    "save/sram.gba": "a37ad99c31e3f805eb05a00e498b65bd78e6f43a0a139cd695bea1f88229af2c",
    "save/flash64.gba": "7e2aa32e943aedde88bd750eadcdbf55152d3a1ec61385011b7f15cd85b07c02",
    "save/flash128.gba": "9ac50e51d3ce4209dbdf85e472e70c067d5827e9af1bb3e707f6bd9059d5f0c6",
    "save/none.gba": "edb34ba6590d070c8a50cf0f3566b1e3cc679377b978224ff1b872d27f2b1630",
}
PASS = "All tests passed"
FAIL = "Failed test "


def read_font(path):
    source = path.read_text(encoding="ascii")
    if sha(source.encode("ascii")) != GLYPH_SHA:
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
    font = read_font(suite / "lib/glyphs.asm")
    for name, digest in ROMS.items():
        if sha((suite / name).read_bytes()) != digest:
            raise ValueError(f"ROM SHA-256 mismatch: {name}")
    args.out.mkdir(parents=True, exist_ok=False)
    report = {
        "suite_revision": REVISION,
        "revision": args.revision,
        "core_sha256": sha(core.read_bytes()),
        "bios": "built-in HLE",
        "frames": 120,
        "results": {},
    }
    for name, digest in ROMS.items():
        frame = args.out / (Path(name).stem + ".rgb555")
        run = subprocess.run(
            [str(core), str(suite / name), str(frame), *(["0"] * 120)],
            capture_output=True,
            timeout=120,
            check=False,
        )

        if run.returncode:
            frame.with_suffix(".stderr").write_bytes(run.stderr)
            result = {"status": "runner-error", "exit_code": run.returncode}
        else:
            result = classify(frame_pixels(frame), font)

        report["results"][name] = {"rom_sha256": digest, **result}
        print(f"{name}: {result}", flush=True)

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
