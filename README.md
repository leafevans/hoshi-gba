# HoshiGBA

A Game Boy Advance emulator written from scratch in Zig, wrapped in a Flutter
handheld shell for Android.

## Overview

HoshiGBA emulates the GBA from the CPU up: an ARM7TDMI interpreter, the memory
map and I/O registers, DMA, timers, the scanline renderer for all five video
modes, PSG and direct-sound audio, and the SRAM, EEPROM, and FLASH save devices.
The Android shell turns it into a phone-sized handheld: a built-in self-authored
ROM on first launch, a system file picker for other `.gba` files, touch
controls, a settings card for sound and save management, and a background
isolate that owns the native core.

Correctness is measured against the mGBA Test Suite and deterministic fixtures
(see [validation](#validation)); commercial ROM compatibility is not claimed.

## Quick start

### Core

Requires Zig 0.17.1.

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests tools
zig build frame-dump
```

`zig build frame-dump` renders one deterministic frame of the built-in fixture
into `zig-out/`. [`tools/run_suite.ps1`](tools/run_suite.ps1) boots one mGBA
Test Suite section and prints its score; see [tools/README.md](tools/README.md).

### Android

Requires the Android SDK with the Flutter NDK, a Zig toolchain, and Flutter.

```sh
cd mobile
flutter pub get
flutter build apk --debug --target-platform android-x64   # emulator
flutter build apk --debug                                 # device (arm64-v8a + x86_64)
flutter install
```

On networks where `download.flutter.io` is unreachable, set
`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` first. See the
[mobile shell](mobile/README.md) for the app layout, settings, and device checks.

## Android core library

The core can be built without Flutter. It needs the NDK only so the library can
be linked against bionic:

```sh
zig build android-core -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
zig build android-core-x86_64 -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
```

The [mobile C ABI](src/mobile.zig) exposes `hoshi_create`, `hoshi_create_system`,
`hoshi_frame_width`, `hoshi_frame_height`, `hoshi_run_frame`, `hoshi_read_audio`,
`hoshi_save_type`, `hoshi_save_size`, `hoshi_save_data`, `hoshi_load_save`, and
`hoshi_destroy`. Creation copies the ROM bytes and returns null on failure.
`hoshi_create` always builds a GBA machine; `hoshi_create_system` takes 0 GBA,
1 GB, or 2 GBC and returns null for systems that are not implemented yet.
`hoshi_frame_width`/`hoshi_frame_height` report the frame size (240x160 today),
so hosts size their buffers from the machine instead of assuming it. A handle is
single-threaded and destroyed once. A frame call takes a buffer of at least
`width * height` `uint16_t` elements and a ten-bit pressed-key mask in GBA
KEYINPUT order, writes row-major RGB555 (red in bits 0-4) at VBlank, and returns
0 on success, 1 for invalid arguments, or 2 for a guest execution fault, leaving
the output unchanged on failure. `hoshi_read_audio` copies interleaved stereo
16-bit samples at 32768 Hz and returns how many it wrote. The `hoshi_save_*`
calls describe, copy out, and restore the cartridge save device.

## Project layout

| Path | Purpose |
|---|---|
| `src/core/` | CPU, bus, DMA, timers, video, audio, and saves. |
| `src/emulator.zig` | GBA frame loop wiring the modules together. |
| `src/machine.zig` | System-neutral `Machine`/`System` used by hosts. |
| `src/mobile.zig` | C ABI for the Android shell. |
| `mobile/` | Flutter handheld shell. |
| `tools/` | Frame dump and mGBA Test Suite runner. |
| `tests/` | Deterministic fixtures and integration tests. |
| `docs/` | Architecture, timing baselines, and host boundary notes. |

## Validation

| Suite section | Score |
|---|---:|
| BIOS math | 615/615 |
| I/O read | 130/130 |
| DMA | 1244/1244 |
| Timer count-up | 534/936 |
| Timer IRQ | 84/90 |
| Memory | 1484/1552 |
| Video | 0 failures |
| Shifter | 0 failures |
| Carry | 0 failures |
| Multiply long | 0 failures |
| Misc edge | 6 failures |
| SIO read | 0 failures |
| SIO timing | 2 failures |
| Timing | 777 failures |

The first six rows have a fixed result count; the rest report failures because
those sections keep running until their own counters settle.

Scores are measured with the mGBA Test Suite on the fixture ROM; the timing
notes and remaining gaps live in the
[architecture notes](docs/architecture.md#timing-baseline).

## Docs

- [Architecture](docs/architecture.md)
- [Timing model](docs/timing-model.md)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)
- [License](LICENSE): Mozilla Public License 2.0

## License

HoshiGBA is released under the [Mozilla Public License 2.0](LICENSE). Code
ported from permissively licensed references keeps its original notice; see
[THIRD_PARTY.md](THIRD_PARTY.md).
