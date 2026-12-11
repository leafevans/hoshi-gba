# HoshiGBA

[![CI](https://github.com/leafevans/hoshi-gba/actions/workflows/ci.yml/badge.svg)](https://github.com/leafevans/hoshi-gba/actions/workflows/ci.yml)

A Game Boy Advance emulator written in Zig, with a Flutter frontend for Android.

The core is a host-free ARM7TDMI interpreter with the full GBA memory map, a
scanline PPU for modes 0-5, PSG and direct sound, four DMA channels, four
timers, serial I/O, high-level BIOS services, and SRAM/EEPROM/FLASH saves. The
Android app wraps it in a handheld shell with a local game library, touch
controls, saves, and settings.

## Status

The core is validated against self-authored fixtures and, optionally, the public
test suites:

| Area | Result |
| --- | --- |
| mGBA suite: Timing / Memory / DMA / BIOS math / Timer IRQ / I/O read | 2020/2020, 1552/1552, 1244/1244, 615/615, 90/90, 130/130 |
| mGBA suite: Video | 6 of 7 cases pixel-exact |
| Timer count-up / Misc edge | 729/936, 7/12 |
| gba-tests (jsmolka, Alyosha, png183) and hw-test | partial; see [tools/README.md](tools/README.md) |

Commercial ROM compatibility is not claimed. The suites and the fixtures in
`tests/` are the validation surface.

## Requirements

Zig 0.17.1 for the core. The Android shell additionally needs Flutter 3.50.2 and
the Android SDK with the NDK. Python 3.8+ is only needed for the external suite
runners.

## Build and test

```sh
zig build test --summary all     # core, C ABI, and ROM integration tests
zig fmt --check build.zig build.zig.zon src tests tools
zig build frame-dump             # headless ROM runner
```

Neither a BIOS image nor an external ROM is needed: the tests embed
self-authored fixtures and use high-level BIOS emulation.

## Project layout

| Path | Contents |
| --- | --- |
| `src/` | Emulator core, machine wrapper, and C ABI (`src/mobile.zig`) |
| `tests/` | Headless integration tests and ROM fixtures |
| `tools/` | Frame dumper and compatibility runners |
| `mobile/` | Flutter Android shell |
| `docs/` | Architecture and timing notes |

## Documentation

- [Architecture](docs/architecture.md): module map, core loop, video, audio, saves, C ABI.
- [Timing model](docs/timing-model.md): how guest cycles are counted, and where the model still misses.
- [Cycle-accurate core](docs/cycle-core.md): the in-progress per-cycle timing rewrite.
- [Host tooling](tools/README.md), [Android shell](mobile/README.md), [test fixtures](tests/fixtures/README.md).
- [Contributing](CONTRIBUTING.md) and [changelog](CHANGELOG.md).

## License

[Mozilla Public License 2.0](LICENSE). Copyright (c) 2026 LeafEvans.
Third-party code keeps its original notice; see [THIRD_PARTY.md](THIRD_PARTY.md).
