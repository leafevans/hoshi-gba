# HoshiGBA

A Game Boy Advance (GBA) emulator built from scratch in Zig.

**Status:** HoshiGBA targets mobile devices, starting with Android. The Zig core runs self-authored test ROMs without a frontend. An Android APK is not available yet, and commercial ROM compatibility is not supported.

The desktop frontend has been removed. Host-side tooling remains available for core development and validation.

## Android core library

Build the Zig core without Flutter or the Android SDK:

```sh
zig build android-core -Doptimize=ReleaseSafe
zig build android-core -Dandroid-arch=x86_64 -Doptimize=ReleaseSafe --prefix zig-out/android-x86_64
```

The first command produces `zig-out/lib/libhoshi_mobile.so` for ARM64 (`arm64-v8a`). The second builds the same library for an x86-64 Android emulator under a separate prefix. These are native libraries, not installable APKs.

The [mobile C ABI](src/mobile.zig) exposes `hoshi_create`, `hoshi_run_frame`, and `hoshi_destroy`. Creation copies ROM bytes (returns null on failure). Each handle must be used serially and destroyed once. The caller supplies a buffer of at least 38,400 `uint16_t` elements and a ten-bit pressed-key mask in GBA KEYINPUT order. A successful frame writes row-major 240x160 RGB555 (red in bits 0-4) at VBlank. The frame call returns 0 on success, 1 for invalid arguments, or 2 for a guest execution fault, leaving the output unchanged on failure.

## Development

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests tools
```

- [Fixture instructions](tests/fixtures/README.md): rebuild the original ROM or run it in mGBA for comparison.
- [Contributing](CONTRIBUTING.md): Zig style, comments, testing, and Git conventions.
- [Architecture](docs/architecture.md): core/host boundary and current limitations.
- [Changelog](CHANGELOG.md): user-visible changes and release history.
- [License](LICENSE)
