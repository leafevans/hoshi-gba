# Test fixtures

Every ROM here is self-authored and redistributable. No commercial ROM, logo,
firmware, or assets are included, and the logo fields are zero-filled. The
committed images are the ones `zig build test` embeds through
[tests/integration.zig](../integration.zig).

| File | Role |
| --- | --- |
| `mode3.s`, `mode3.gba` | ARM Mode 3 ROM: block drawing and input. |
| `mode0_obj.s`, `mode0_obj.gba` | Mode 0 OAM sprite behind a foreground tile. |
| `thumb_mode3.s`, `thumb_mode3.c`, `thumb_mode3.gba` | C runtime in Thumb state over a C/Thumb crt0. |
| `timer_irq.s`, `timer_irq.gba` | Timer overflow, IRQ acknowledge, and mainline resume. |
| `timing_probe.s`, `timing_probe.gba` | TM0 measurements around a DMA stall. |
| `bg_reenable.s`, `hblank_handoff.s`, `hblank_dma_priority.s`, `timer_prescale.s` | Manual probes: built and run by hand, not part of `zig build test`. |
| `gba_rom.ld` | Linker script for the C and manual-probe ROMs. |

## Mode 3 ROM fixture

[mode3.s](<mode3.s>) is the original ARM7TDMI assembly source.
[mode3.gba](<mode3.gba>) is the checked-in, 572-byte ROM image.
No commercial ROM, firmware, logo, or assets are included. The logo field is
zero-filled, so the fixture boots in an emulator that does not enforce the
Nintendo logo check; an original GBA BIOS rejects it.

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

Open the ROM in an emulator without an external BIOS (for example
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

## Thumb C fixture

[thumb_mode3.c](<thumb_mode3.c>) is the C program; [thumb_mode3.s](<thumb_mode3.s>) supplies the
cartridge header and the Thumb crt0, and [thumb_mode3.gba](<thumb_mode3.gba>) is the checked-in
image. Building needs the sanitizers disabled because the target is freestanding:

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -mthumb -nostdlib -fno-sanitize=all \
    '-Wl,-T,tests/fixtures/gba_rom.ld' \
    tests/fixtures/thumb_mode3.s tests/fixtures/thumb_mode3.c -o .zig-cache/thumb_mode3.elf
zig objcopy -O binary -j .text .zig-cache/thumb_mode3.elf tests/fixtures/thumb_mode3.gba
```

Checked-in SHA-256: `6dc89442803dc85c6607e1eeb7218db5957d7eb1e4067ac01f9da3f875cec131`.
A different Zig release can produce a different image from the same sources; the
committed file is the one the tests embed.

## Timer and DMA timing probe

[timing_probe.s](<timing_probe.s>) builds [timing_probe.gba](<timing_probe.gba>). It writes two TM0 measurements to the first two Mode 3 pixels: the first counter read after enabling it at `/1`, and the counter delta across an immediate 64-word DMA3 transfer from EWRAM to IWRAM. The delta includes guest instructions around the transfer; it is not the isolated DMA duration.

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -x assembler-with-cpp -c tests/fixtures/timing_probe.s -o .zig-cache/timing_probe.o
zig objcopy -O binary -j .text .zig-cache/timing_probe.o tests/fixtures/timing_probe.gba
zig build frame-dump
./zig-out/bin/hoshi_dump_frame.exe tests/fixtures/timing_probe.gba .zig-cache/timing_probe.rgb555 0 0
```

Expected ROM SHA-256: `07ff1bd878ac7a1b863c5e24afa46123cb347ff8185860c9caf76c4b7c61462b`. To reproduce the controls, build with `-DDMA_WORDS=16` or `-DDMA_WORDS=64` and `-DDMA_ENABLED=0` or `-DDMA_ENABLED=1`, using distinct output paths. For each emulator, subtract the second pixel of the disabled run from the second pixel of the enabled run at the same length. The raw RGB555 frame stores both measurements in its first four bytes; see the [timing model](<../../docs/timing-model.md>) for the measured values.

## Text BG re-enable probe

[bg_reenable.s](<bg_reenable.s>) tests four relative restart delays (32 through
35 IWRAM NOPs after polling VCOUNT), each with zero or one fully disabled
scanlines. Inspect the first pixels of rows 8, 24, 40, 56, 72, 88, 104, and
120 after six frames. White is backdrop, red is a retained sample, and
green is new tile data. Polling adds phase uncertainty; the NOP counts are
not absolute MMIO write cycles. TM0 runs at /1. The first eight little-endian
16-bit SRAM values record the interval between a timer read after the
VCOUNT poll and a second read immediately after the DISPCNT write.

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -nostdlib '-Wl,-T,tests/fixtures/gba_rom.ld' tests/fixtures/bg_reenable.s -o .zig-cache/bg_reenable.elf
zig objcopy -O binary -j .text .zig-cache/bg_reenable.elf .zig-cache/bg_reenable.gba
./zig-out/bin/hoshi_dump_frame.exe .zig-cache/bg_reenable.gba .zig-cache/bg_reenable.rgb555 0 0 0 0 0 0
./zig-out/bin/hoshi_dump_frame.exe --sram .zig-cache/bg_reenable.gba .zig-cache/bg_reenable.sav 0 0 0 0 0 0
```

The raw ROM has a zero-filled logo and needs a loader that accepts that
format. The extracted ROM SHA-256 is
`bc1474af5ce7b160b54d1044b57ddd53077c4b9d0f5dd23f0c808e49ddcc8d42`.

HoshiGBA measures 44, 45, 46, and 47 cycles, each for both histories.
All eight probe rows start with two red pixels followed by green, regardless of the number
of fully disabled scanlines. In the one-disabled-line cases the preceding
row is white, confirming that red is retained from an earlier visible row,
not copied from the preceding composited row. This is an emulator
observation, not a hardware result.

The HoshiGBA instruction trace places the reopen stores at scanline cycles 50, 51, 52, 53, 54, 55, 56, 57, 58, 59 with no intervening disabled scanline, and 50, 51, 53, 54, 55, 56, 57, 58 with one. These are instruction-start timestamps, not MMIO bus phases. The two histories cover overlapping phases; the current renderer shows the same two-pixel prefix in both.

## HBlank DMA handoff probes

Both probes are self-contained ARM7TDMI ROMs. Build and run from the repository
root, using a fresh save each time:

```powershell
zig build frame-dump -Doptimize=ReleaseFast
foreach ($kind in 0,1) {
    $out=".zig-cache/hblank-poll-$kind"
    zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -nostdlib '-Wl,-T,tests/fixtures/gba_rom.ld' "-Wa,-defsym,poll_ldm=$kind" tests/fixtures/hblank_handoff.s -o "$out.elf"
    zig objcopy -O binary -j .text "$out.elf" "$out.gba"
    ./zig-out/bin/hoshi_dump_frame.exe --sram "$out.gba" "$out.sav" (@('0') * 18)
}
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -nostdlib '-Wl,-T,tests/fixtures/gba_rom.ld' tests/fixtures/hblank_dma_priority.s -o .zig-cache/priority.elf
zig objcopy -O binary -j .text .zig-cache/priority.elf .zig-cache/priority.gba
./zig-out/bin/hoshi_dump_frame.exe --sram .zig-cache/priority.gba .zig-cache/priority.sav 0 0 0 0
```

[The polling probe](<hblank_handoff.s>) varies loop entry across eight phases.
It uses LDR (0) or single-register LDMIA (1); the latter advances the address
within the same unmapped region. Each four-byte SRAM record stores the read
count (little-endian u16), VCOUNT after leaving the loop (u8), and a hit flag
(u8). Byte 32 must be 0x5A. The cap is 4096 reads; capped misses are not hits.

[The priority probe](<hblank_dma_priority.s>) arms DMA1 and DMA3 to copy TM0
on the same eight visible-line HBlanks. Each eight-byte record holds the two
timer words in priority order. Both high halves must be 0x0080. Subtract the
low halves modulo 65536 to measure the interval between the two reads;
byte 64 must be 0x5A. This measures relative sample times, not the duration
of either transfer in isolation. Both ROMs have zero-filled logo fields.

## Timer prescaler start probe

[timer_prescale.s](<timer_prescale.s>) starts TM0 at sixteen adjacent TM1
phases (16 through 31 modulo 64). It runs /1 first (reload `0xFFC0`), then
/64 (reload `0xFFFE`). Each three-byte SRAM record contains the low byte of
TM1 before enabling TM0, then the elapsed cycles when polling observes the
first increment and the overflow flag. Byte 96 is `0x5A` on completion. These
measurements include polling and timer-read overhead.

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -nostdlib '-Wl,-T,tests/fixtures/gba_rom.ld' tests/fixtures/timer_prescale.s -o .zig-cache/timer-prescale.elf
zig objcopy -O binary -j .text .zig-cache/timer-prescale.elf .zig-cache/timer-prescale.gba
./zig-out/bin/hoshi_dump_frame.exe --sram .zig-cache/timer-prescale.gba .zig-cache/timer-prescale.sav 0 0 0
```

The ROM has a zero-filled logo. SHA-256: `db303950c30bad8d49b2ef29a2b4141f8ae5c1ce685c7942a0dae2191074e2d1`.
HoshiGBA observes the first increment and overflow after 21 and 78 cycles
for /1, and 84 and 148 cycles for /64, at every sampled phase.
