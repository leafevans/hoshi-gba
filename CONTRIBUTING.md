# Contributing

## Before opening a pull request

Use the Zig version documented in the [README](README.md). Keep each change focused and run:

```sh
zig fmt build.zig build.zig.zon src tests
zig build
zig build test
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

## Git commits

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/): `type(scope): summary`, with an optional scope and a short imperative English summary. Common types: `feat`, `fix`, `docs`, `test`, `refactor`, `build`, `ci`, and `chore`. Examples:

```text
feat(video): render Mode 3 pixels
fix(cpu): preserve carry on a zero shift
test(bus): cover VRAM mirroring
```

Use `!` and/or a `BREAKING CHANGE:` footer for breaking changes. Use the same format for PR titles when squash merging. This convention applies to new work; do not rewrite existing history to enforce it.
