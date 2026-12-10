# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part of
`zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM runner: frame export, save dumps, test-suite console/numeric logs, and PC/timer/timing traces. Built by `zig build frame-dump`. |
| `compare_frames.ps1` | Windows: replays the same sequence through HoshiGBA and a libretro core, then diffs the frames pixel by pixel. Needs a locally built `mgba_libretro.dll`; the core is not committed. |
| `run_suite.ps1` | Boots one test-suite section and prints its pass/total score. |
| `mgba_frame.c` | The libretro frontend that `compare_frames.ps1` builds. Loads a core, feeds key masks, writes one RGB555 frame. |

## Compatibility probe

```powershell
zig build frame-dump
.\zig-out\bin\hoshi_dump_frame.exe --probe path\to\suite.gba 120
```

The probe sends no input and stops at the requested VBlank sample or at the first
guest fault, which reports the frame, guest PC, instruction, and address. Reaching
the frame limit only proves no fault was reported; it does not prove the ROM
reached its menu or passed a case.

Modes, in the order the tool dispatches them:

- `--bios <bios.bin> <rom> <out> <keys...>`: loads a local BIOS image (never committed).
- `--probe <rom> <frames>`: boot without input and report the final PC.
- `--sram <rom> <out.sav> <keys...>`: dumps the save region.
- `--sram-debug <rom> <out.sav> <log> <keys...>`: also captures the debug console
  to `<log>` and the guest's numeric log to `<log>.log`. The numeric sidecar is
  the complete, untruncated result list, so it is what the timing harness reads.
- `--trace-pc`, `--trace-timer`, `--trace-timing <steps>`: print the guest PC per
  frame, timer/IRQ changes, or per-instruction fetch/body/credit accounting. The
  last two are the quickest way to localise a hang or a timing mismatch.

## Suite baselines

The test ROM is rebuilt outside the repository and is not committed: clone the
public [GBA test suite](https://github.com/mgba-emu/suite) and run `make` in
the `devkitpro/devkitarm` image. `run_suite.ps1` drives the menu (20 idle frames, one
Down press per suite, A to start, then idle frames) and reads the section's
result log:

```powershell
zig build frame-dump
.\tools\run_suite.ps1 -Suite 4 -Frames 200 -Rom path\to\suite.gba
```

The baseline table below was measured with the same navigation:

| Suite | Result |
| --- | --- |
| BIOS math | 615/615 pass |
| Memory | 1484/1552 pass |
| DMA | 1244/1244 pass |
| Timer count-up | 534/936 pass |
| Timer IRQ | 84/90 pass |
| I/O read | 130/130 pass |
| Video | 0 failures |
| Shifter | 0 failures |
| Carry | 0 failures |
| Multiply long | 0 failures |
| Misc edge | 6 failures |
| SIO read | 0 failures |
| SIO timing | 2 failures |
| Timing | 777 failures |

The sections without a fixed score keep running until their counters settle, so
they are reported as failure counts.

Cartridge and save-bus wait states are modeled from WAITCNT, so ROM code now runs
at hardware speed; the remaining timer failures are interrupt scheduling at
instruction boundaries rather than cycle by cycle, plus unimplemented I/O.
The memory score has an environmental ceiling: 102 results read BIOS contents,
so they only pass when a real BIOS image is supplied (for example with
`--bios <gba_bios.bin>`), and 44 more bake in the data layout of the ROM the
suite was built with. Everything else in that suite passes.
The one memory case still failing, ROM out-of-bounds load, bakes the data layout
of the ROM it was built with into its expected values; rebuilding the suite with
a different toolchain moves that data and makes the case fail even when the
mirroring is correct.
See the [timing model](../docs/timing-model.md) for the current numbers.

C sources follow [`.clang-format`](../.clang-format) and [`.clang-tidy`](../.clang-tidy);
PowerShell follows the PSScriptAnalyzer formatter. Exact commands are in
[CONTRIBUTING.md](../CONTRIBUTING.md).
