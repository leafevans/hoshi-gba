# Mode 3 ROM fixture

[mode3.s](<mode3.s>) is the original ARM7TDMI assembly source.
[mode3.gba](<mode3.gba>) is the checked-in, 572-byte ROM image.
No commercial ROM, firmware, logo, or assets are included. The logo field is
zero-filled; mGBA can boot this fixture using its built-in BIOS. Do not expect
it to boot through an original GBA BIOS, which checks the Nintendo logo.

## Rebuild

Run these commands from the repository root with Zig 0.17.1:

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/mode3.s -o tests/fixtures/mode3.o
zig objcopy -O binary -j .text tests/fixtures/mode3.o tests/fixtures/mode3.gba
```

The object is temporary; only the source and raw ROM are needed. The assembly
uses local branches and immediate constants, so extracting .text requires no
linker or address fixups. The expected ROM SHA-256 is
`702ce4e8161ebaba908248a8f584a82434fe1bc62955da1c6c8efa74a790ee36`.

## Run

Open the ROM in mGBA without an external BIOS (or run
`mgba-sdl tests/fixtures/mode3.gba`). It shows a red 16-by-16 block on a black
240-by-160 screen. Its initial top-left position is (112, 72). The D-pad
moves the block by one pixel per axis per frame, clamped to the screen;
opposite directions on the same axis cancel.

For a BIOS-less interpreter, map the ROM at `0x08000000` and start there in
ARM state. The code polls VCOUNT at `0x04000006` for the transition into
VBlank (scanline 160) and samples active-low KEYINPUT at `0x04000130` once
per update. It redraws only when the position changes.

## Mode 0 sprite fixture

[mode0_obj.s](<mode0_obj.s>) builds [mode0_obj.gba](<mode0_obj.gba>), a self-authored ROM with a red sprite that moves with the D-pad, over a blue background and behind a green foreground tile. The sprite's left and right edges are transparent. It updates OAM during VBlank and uses the same zero-filled logo convention as the Mode 3 fixture.

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/mode0_obj.s -o mode0_obj.o
zig objcopy -O binary -j .text mode0_obj.o tests/fixtures/mode0_obj.gba
```

Expected SHA-256: `b1ab397c546bd6a89bff4812a8c0c8b2631d597defa27e4269fcb3c7985efade`.
