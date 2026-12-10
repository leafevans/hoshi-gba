# HoshiGBA

A Game Boy Advance emulator in Zig with a Flutter frontend for Android.

The core includes an ARM7TDMI interpreter, DMA and timers, a scanline renderer
for modes 0-5, PSG and direct-sound audio, and SRAM, EEPROM, and FLASH saves. The
Android app includes a bundled self-authored ROM, a file picker for other
`.gba` files, touch controls, and settings.

## Quick start

Install Zig 0.17.1 and run from the repository root:

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests tools
zig build frame-dump
```

No BIOS image or external ROM is needed for the built-in tests. For the public
suite, see the [suite setup and baseline](tools/README.md#suite-baseline). The
video baseline is **6/7 pixel-exact**. Commercial ROM compatibility is not claimed.

## Guides

- [Android build and device checks](mobile/README.md), including standalone native builds
- [Architecture and C ABI](docs/architecture.md)
- [Headless tools](tools/README.md)
- [Timing model and known gaps](docs/timing-model.md)
- [Contributing](CONTRIBUTING.md) and [changelog](CHANGELOG.md)

## License

[Mozilla Public License 2.0](LICENSE). Copyright (c) 2026 LeafEvans.
Third-party code retains its original notices; see [THIRD_PARTY.md](THIRD_PARTY.md).
