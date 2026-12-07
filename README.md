# HoshiGBA

A Game Boy Advance (GBA) emulator built from scratch in Zig.

**Status:** HoshiGBA targets mobile devices, starting with Android. The Zig core runs self-authored test ROMs without a frontend. An Android APK is not available yet, and commercial ROM compatibility is not supported.

The desktop frontend has been removed. Host-side tooling remains available for core development and validation.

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
