# Test fixtures

Every ROM here is self-authored and redistributable. No commercial ROM, logo,
firmware, or assets are included, and the logo fields are zero-filled. The
committed images listed below are the ones `zig build test` embeds through
[tests/integration.zig](../integration.zig); the probes are manual tools and are
not part of the test run.

| File | Role |
| --- | --- |
| `mode3.s`, `mode3.gba` | ARM Mode 3 ROM: block drawing and input. |
| `mode0_obj.s`, `mode0_obj.gba` | Mode 0 OAM sprite behind a foreground tile. |
| `thumb_mode3.s`, `thumb_mode3.c`, `thumb_mode3.gba` | C runtime in Thumb state over a C/Thumb crt0. |
| `timer_irq.s`, `timer_irq.gba` | Timer overflow, IRQ acknowledge, and mainline resume. |
| `timing_probe.s`, `timing_probe.gba` | TM0 measurements around a DMA stall. |
| `probes/*.s` | Manual probes: built and run by hand. |
| `gba_rom.ld` | Linker script for the C and manual-probe ROMs. |

Build commands run from the repository root with Zig 0.17.1. Intermediate
objects belong in `.zig-cache/`; only the source and the raw ROM are committed.
A different Zig release can produce a different image from the same sources, so
the committed file is the one the tests embed.

## Mode 3

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/mode3.s -o .zig-cache/mode3.o
zig objcopy -O binary -j .text .zig-cache/mode3.o tests/fixtures/mode3.gba
```

SHA-256 `702ce4e8161ebaba908248a8f584a82434fe1bc62955da1c6c8efa74a790ee36`.
The assembly uses local branches and immediate constants, so extracting `.text`
needs no linker or address fixups. The ROM shows a red 16-by-16 block at
(112, 72) on a black 240x160 screen; the D-pad moves it one pixel per axis per
frame, clamped to the screen, and opposite directions on one axis cancel. It
polls `VCOUNT` for the VBlank transition and samples active-low `KEYINPUT` once
per update, redrawing only when the position changes. For a BIOS-less
interpreter, map it at `0x08000000` and start there in ARM state.

## Mode 0 sprite

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/mode0_obj.s -o .zig-cache/mode0_obj.o
zig objcopy -O binary -j .text .zig-cache/mode0_obj.o tests/fixtures/mode0_obj.gba
```

SHA-256 `b1ab397c546bd6a89bff4812a8c0c8b2631d597defa27e4269fcb3c7985efade`.
A red sprite moves with the D-pad over a blue background and behind a green
foreground tile; the sprite's left and right edges are transparent, and OAM is
updated during VBlank.

## Timer IRQ

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -c tests/fixtures/timer_irq.s -o .zig-cache/timer_irq.o
zig objcopy -O binary -j .text .zig-cache/timer_irq.o tests/fixtures/timer_irq.gba
```

SHA-256 `54a656780caf8e684fbf8b899cfcc5baa7bbcc0f5c5a788a67a1097bdd217c5a`.
A headless BIOS-HLE regression: the guest configures TM0 and its callback,
observes and acknowledges `IF` in the callback, disables the timer, and writes a
completion marker after returning to mainline. It has a padded cartridge entry
point rather than a hardware boot header.

## Thumb C

```sh
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -mthumb -nostdlib -fno-sanitize=all \
    '-Wl,-T,tests/fixtures/gba_rom.ld' \
    tests/fixtures/thumb_mode3.s tests/fixtures/thumb_mode3.c -o .zig-cache/thumb_mode3.elf
zig objcopy -O binary -j .text .zig-cache/thumb_mode3.elf tests/fixtures/thumb_mode3.gba
```

The sanitizers are disabled because the target is freestanding. SHA-256
`6dc89442803dc85c6607e1eeb7218db5957d7eb1e4067ac01f9da3f875cec131`.

## Timer and DMA timing probe

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -x assembler-with-cpp -c tests/fixtures/timing_probe.s -o .zig-cache/timing_probe.o
zig objcopy -O binary -j .text .zig-cache/timing_probe.o tests/fixtures/timing_probe.gba
zig build frame-dump
./zig-out/bin/hoshi_dump_frame.exe tests/fixtures/timing_probe.gba .zig-cache/timing_probe.rgb555 0 0
```

SHA-256 `07ff1bd878ac7a1b863c5e24afa46123cb347ff8185860c9caf76c4b7c61462b`.
The ROM writes two TM0 measurements to the first two Mode 3 pixels: the first
counter read after enabling the timer at `/1`, and the counter delta across an
immediate 64-word DMA3 transfer from EWRAM to IWRAM. The delta includes the guest
instructions around the transfer; it is not the isolated DMA duration. For the
controls, build with `-DDMA_WORDS=16` or `-DDMA_WORDS=64` and
`-DDMA_ENABLED=0` or `-DDMA_ENABLED=1` to distinct output paths, then subtract
the disabled run's second pixel from the enabled run's at the same length.

## Manual probes

Each probe is a self-contained ARM7TDMI ROM; build it against
`tests/fixtures/gba_rom.ld` and run it with the frame dumper or `--sram`, using
a fresh save each time. They all have zero-filled logo fields and need a loader
that accepts that format.

| Probe | Measures |
| --- | --- |
| `probes/fetch_probe.s` | The mGBA START/END window with the prefetcher off and on, published as Mode 3 pixels. |
| `probes/loop_probe.s`, `loop_mem_probe.s`, `loop_lit_probe.s`, `loop_dense_probe.s`, `loop_long_probe.s` | Loop throughput as the body grows through data accesses, literals, and instruction count. |
| `probes/c_loop_probe.s`, `.c` | A compiler-generated C loop, the cycle-model regression target. |
| `probes/bg_reenable.s` | Four relative restart delays, each with zero or one disabled scanline. |
| `probes/hblank_handoff.s` | Loop entry across eight phases, with LDR or single-register LDMIA. |
| `probes/hblank_dma_priority.s` | Two HBlank DMA channels sampling TM0 on the same visible lines. |
| `probes/timer_prescale.s` | TM0 start at sixteen adjacent TM1 phases. |

Build pattern:

```powershell
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -nostdlib '-Wl,-T,tests/fixtures/gba_rom.ld' tests/fixtures/probes/hblank_dma_priority.s -o .zig-cache/priority.elf
zig objcopy -O binary -j .text .zig-cache/priority.elf .zig-cache/priority.gba
./zig-out/bin/hoshi_dump_frame.exe --sram .zig-cache/priority.gba .zig-cache/priority.sav 0 0 0 0
```

`bg_reenable` needs six NOP key arguments, `hblank_handoff` needs eighteen
`0` arguments and varies `-Wa,-defsym,poll_ldm=0` or `1`, and `timer_prescale`
needs three. `c_loop_probe` is built from its `.s` and `.c` pair with the linker
script. The readings and their interpretation are in
[cycle-core.md](../../docs/cycle-core.md).
