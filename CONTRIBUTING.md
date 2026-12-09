# Contributing

## Verify before review

Use the pinned Zig version from the [README](README.md).

```sh
zig fmt build.zig build.zig.zon src tests tools
zig build frame-dump
zig build test
cd mobile && dart format lib test && flutter analyze && flutter test
```

CI runs the same steps. A pull request states the behavior change, how it was verified, and what still does not work. Add an `[Unreleased]` [changelog](CHANGELOG.md) entry for user-visible changes; refactors and internal tests do not need one.

## License headers

Every source file starts with the MPL-2.0 Exhibit A notice:

```zig
// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
```

New files use the author's own copyright line; do not edit existing ones.
PowerShell scripts use `#` comments for the same lines. Files ported from
another project keep their original notice as well; list them in
[THIRD_PARTY.md](THIRD_PARTY.md).

## Zig

For optional static analysis, install [ZLint v0.10.0](https://github.com/DonIsaac/zlint/releases/tag/v0.10.0)
and run `zig build lint`. This checks `build.zig` and the Zig sources in `src/`,
`tests/`, and `tools/` without editing them. If ZLint is not on your `PATH`, pass
`zig build lint -Dzlint=/path/to/zlint` (use the `.exe` path on Windows).

The linter discovers `zlint.json` from the project root. `homeless-try` fails
the lint step; warnings do not block CI. `duplicate-case` is disabled because
distinct MMIO register addresses can legitimately share the same switch body.
`no-print` is disabled because host tools and tests intentionally print diagnostics.
CI runs `zig build lint` on Ubuntu with a pinned, checksum-verified ZLint release.
On Windows with ZLint 0.10.0, run from the project root without passing explicit
file or config paths to `zlint`, as those arguments can fail or scan zero files.

- `zig fmt` decides formatting. `lowerCamelCase` functions, `TitleCase` types, `snake_case` variables, fields, and constants; `snake_case.zig` for modules that do not define one type.
- `//!` describes a module, `///` a public contract. Comment why a rule exists, not what the line does.
- Use fixed-width integers for emulated values and keep host sizes separate. Make guest wrapping and endianness explicit. For non-obvious hardware behavior, name the rule and cite the hardware documentation or a test ROM.
- Pass allocators explicitly and say who frees the memory. Keep platform I/O out of the core. Return an error for unsupported input instead of treating it as valid.

## Tests and fixtures

- Tests live next to the code and are named after observable behavior, for example `"ARM ADD wraps at 32 bits"`.
- Every fixed hardware bug gets a deterministic regression test wired into `zig build test`. Tests never depend on the host clock, a GUI, the network, or someone's ROM collection.
- The project is licensed under MPL-2.0; ported third-party code keeps its original notice (see [THIRD_PARTY.md](THIRD_PARTY.md)).
- Commit only redistributable fixtures. Keep the source and build instructions beside each ROM; never commit commercial ROMs, BIOS dumps, saves, or external test-ROM checkouts.

## Tools

`tools/` holds development harnesses: they are not part of the emulator and do not run in `zig build test`.

- `compare_frames.ps1` diffs a headless replay against a libretro core. It needs the core as a local file and the pinned version is recorded in the script.
- `run_suite.ps1` boots one test-suite section and prints its pass/total score; the suite ROM is not committed.
- C follows [`.clang-format`](.clang-format) and the checks in [`.clang-tidy`](.clang-tidy). Run `clang-format -i tools/*.c` and `clang-tidy tools/*.c`; both must stay silent, and `zig cc -std=c11 -Wall -Wextra -Wpedantic` must stay warning-free.
- [`compile_flags.txt`](compile_flags.txt) feeds clangd the same flags, so the editor reports what the gates report. All tool configuration belongs in the repository, never in a user-wide file.

## Git commits

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/): `type(scope): summary` in short imperative English, with `feat`, `fix`, `docs`, `test`, `refactor`, `build`, `ci`, or `chore`.

```text
feat(video): render Mode 3 pixels
fix(cpu): preserve carry on a zero shift
test(bus): cover VRAM mirroring
```

Mark breaking changes with `!` and a `BREAKING CHANGE:` footer, and reuse the same title format when squash merging. The convention applies to new work; leave existing history alone.
