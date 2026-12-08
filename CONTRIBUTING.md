# Contributing

## Before opening a pull request

Use the Zig version documented in the [README](README.md). Keep each change focused and run:

```sh
zig fmt build.zig build.zig.zon src tests tools
zig build frame-dump
zig build test
```

Changes under `mobile/` also need the Flutter checks:

```sh
cd mobile
dart format lib test
flutter analyze
flutter test
```

The CI workflow checks the same format, build, and test commands. In a PR, explain the behavior change, how it was verified, and any known limitations. Update the [changelog](CHANGELOG.md) under `[Unreleased]` for user-visible changes; routine refactors and internal-only tests do not need an entry. Use Keep a Changelog categories as applicable: Added, Changed, Deprecated, Removed, Fixed, Security. On release, move those entries to a dated version heading and leave a new Unreleased section.

## Zig style and comments

- Let `zig fmt` decide formatting. Use `lowerCamelCase` for functions, `TitleCase` for types, and `snake_case` for variables, fields, and ordinary constants. Use `snake_case.zig` for modules that do not primarily define a single type.
- Use `//!` for the module's purpose and `///` for public API contracts. Document ownership, lifetimes, units, and meaningful errors where applicable. Write short English comments that explain why a rule exists rather than restating code.
- Prefer fixed-width integers for emulated values; keep host sizes separate. Make guest wrapping and endianness explicit. Comments for non-obvious hardware behavior should name the hardware rule and cite a reference or test ROM where available.
- Pass an allocator explicitly when needed and state who frees memory. Keep platform I/O out of the emulator core. Return errors for unsupported or invalid input rather than silently treating it as valid.

## Tests and fixtures

- Put unit tests next to the code they cover. Name tests after observable behavior, e.g. `"ARM ADD wraps at 32 bits"`.
- Add a deterministic regression test for each fixed hardware bug when practical. Include integration tests under `tests/` when needed and wire them into `zig build test`. Do not rely on the host clock, GUI, network, or local ROM collection.
- Add only redistributable fixtures. Keep self-authored test ROM source and build instructions with the fixture; do not commit commercial ROMs, proprietary BIOS dumps, saves, or the external reference checkouts.

## Tools and reference checks

`tools/` holds development harnesses. They are not part of the emulator or its test suite, and CI runs only the Zig format, build, and test steps.

- `tools/compare_frames.ps1` compares the headless frame dump against the mGBA libretro core. Pass the core as a local file, for example `mgba_libretro.dll` from the [libretro buildbot](https://buildbot.libretro.com/nightly/windows/x86_64/latest/mgba_libretro.dll.zip). The pinned reference version and current results are recorded in [docs/architecture.md](docs/architecture.md).
- C helpers follow [`.clang-format`](.clang-format) and the minimal check set in [`.clang-tidy`](.clang-tidy): run `clang-format -i tools/*.c` and `clang-tidy tools/*.c`. Both must report nothing, and the file must compile cleanly under `zig cc -std=c11 -Wall -Wextra -Wpedantic`.
- [`compile_flags.txt`](compile_flags.txt) gives clangd the same language standard and warning flags, so the editor reports what those gates report instead of guessing. Keep tool configuration in the repository: clangd, clang-format, and clang-tidy also search parent directories and the home directory, so a user-wide file silently changes what this project checks and formats.
- PowerShell helpers follow the PSScriptAnalyzer formatter: `Invoke-Formatter` must leave them unchanged, and `Invoke-ScriptAnalyzer -Path tools/compare_frames.ps1` must report nothing.

Zig linting uses [`.zlint.json`](.zlint.json) with `zlint src tests tools`. It is
optional today: the Windows build of zlint 0.10.0 misreads path arguments and
reports every run as zero files, so the rules are configured but not yet a gate.

`.clang-tidy` stays deliberately small. Its checks catch real readability problems here, while the default set mostly demands renames in a thin binding whose names mirror the libretro API.

## Git commits

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/): `type(scope): summary`, with an optional scope and a short imperative English summary. Common types: `feat`, `fix`, `docs`, `test`, `refactor`, `build`, `ci`, and `chore`. Examples:

```text
feat(video): render Mode 3 pixels
fix(cpu): preserve carry on a zero shift
test(bus): cover VRAM mirroring
```

Use `!` and/or a `BREAKING CHANGE:` footer for breaking changes. Use the same format for PR titles when squash merging. This convention applies to new work; do not rewrite existing history to enforce it.
