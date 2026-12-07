# HoshiGBA

A Game Boy Advance (GBA) emulator built from scratch in Zig.

**Status:** The first Windows desktop milestone runs a self-authored Mode 3 ROM. It displays a red block that the arrow keys can move. Commercial ROM compatibility is not supported.

## Run the demo on Windows

Use Zig **0.17.1** and a matching [SDL 3.2 or newer runtime](https://github.com/libsdl-org/SDL/releases). Build first, then place `SDL3.dll` beside `hoshi_gba.exe` in `zig-out/bin`. Run from the repository root:

```powershell
zig build
.\zig-out\bin\hoshi_gba.exe tests/fixtures/mode3.gba
```

Use the arrow keys to move the block and Esc to close. For a short launch check, append `--frames 6`. Desktop rendering is verified on Windows; building and running tests does not require SDL.

## Development

```sh
zig build test --summary all
zig fmt --check build.zig build.zig.zon src tests
```

- [Fixture instructions](tests/fixtures/README.md): rebuild the original ROM or run it in mGBA for comparison.
- [Contributing](CONTRIBUTING.md): Zig style, comments, testing, and Git conventions.
- [Architecture](docs/architecture.md): core/host boundary and current limitations.
- [Changelog](CHANGELOG.md): user-visible changes and release history.
- [License](LICENSE)
