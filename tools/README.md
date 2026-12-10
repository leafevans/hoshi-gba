# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part of
`zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM runner: frame export, save dumps, test-suite console/numeric logs, and PC/timer/timing traces. Built by `zig build frame-dump`. |
| `compare_frames.ps1` | Windows: replays the same sequence through HoshiGBA and a libretro core, then diffs the frames pixel by pixel. Needs a locally built `mgba_libretro.dll`; the core is not committed. |
| `compat/run_baseline.py` | Verifies and replays the complete r94 regression baseline. |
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

## Suite baseline

Use Python 3.8+ and Zig 0.17.1. Download the official archive below and
extract the ROM locally; the ROM and BIOS are not vendored. From the repository
root on Windows (omit `.exe` on Linux):

```powershell
zig build frame-dump -Doptimize=ReleaseFast
python tools/compat/run_baseline.py --rom path/to/suite.gba --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/r94-check --revision $(git rev-parse HEAD)
```

Use a new output directory for each run. Give dirty builds a distinct revision
label. The report records the build label, core and ROM SHA-256, and built-in HLE
BIOS mode. It lists new passes, regressions, and all remaining failures by case.
Video is reported separately: the runner hides the viewer labels, compares RGB555
pixels, and checks the guest-rendered Expected views against pinned frame hashes.
Exit status: 0 for no new regressions, 1 for a regression, 2 for invalid inputs or
an incomplete run. Existing failures do not fail the baseline gate.

CI runs the bundled Zig and Flutter tests without downloading external ROMs.
Use the baseline command above for the external suite, or
`run_suite.ps1 -Suite 2 -Frames 400 -Rom path/to/suite.gba` for a single section.
Build instructions for the self-authored probes are in the
[fixture guide](../tests/fixtures/README.md).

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
| Timer count-up | 729/936 pass |
| Shifter / Carry / Multiply long / SIO read | All pass |
| Video (separate frame comparison) | 6/7 pixel-exact |
| SIO timing | 4/4 pass |
| Misc edge | 7/12 pass |

Scores are read from the suite's full debug-console matrix, not the truncated
32 KiB SRAM summary. See the [timing model](../docs/timing-model.md) for what
the remaining gaps need.

## Standalone GBA tests

Use the pinned [jsmolka/gba-tests revision](https://github.com/jsmolka/gba-tests/tree/a7113b67e63f83a9b321696ddd7042ccfad6c881).
The ROMs and glyph data stay in the external checkout. From the repository root:

```powershell
git clone https://github.com/jsmolka/gba-tests.git .zig-cache/jsmolka
git -C .zig-cache/jsmolka checkout --detach a7113b67e63f83a9b321696ddd7042ccfad6c881
zig build frame-dump -Doptimize=ReleaseFast
python tools/compat/run_jsmolka.py --suite .zig-cache/jsmolka --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/jsmolka-check --revision $(git rev-parse HEAD)
```

Omit the executable suffix on Linux. The runner verifies all input hashes and
captures one frame after 120 frames with built-in HLE. It recognizes complete
pass and failure messages, and reports unreadable output as undetermined.
Use a new output directory; it keeps the RGB555 captures and JSON report.
Exit status 1 means at least one ROM did not pass; 2 means the run could not
produce a complete report. These results are separate from the r94 score.

For the full [Alyosha fork](https://github.com/alyosha-tas/gba-tests/tree/66f5f1d60cd7030b600606886c76f5c821ecaf9d), use the same build:

```powershell
git clone https://github.com/alyosha-tas/gba-tests.git .zig-cache/alyosha
git -C .zig-cache/alyosha checkout --detach 66f5f1d60cd7030b600606886c76f5c821ecaf9d
python tools/compat/run_jsmolka.py --profile alyosha --suite .zig-cache/alyosha --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/alyosha-check --revision $(git rev-parse HEAD)
```

Each profile runs every tracked ROM in its pinned checkout. Initial full HLE results:

| Profile | ROMs | Pass | Guest-reported fail | Undetermined | Runner error |
| --- | ---: | ---: | ---: | ---: | ---: |
| jsmolka | 13 | 8 | 2 | 3 | 0 |
| Alyosha | 133 | 27 | 93 | 11 | 2 |

The original eight-ROM subset still passes. Visual ROMs without recognizable
result text are undetermined, not automatically scored. Guest-reported failures
include the displayed value; its meaning depends on the individual ROM. ROMs
under `unsafe/` are run in emulation only; see upstream's hardware warning.

See [Contributing](../CONTRIBUTING.md#tools) for tool formatting and lint checks.
