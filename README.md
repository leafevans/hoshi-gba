# HoshiGBA

A Game Boy Advance (GBA) emulator built from scratch in Zig.

**Status:** HoshiGBA targets Android. The Flutter shell runs a built-in self-authored Mode 0 ROM on a phone-sized handheld UI with touch controls, and can open another `.gba` file through the system picker. The core synthesizes PSG and direct-sound audio at 32768 Hz and the Android shell streams it through a streaming AudioTrack. Saves are detected per cartridge (SRAM, EEPROM, or FLASH) and kept in the app's files directory on Android; settings are not implemented, and commercial ROM compatibility is not supported.

The desktop frontend has been removed. Host-side tooling remains for core development and validation.

## Run on Android

The APK builds the Zig core itself, so a local Android SDK with the Flutter NDK version, the pinned Zig toolchain, and `flutter pub get` are all that is needed.

```sh
cd mobile
flutter build apk --debug                        # device (arm64-v8a + x86_64)
flutter build apk --debug --target-platform android-x64   # emulator
flutter install
```

On networks where `download.flutter.io` is unreachable, set `FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` first. See the [mobile shell](mobile/README.md) for the app layout and checks.

## Android core library

The core can be built without Flutter. It needs the NDK only so the library can be
linked against bionic:

```sh
zig build android-core -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
zig build android-core-x86_64 -Doptimize=ReleaseSafe -Dandroid-ndk=<ndk root>
```

The [mobile C ABI](src/mobile.zig) exposes `hoshi_create`, `hoshi_create_system`, `hoshi_frame_width`, `hoshi_frame_height`, `hoshi_run_frame`, `hoshi_read_audio`, `hoshi_save_type`, `hoshi_save_size`, `hoshi_save_data`, `hoshi_load_save`, and `hoshi_destroy`. Creation copies ROM bytes (returns null on failure). `hoshi_create` always builds a GBA machine; `hoshi_create_system` takes 0 GBA, 1 GB, or 2 GBC, and returns null for systems that are not implemented yet. `hoshi_frame_width`/`hoshi_frame_height` report the frame size (240x160 today), so hosts size their buffers from the machine instead of assuming it. Each handle must be used serially and destroyed once. The caller supplies a buffer of at least `width * height` `uint16_t` elements and a ten-bit pressed-key mask in GBA KEYINPUT order. A successful frame writes row-major RGB555 (red in bits 0-4) at VBlank. The frame call returns 0 on success, 1 for invalid arguments, or 2 for a guest execution fault, leaving the output unchanged on failure. `hoshi_read_audio` copies interleaved stereo 16-bit samples at 32768 Hz into a caller buffer and returns how many samples it wrote. `hoshi_save_type` and `hoshi_save_size` describe the cartridge save device, `hoshi_save_data` copies its bytes out, and `hoshi_load_save` restores them.

## Development

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests tools
```

- [Fixture instructions](tests/fixtures/README.md): rebuild the original ROM or run it in mGBA for comparison.
- [Suite runner](tools/run_suite.ps1): boot one mGBA Test Suite section and read its score.
- [Contributing](CONTRIBUTING.md): Zig style, comments, testing, and Git conventions.
- [Architecture](docs/architecture.md): core/host boundary and current limitations.
- [Changelog](CHANGELOG.md): user-visible changes and release history.
- [License](LICENSE)
