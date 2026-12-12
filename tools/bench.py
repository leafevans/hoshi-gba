# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Alternate two ReleaseFast benchmark drivers and verify deterministic output."""

import argparse
import re
import statistics
import subprocess
import time
from pathlib import Path


def measure(exe, mode, frames, rom):
    start = time.perf_counter()
    result = subprocess.run(
        [str(exe.resolve()), mode, str(frames), str(rom)],
        stderr=subprocess.PIPE,
        timeout=120,
        text=True,
        check=False,
    )
    seconds = time.perf_counter() - start
    digest = result.stderr.strip()
    if result.returncode or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise SystemExit(f"{exe} {mode}: {digest}")
    return seconds, digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--frames", type=int, default=240)
    parser.add_argument("--runs", type=int, default=6)
    parser.add_argument("--rom", type=Path)
    args = parser.parse_args()
    if min(args.frames, args.runs) < 1:
        parser.error("frames and runs must be positive")
    fixture = Path(__file__).resolve().parents[1] / "tests/fixtures/mode3.gba"
    cases = [(mode, fixture) for mode in ("rom", "timers", "dma", "mixer")]
    if args.rom:
        cases.append(("rom", args.rom))
    for mode, rom in cases:
        samples = [[], []]
        expected = None
        for run in range(args.runs + 1):
            for i in (run % 2, 1 - run % 2):
                elapsed, digest = measure(
                    (args.before, args.after)[i], mode, args.frames, rom
                )
                if expected is not None and expected != digest:
                    raise SystemExit(
                        f"{mode} {rom}: digest mismatch {expected} != {digest}"
                    )
                expected = digest
                if run:
                    samples[i].append(elapsed)
        a, b = map(statistics.median, samples)
        print(
            f"{mode} {rom.name}: {a:.4f}s -> {b:.4f}s, time {(b / a - 1):+.1%}, {expected}",
            flush=True,
        )


if __name__ == "__main__":
    main()
