# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part
of `zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM runner: frame export, save dumps, test-suite console and numeric logs, and PC/timer/serial/timing traces. Built by `zig build frame-dump`. |
| `compat/run_baseline.py` | Verifies and replays the complete r94 regression baseline. |
| `compat/run_jsmolka.py` | Runs one pinned gba-tests profile. |
| `compat/run_screen_suite.py` | Runs a suite that prints its results to the libgba console. |
| `compat/timing-deltas.py` | Prints measured-versus-expected timing differences from an r94 run (`--score`, `--group`). |
| `compat/test_run_*.py` | Unit tests for the result parsers; no ROM needed. |

## Frame dumper

Prefix a mode with `--cheats <file>` to load a decrypted code list.

```powershell
zig build frame-dump
.\zig-out\bin\hoshi_dump_frame.exe --probe path\to\suite.gba 120
```

The probe sends no input and stops at the requested VBlank sample or at the first
guest fault, which reports the frame, guest PC, instruction, and address.
Reaching the frame limit only proves no fault was reported; it does not prove the
ROM reached its menu or passed a case.

Prefix any mode with `--cheats <file>` to load a decrypted code list.

Modes, in dispatch order:

- `--bios <bios.bin> <rom> <out> <keys...>`: load a local BIOS image (never
  committed).
- `--probe <rom> <frames>`: boot without input and report the final PC.
- `--sram <rom> <out.sav> <keys...>`: dump the save region.
- `--sram-debug <rom> <out.sav> <log> <keys...>`: also capture the debug console
  to `<log>` and the guest's numeric log to `<log>.log`. The numeric sidecar is
  the complete, untruncated result list, and it is what the timing harness reads.
- `--trace-pc`, `--trace-timer`, `--trace-timing <steps>`: print frame PCs,
  timer and IRQ changes, or instruction addresses with CPSR and cycle timestamps.
- `--trace-sio`: compare serial completion with the boundary that observes it,
  reporting the ARM Halt return, IRQ vector, and TM0 stop when observed.

## mGBA suite baseline

The baseline uses the [official r94 archive](https://s3.amazonaws.com/mgba/tests/suite-v0-r94.zip),
source revision `e6942030d25ffe3ba76c72b73a86da073ec857cc`. The extracted ROM
SHA-256 is `8cf68cd31c5468a70aca8a1c5b63dc372fe755c40b446cf6aa6d0fc6e3a1f035`.
Download and extract it locally; neither the ROM nor a BIOS is vendored.

```powershell
zig build frame-dump -Doptimize=ReleaseFast
python tools/compat/run_baseline.py --rom path/to/suite.gba --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/r94-check --revision $(git rev-parse HEAD)
```

Use a new output directory per run and give dirty builds a distinct revision
label. The report records the build label, core and ROM SHA-256, and the built-in
HLE BIOS mode, then lists new passes, regressions, and the remaining failures.
Video is reported separately: the runner hides the viewer labels, compares RGB555
pixels, and checks the guest-rendered expected views against pinned frame hashes.
Exit status is 0 for no new regressions, 1 for a regression, and 2 for invalid
inputs or an incomplete run; existing failures do not fail the gate. CI runs only
the bundled tests and never downloads a ROM.

| Suite | Result |
| --- | --- |
| Timing | 2020/2020 pass |
| Memory | 1552/1552 pass |
| DMA | 1244/1244 pass |
| BIOS math | 615/615 pass |
| Timer IRQ | 90/90 pass |
| I/O read | 130/130 pass |
| Timer count-up | 936/936 pass |
| Shifter / Carry / Multiply long / SIO read | 140/140, 93/93, 72/72, 90/90 pass |
| SIO timing | 4/4 pass |
| Misc edge | 7/12 pass |
| Video (separate frame comparison) | 6/7 pixel-exact |

Scores are read from the suite's full debug-console matrix, not the truncated
32 KiB SRAM summary. The table is the default timing model, re-measured on the
current tree. The ROM-level counts below come from the same build. [timing-model.md](../docs/timing-model.md)
covers what the remaining gaps need.

## Desktop benchmarks

Build the same driver against both revisions, changing only the core source
and the output name. Run from the repository root with Zig 0.17.1:

```powershell
zig build-exe -OReleaseFast --dep hoshi_gba '-Mroot=tools/bench.zig' -OReleaseFast '-Mhoshi_gba=src/root.zig' '-femit-bin=.zig-cache/before.exe'
# Repeat for the candidate with -femit-bin=.zig-cache/after.exe
python -B tools/bench.py .zig-cache/before.exe .zig-cache/after.exe --frames 240 --runs 6
```

The runner alternates both executables, excludes one warm-up per workload,
and reports median wall time including process startup and hashing. Each run
hashes every frame, audio samples, registers, timer counters, cycle count and
(for DMA) destination bytes. Any mismatch stops the comparison. The bundled
Mode 3 fixture runs alone, with cascading timers, with repeating HBlank DMA,
and with a square-wave mixer. Use `--rom path/to/suite.gba` for an additional
no-input replay. Compare only on the same host and architecture.

## gba-tests profiles

Three pinned upstream checkouts are supported. Fetch the checkout, check out the
revision in the matching ROM manifest, and run the profile; the runner verifies
every ROM and font hash before starting.

```powershell
git clone https://github.com/png183/gba-tests.git .zig-cache/png183
git -C .zig-cache/png183 checkout --detach 87937453b780e7fafc64eef80b89293ead9c636c
python -B tools/compat/run_jsmolka.py --profile png183 --suite .zig-cache/png183 --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/png183-check --revision $(git rev-parse HEAD)
```

| Profile | ROM manifest | Pass | Guest fail | Undetermined |
| --- | --- | ---: | ---: | ---: |
| [jsmolka](https://github.com/jsmolka/gba-tests) | [13 ROMs](compat/jsmolka-roms.json) | 8 | 2 | 3 |
| [Alyosha](https://github.com/alyosha-tas/gba-tests) | [133 ROMs](compat/alyosha-roms.json) | 44 | 78 | 11 |
| [png183](https://github.com/png183/gba-tests) | [60 ROMs](compat/png183-roms.json) | 15 | 38 | 7 |

These are ROM-level results with the built-in HLE BIOS, not per-instruction
scores. An unrecognized screen is not a pass. Leave unsafe ROMs in emulation and
follow the upstream hardware warnings.

## Screen-read suites

### Manual PPU checks

Use the hw-test profile with --compare-frames and Pillow installed to keep
RGB555 captures beside the report. The five pinned PNGs are not native
240x160 images. Do not count resized photographs as pixel-exact passes.
The following observations use the c09a640 runner, built-in BIOS, and zero
input at frames 10 and 30. Both captures matched for each ROM.

| Case | Observed discrepancy against the supplied image |
| --- | --- |
| bgpd | The gradient restarts every 32 lines rather than forming two broad ramps and part of a third. |
| bgx | Rows after the first are black instead of a green field with a white vertical line. |
| dispcnt-latch | Forced blank ends and OBJ output resumes earlier than in the reference. |
| greenswap | The whole screen repeats RGB; the reference has a different pattern on the left. |
| sprite-hmosaic | Mosaic spans are cut off at sprite edges, for example near x=24 on row 94. |

The other two cases require input. For status-irq-dma, start each page
separately: 15 idle frames, repeat Down/idle/idle for the zero-based page
index, then A/idle/idle/idle. Wait 2200, 450, 1500 and 450 frames respectively.
Use `--profile hw-test --status-page all` to boot each page independently with
its standard frame budget, keeping the four captures and one combined report.
Run each page separately with `--profile hw-test --status-page PAGE --frames N`
and a fresh output directory. The pages are `dispstat`, `vcount`, `if` and `dma` in
menu order. The runner checks distinct labels and retains the frame. The
four input replays passed 5/5, 1/1, 3/3 and 3/3 respectively. These results
are separate from the no-input suite, which stops at the menu.

For a hardware comparison, add `--ram-reference DIR`. Supply four matching
hardware captures named `mode0-bg0-4bpp.sav`, `mode3.sav`, `mode4.sav` and
`mode5.sav`. Only bytes 0-1230 are compared. Differences use one-based cycle
numbers. Do not use emulator output as a hardware reference.

Run `--profile hw-test --ram-pages` to capture all four SRAM traces in a fresh
output directory. The report includes the stall count and SHA-256 for each
trace. Missing, erased or non-binary samples are not measurements. A complete
trace without a matching hardware reference is still `undetermined`.

For ram-access-timing, use the same navigation with indices 0, 2, 3 and 4.
Confirm three times for Mode 0 (BG0 4bpp, HOFS=0) and once for Modes 3-5.
After 1350 idle frames inspect the first 1231 SRAM bytes, one per measured
cycle. All four samples were zero, followed by erased SRAM. A hardware dump
with identical settings is needed for a verdict.


hw-test and Hades print their results through the libgba console, so the runner
reads the 240x160 frame, locates the glyph table inside the ROM, and decodes the
text; no OCR model or font copy is involved.

```powershell
# The canonical upstream is https://codeberg.org/nba-emu/hw-test (the GitHub
# repository is a mirror); the manifest pins the commit either way.
git clone https://codeberg.org/nba-emu/hw-test.git .zig-cache/hwt
python -B tools/compat/run_screen_suite.py --profile hw-test --suite .zig-cache/hwt --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/hwtest-check --revision $(git rev-parse HEAD)
```

| Profile | ROM manifest | Pass | Guest fail | Undetermined |
| --- | --- | ---: | ---: | ---: |
| [NanoBoyAdvance hw-test](https://codeberg.org/nba-emu/hw-test) | [18 ROMs](compat/screen-suite-roms.json) | 9 | 2 | 7 |
| [Hades-Tests](https://github.com/hades-emu/Hades-Tests) | [10 ROMs](compat/screen-suite-roms.json) | 8 | 2 | 0 |

A decrypted code list shipped beside the suite under `cheat/` is loaded
automatically, and the GS-button ROMs run with SELECT held, which is what Hades
maps the cheat device's button to. Superseded cases live in hw-test's
`archive` directory and are not scored. A
screen with no console text (pixel comparisons) or a menu that waits for input is
undetermined, not a pass. The Hades cheat-device cases need a cheat engine, which
the core does not implement.

## Known differences

- Hades `dma-latch` scores 2/4. The first two cases check a per-channel DMA
  latch and pass; the last two want the open bus as one value that any access
  can drive, ordered against the instruction fetch, which the core does not
  model. See the timing model.
- hw-test `bus/128kb-boundary` and `dma/force-nseq-access` conflict with the
  r94 DMA timing cases: one expects an immediate IWRAM transfer to occupy the
  bus, the other wants two more cycles on the same shape. The suite keeps the
  mGBA model and these stay known differences.
- The timer count-up section still needs whole-machine cycle alignment, which
  the hw-test timer cases do not cover.
- The Alyosha `irq` cluster places NOP sleds at fixed distances from a timer
  overflow, so it needs cycle-accurate cartridge prefetch: eight of the fork's
  cases stay open for that reason, and patching the interrupt semantics alone
  moved none of them.
- The eight `LDM` cases in the gba-tests forks exercise the ARM7TDMI user-bank
  erratum, which the suite's own readme says was verified on a Game Boy Player
  only. Five pass with the bus-conflict model; the nested-load and long-multiply
  cases stay known gaps rather than guessed passes.
- AGBEEG Aging, the AGS Aging Cart, CiroteMark, and GBA RTC Test are not
  integrated: the first needs a devkitARM build, the second and third are
  distributed outside the repository, and the core has no cartridge RTC.
