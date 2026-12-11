# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Print the mGBA timing-suite deltas recorded in an r94 run's SRAM log."""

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
    parser.add_argument("--group", action="store_true", help="aggregate by test name")
    args = parser.parse_args()

    deltas = collections.Counter()
    groups = collections.defaultdict(lambda: [0, 0, collections.Counter()])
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
        delta = got - want
        deltas[delta] += 1
        name = test.split()[0] if test != "?" else "?"
        entry = groups[name]
        entry[0] += 1
        entry[1] += abs(delta)
        entry[2][delta] += 1
        failures += 1
        if len(examples) < args.limit:
            examples.append(f"{test} {line}")

    if args.group:
        print(f"failing entries: {failures}")
        ranked = sorted(groups.items(), key=lambda item: -item[1][1])[:15]
        for name, (count, total, hist) in ranked:
            top = ", ".join(
                f"{d:+d}x{c}"
                for d, c in sorted(hist.items(), key=lambda item: -item[1])[:3]
            )
            print(f"  {name}: entries={count} abs={total} ({top})")
        return 0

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
