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
- `--trace-pc`, `--trace-timer`, `--trace-timing <steps>`: print frame PCs,
  timer/IRQ changes, or per-instruction cycle accounting.
- `--trace-sio`: compare serial completion with the boundary that observes it;
  report the ARM Halt return, IRQ vector, and TM0 stop when observed.

## Suite baselines

The ROM is not vendored. Build a pinned revision of the public
[GBA test suite](https://github.com/mgba-emu/suite) with `make` in the
`devkitpro/devkitarm` image. `run_suite.ps1` drives the menu and counts
explicit results in the debug console. It rejects incomplete captures and
leaves video unscored:

```powershell
zig build frame-dump
.\tools\run_suite.ps1 -Suite 4 -Frames 200 -Rom path\to\suite.gba
```

The baseline uses the [official r94 archive](https://s3.amazonaws.com/mgba/tests/suite-v0-r94.zip),
source revision `e6942030d25ffe3ba76c72b73a86da073ec857cc`. The extracted ROM
SHA-256 is `8cf68cd31c5468a70aca8a1c5b63dc372fe755c40b446cf6aa6d0fc6e3a1f035`.
Misc Edge's numeric failure log prints expected before actual; the pass/fail
counts are unaffected.

| Suite | Result |
| --- | --- |
| Timing | 2020/2020 pass |
| Memory | 1552/1552 pass |
| DMA | 1244/1244 pass |
| BIOS math | 615/615 pass |
| Timer IRQ | 90/90 pass |
| I/O read | 130/130 pass |
| Timer count-up | 691/936 pass |
| Shifter / Carry / Multiply long / SIO read | All pass |
| Video | Visual comparison required |
| SIO timing | 4/4 pass |
| Misc edge | 7/12 pass |

Scores are read from the suite's full debug-console matrix, not the truncated
32 KiB SRAM summary. See the [timing model](../docs/timing-model.md) for what
the remaining gaps need.

C sources follow [`.clang-format`](../.clang-format) and [`.clang-tidy`](../.clang-tidy);
PowerShell follows the PSScriptAnalyzer formatter. Exact commands are in
[CONTRIBUTING.md](../CONTRIBUTING.md).
