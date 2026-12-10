# HoshiGBA

A Game Boy Advance emulator written from scratch in Zig, with a Flutter
handheld shell for Android.

HoshiGBA models the GBA from the CPU up: an ARM7TDMI interpreter, the memory map
and I/O registers, DMA, timers, a scanline renderer for all five video modes,
PSG and direct-sound audio, and SRAM/EEPROM/FLASH saves. The Android shell turns
it into a phone-sized handheld: a built-in self-authored ROM, a system file
picker for other `.gba` files, touch controls, settings, and a background
isolate that owns the native core.

Correctness is measured against a public GBA test suite and deterministic
fixtures. Commercial ROM compatibility is not claimed.

## Validation

| Section | Result |
| --- | ---: |
| Timing (20 slots x 132 tests) | **2020/2020** |
| Memory | **1552/1552** |
| DMA | 1244/1244 |
| BIOS math | 615/615 |
| I/O read | 130/130 |
| Timer count-up | 691/936 |
| Timer IRQ | **90/90** |
| Shifter / Carry / Multiply long / SIO read | All pass |
| Video | Visual comparison required |
| Misc edge | 7/12 |
| SIO timing | 4/4 |

The headless harness reads the full matrix from the suite's debug console, so
scores are not truncated by the 32 KiB SRAM summary. The timing notes live in
[docs/timing-model.md](docs/timing-model.md).

## Quick start

Requires Zig 0.17.1.

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests tools
zig build frame-dump                       # one deterministic fixture frame
./tools/run_suite.ps1 -Suite 2 -Frames 400  # one test-suite section
```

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
`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` first. See
[mobile/README.md](mobile/README.md) for the app layout and device checks.

### Core library without Flutter

The C ABI only needs the NDK so the library links against bionic:

```sh
zig build android-core        -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
zig build android-core-x86_64 -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
```

[src/mobile.zig](src/mobile.zig) exposes `hoshi_create`, `hoshi_create_system`,
`hoshi_frame_width`, `hoshi_frame_height`, `hoshi_run_frame`,
`hoshi_read_audio`, `hoshi_save_type`, `hoshi_save_size`, `hoshi_save_data`,
`hoshi_load_save`, and `hoshi_destroy`. A handle is single-threaded and
destroyed once; `hoshi_run_frame` writes row-major RGB555 at VBlank and returns
0 on success, 1 for invalid arguments, or 2 for a guest fault.

## Layout

| Path | Purpose |
| --- | --- |
| `src/core/` | CPU, bus, DMA, timers, video, audio, saves, HLE BIOS. |
| `src/emulator.zig` | GBA frame loop wiring the modules together. |
| `src/machine.zig` | System-neutral `Machine`/`System` used by hosts. |
| `src/mobile.zig` | C ABI for the Android shell. |
| `mobile/` | Flutter handheld shell. |
| `tools/` | Frame dump and test-suite runners. |
| `tests/` | Deterministic fixtures and integration tests. |
| `docs/` | Architecture and timing notes. |

## Docs

- [Architecture](docs/architecture.md)
- [Timing model](docs/timing-model.md)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)
- [License](LICENSE): Mozilla Public License 2.0

Copyright (c) 2026 LeafEvans. Third-party code keeps its original notice; see
[THIRD_PARTY.md](THIRD_PARTY.md).
