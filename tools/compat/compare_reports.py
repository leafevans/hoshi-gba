# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
"""Compare six compatibility report directories by case, not aggregate score."""

import argparse
import json
from pathlib import Path

PROFILES = ("r94", "jsmolka", "alyosha", "png183", "hw-test", "hades")
ERRORS = {"runner-error", "timeout"}


def compare(profile, old, new):
    for field in (
        "frames",
        "profile",
        "suite",
        "commit",
        "suite_revision",
        "rom_sha256",
        "bios",
    ):
        if old.get(field) != new.get(field):
            raise ValueError(f"{profile}: different {field}")
    if old.get("input_mode", "default") != new.get("input_mode", "default"):
        raise ValueError(f"{profile}: different input modes")
    changes = []

    def add(kind, name, before, after):
        changes.append(
            {
                "kind": kind,
                "case": name,
                "before": before,
                "after": after,
            }
        )

    def pairs(group):
        if old[group].keys() != new[group].keys():
            raise ValueError(f"{profile}: different {group} case sets")
        for name, a in old[group].items():
            yield name, a, new[group][name]

    if profile == "r94":
        for section, a, b in pairs("scored"):
            if a["total"] != b["total"]:
                raise ValueError(f"{section}: different totals")
            x, y = set(a["failed"]), set(b["failed"])
            for name in sorted(x ^ y):
                lost = name in y
                add(
                    "regression" if lost else "gain",
                    f"{section}: {name}",
                    "pass" if lost else "fail",
                    "fail" if lost else "pass",
                )
        for name, a, b in pairs("video"):
            x, y = a["different_pixels"], b["different_pixels"]
            if (
                a["expected_view_changed"] != b["expected_view_changed"]
                or b["expected_view_changed"]
            ):
                add(
                    "reference-change",
                    name,
                    a["expected_view_changed"],
                    b["expected_view_changed"],
                )
            elif x != y:
                add("regression" if y > x else "gain", name, x, y)
        return changes

    for name, a, b in pairs("results"):
        for key in ("rom_sha256", "reference_sha256"):
            if a.get(key) != b.get(key):
                raise ValueError(f"{name}: different {key}")
        x, y = a["status"], b["status"]
        if y in ERRORS:
            add("execution-error", name, x, y)
        elif x != y:
            kind = "regression" if x == "pass" else "gain" if y == "pass" else "review"
            add(kind, name, x, y)
        elif a != b:
            add("review", name, a, b)
    return changes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    result = {}
    for profile in PROFILES:
        reports = [
            json.loads((root / profile / "report.json").read_text(encoding="utf-8"))
            for root in (args.before, args.after)
        ]
        result[profile] = compare(profile, *reports)
    print(json.dumps(result, indent=2))
    return int(
        any(
            change["kind"] not in ("gain", "review")
            for group in result.values()
            for change in group
        )
    )


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, KeyError, TypeError, ValueError) as error:
        raise SystemExit(f"Invalid comparison: {error}")
