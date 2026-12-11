# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Print the mGBA timing-suite deltas recorded in an r94 run's SRAM log.

The suite writes "Got X vs Y" lines into SRAM (see savprintf in its main.c).
This reads that image and reports the measured-versus-expected differences so
a timing model can be calibrated without re-running the whole suite.
"""

import argparse
import collections
import re
import sys
from pathlib import Path

LINE = re.compile(
    r"^(?P<mode>ARM|Thumb)/(?P<label>[^:]+): Got\s+(?P<got>-?\d+) vs\s+(?P<want>-?\d+): FAIL$"
)


def read_log(path):
    data = Path(path).read_bytes()
    text = data.decode("ascii", errors="ignore")
    return [line.strip("\x00\r") for line in text.split("\n")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sav", type=Path, help="SRAM image dumped by --sram-debug")
    parser.add_argument("--limit", type=int, default=12, help="example lines to show")
    parser.add_argument(
        "--score", action="store_true", help="print the absolute delta total"
    )
    args = parser.parse_args()

    deltas = collections.Counter()
    examples = []
    test = "?"
    failures = 0
    for line in read_log(args.sav):
        if line.startswith("Timing test: "):
            test = line[len("Timing test: ") :]
            continue
        match = LINE.match(line)
        if not match:
            continue
        got = int(match.group("got"))
        want = int(match.group("want"))
        deltas[got - want] += 1
        failures += 1
        if len(examples) < args.limit:
            examples.append(f"{test} {line}")

    if args.score:
        total = sum(abs(delta) * count for delta, count in deltas.items())
        print(f"score: entries={failures} abs_delta_total={total}")
        return 0

    print(f"failing entries: {failures}")
    for example in examples:
        print(f"  {example}")
    print("delta histogram (got - want):")
    for delta, count in sorted(deltas.items()):
        print(f"  {delta:+d}: {count}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
