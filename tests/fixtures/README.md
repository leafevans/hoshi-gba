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

## Timer IRQ fixture

[timer_irq.s](<timer_irq.s>) builds [timer_irq.gba](<timer_irq.gba>), a headless BIOS-HLE regression. The guest configures TM0 and its IRQ callback, observes and acknowledges IF in the callback, disables the timer, and writes a completion marker after returning to mainline. It has a padded cartridge entry point rather than a hardware boot header.

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/timer_irq.s -o timer_irq.o
zig objcopy -O binary -j .text timer_irq.o tests/fixtures/timer_irq.gba
```

Expected SHA-256: `54a656780caf8e684fbf8b899cfcc5baa7bbcc0f5c5a788a67a1097bdd217c5a`.

## Timer and DMA timing probe

[timing_probe.s](<timing_probe.s>) builds [timing_probe.gba](<timing_probe.gba>). It writes two TM0 measurements to the first two Mode 3 pixels: the first counter read after enabling it at `/1`, and the counter delta across an immediate 64-word DMA3 transfer from EWRAM to IWRAM. The delta includes guest instructions around the transfer; it is not the isolated DMA duration.

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -x assembler-with-cpp -c tests/fixtures/timing_probe.s -o .zig-cache/timing_probe.o
zig objcopy -O binary -j .text .zig-cache/timing_probe.o tests/fixtures/timing_probe.gba
.\tools\compare_frames.ps1 -MgbaDll .zig-cache/mgba/mgba_libretro.dll -Rom tests/fixtures/timing_probe.gba -Keys 0,0 -SampleFrames 2
```

Expected ROM SHA-256: `07ff1bd878ac7a1b863c5e24afa46123cb347ff8185860c9caf76c4b7c61462b`. To reproduce the controls, build with `-DDMA_WORDS=16` or `-DDMA_WORDS=64` and `-DDMA_ENABLED=0` or `-DDMA_ENABLED=1`, using distinct output paths. For each emulator, subtract the second pixel of the disabled run from the second pixel of the enabled run at the same length. The full-frame comparison still reports differences from surrounding instruction timing; see the [timing baseline](<../../docs/architecture.md#timing-baseline>) for the measured values.
