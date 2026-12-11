# Contributing

Bug reports, fixes, and hardware-accuracy improvements are welcome. Open an
issue for behaviour you cannot pin to a test, and a pull request when you can.

## Setup

- Zig 0.17.1, the pinned version from the [README](README.md#requirements).
- Flutter 3.50.2 with the Android SDK and NDK for the [shell](mobile/README.md).
- Python 3.8+ only for the external suite runners in `tools/compat/`.

## Verify before review

```sh
zig fmt build.zig build.zig.zon src tests tools
zig build frame-dump
zig build test --summary all
cd mobile && dart format lib test && flutter analyze && flutter test
```

[CI](.github/workflows/ci.yml) checks formatting rather than rewriting files. A
pull request should describe the change, how you verified it, and any remaining
limitations. Add an `[Unreleased]` [changelog](CHANGELOG.md) entry for
user-visible changes.

## License headers

Every source file starts with the MPL-2.0 Exhibit A notice:

```zig
// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
```

Use your own copyright line in new files and leave existing ones alone.
PowerShell uses `#` comments for the same block. Files ported from another
project keep their upstream notice as well and are listed in
[THIRD_PARTY.md](THIRD_PARTY.md).

## Code

- `zig fmt` and `dart format` decide formatting; [.editorconfig](.editorconfig)
  covers everything else.
- `lowerCamelCase` functions, `TitleCase` types, `snake_case` variables,
  fields, and constants; `snake_case.zig` for modules that do not define one type.
- `//!` describes a module, `///` a public contract. Comment why a rule exists,
  not what the line does.
- Use fixed-width integers for emulated values and keep host sizes separate. Make
  guest wrapping and endianness explicit. For non-obvious hardware behaviour,
  name the rule and cite GBATEK, the hardware documentation, or a test ROM.
- Pass allocators explicitly and say who frees the memory. Keep platform I/O out
  of the core. Return an error for unsupported input instead of treating it as
  valid.

## Tests and fixtures

- Tests live next to the code and are named after observable behaviour, for
  example `"ARM ADD wraps at 32 bits"`.
- Every fixed hardware bug gets a deterministic regression test wired into
  `zig build test`. Tests never depend on the host clock, a GUI, the network, or
  someone's ROM collection.
- Commit only redistributable fixtures, with the source and build instructions
  beside each ROM. Never commit commercial ROMs, BIOS dumps, saves, or external
  test-ROM checkouts.
- `python -B tools/compat/test_run_baseline.py` exercises the r94 result parser
  without an external ROM, as CI does.

## Static analysis

[ZLint](https://github.com/DonIsaac/zlint/releases/tag/v0.10.0) v0.10.0 is
optional: install it and run `zig build lint`, or pass
`-Dzlint=/path/to/zlint`. Rules live in [zlint.json](zlint.json).
`homeless-try` fails the step; the warnings do not block CI. `duplicate-case`
is off because distinct MMIO registers can share a switch body, and `no-print`
is off because the host tools and tests print diagnostics on purpose. On Windows,
run from the project root without explicit file or config arguments, which
`zlint` 0.10.0 can otherwise mis-handle.

The Python runners type-check with
`npx --yes pyright@1.1.414 tools/compat`, which CI runs on Ubuntu alongside the
parser tests. Annotate new containers rather than letting a checker infer a union
from mixed contents.

## Commits

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/):
`type(scope): summary` in short imperative English, with `feat`, `fix`,
`docs`, `test`, `refactor`, `build`, `ci`, or `chore`.

```text
feat(video): render Mode 3 pixels
fix(cpu): preserve carry on a zero shift
test(bus): cover VRAM mirroring
```

Mark breaking changes with `!` and a `BREAKING CHANGE:` footer, and reuse the
same title when squash merging. The convention applies to new work; leave
existing history alone.
