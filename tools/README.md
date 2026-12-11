# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part of
`zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM runner: frame export, save dumps, test-suite console/numeric logs, and PC/timer/timing traces. Built by `zig build frame-dump`. |
| `compat/run_baseline.py` | Verifies and replays the complete r94 regression baseline. |
| `compat/timing-deltas.py` | Prints the measured-versus-expected timing differences from an r94 run's SRAM log (`--score`, `--group`). |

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


## Cycle-core branch (cycle-accurate timing work in progress)

The `cycle-core` branch carries the attempt to make instruction timing
cycle-accurate, which the prefetcher (alyosha) and DMA/IRQ interaction clusters
need. It is behind `Bus.use_fetch_unit` and off by default; with the switch off
the branch matches the main branch timings exactly (r94 Timing 2020/2020).

What exists on the branch:

- `src/core/fetch.zig`: a port of ares' `cpu/prefetch.cpp` prefetch state
  machine (`stopped`, `ahead`, `load`, `addr`, `wait`, eight halfword slots)
  with the sequential refill, full/boundary pause and blocking reads.
- Cartridge burst modelling: only the first access after another bus access or
  a branch pays non-sequential timing; a stream continues sequentially.
- `tests/fixtures/probes/fetch_probe.s`: a probe that measures the mGBA harness
  START/END window with the prefetcher off and on and publishes both readings as
  Mode 3 pixels.
- `tools/compat/timing-deltas.py`: prints the measured-versus-expected timing
  differences from an r94 run's SRAM log, so the model can be calibrated entry
  by entry.

Current measurements with the switch on: r94 Timing 1371/2020 with 649 failing
entries (absolute delta total 1958) and the SIO timing section stays at 4/4. The
cycle clock ticks reads before the access (RAM and I/O) and writes after it, RAM
only: a store must take effect before its own cycle is counted, and ticking I/O
writes shifts the serial timing by a cycle. the alyosha prefetcher
cluster is still 18 failing / 1 passing, and the probe reads 7 cycles with the
prefetcher off and 0 with it on (hardware's equivalent window is roughly 7 and
4). The remaining gap is the cost of a prefetch hit when the buffer is empty:
ares pays one prefetch step plus a blocking wait, and the emulator still returns
too few cycles there. Calibration proceeds against the expected tables in the
mGBA suite sources (`src/timing.c`, `src/dma.c`, `src/misc-edge.c`).

NanoBoyAdvance's prefetch model was also ported and measured, since its author
wrote the alyosha tests: eight halfword slots in Thumb, four word slots in ARM, a
one-cycle buffered fetch, a countdown wait for the opcode being prefetched, and
the one-cycle stop penalty for data accesses. On its own the port scored worse
(absolute delta total about 2865 against 2066 for the ares model) because NBA
drives every cycle through its scheduler; reproducing it needs the per-cycle CPU
pipeline, not a drop-in unit. The ares-based unit is therefore the branch's
baseline, and the next step is to run the instruction bodies themselves through
the burst (internal cycles, LDM/STM sequences) instead of charging them in bulk. DMA and interrupt
interaction timing follows with the same workflow.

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
Use the baseline command above for the external suite.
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

## Standalone suites

The same runner supports three pinned gba-tests profiles. Fetch the external
checkout and check out the revision in the corresponding ROM manifest. The
runner checks all ROM and font hashes before starting. For example:

```powershell
git clone https://github.com/png183/gba-tests.git .zig-cache/png183
git -C .zig-cache/png183 checkout --detach 87937453b780e7fafc64eef80b89293ead9c636c
python -B tools/compat/run_jsmolka.py --profile png183 --suite .zig-cache/png183 --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/png183-check --revision $(git rev-parse HEAD)
```

| Profile | ROM manifest | Pass | Guest fail | Undetermined | Runner error |
| --- | --- | ---: | ---: | ---: | ---: |
| [jsmolka](https://github.com/jsmolka/gba-tests) | [13 ROMs](compat/jsmolka-roms.json) | 8 | 2 | 3 | 0 |
| [Alyosha](https://github.com/alyosha-tas/gba-tests) | [133 ROMs](compat/alyosha-roms.json) | 29 | 91 | 13 | 0 |
| [png183](https://github.com/png183/gba-tests) | [60 ROMs](compat/png183-roms.json) | 8 | 42 | 10 | 0 |

These are ROM-level results using built-in HLE, not per-instruction scores.
An unrecognized screen is not a pass. Keep unsafe ROMs in emulation and
follow the upstream hardware warnings.

## Screen-read suites

hw-test and Hades print their results through the libgba console, so the runner
reads the 240x160 frame, locates the glyph table inside the ROM, and decodes the
text; no OCR model or font copy is involved. Fetch a checkout, check out the
pinned commit from the manifest, and run:

```powershell
# The canonical upstream is https://codeberg.org/nba-emu/hw-test (the GitHub
# repository is a mirror); the manifest pins the commit either way.
git clone https://codeberg.org/nba-emu/hw-test.git .zig-cache/hwt
python -B tools/compat/run_screen_suite.py --profile hw-test --suite .zig-cache/hwt --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/hwtest-check --revision $(git rev-parse HEAD)
```

| Profile | ROM manifest | Pass | Guest fail | Undetermined | Runner error |
| --- | --- | ---: | ---: | ---: | ---: |
| [NanoBoyAdvance hw-test](https://codeberg.org/nba-emu/hw-test) | [18 ROMs](compat/screen-suite-roms.json) | 7 | 4 | 7 | 0 |
| [Hades-Tests](https://github.com/hades-emu/Hades-Tests) | [10 ROMs](compat/screen-suite-roms.json) | 1 | 9 | 0 | 0 |

Superseded cases live in hw-test's `archive` directory and are not scored. A
screen with no console text (pixel comparisons) or a menu that waits for input is
undetermined, not a pass. The Hades cheat-device cases need a cheat engine, which
the core does not implement.

The hw-test `irq-delay` case measures how long the CPU takes to serve an IRQ
from IWRAM, EWRAM, and the cartridge. A request unmasked by an `IME` write is
sampled at instruction boundaries, which reproduces 92/112/120 cycles exactly,
while interrupts that carry a timer or serial timestamp keep their cycle-exact
entries so the mGBA suite stays green.

The alyosha `irq` cluster needs cycle-accurate cartridge prefetch: its
`halt_pc`, `IE`, and `IF` cases place `mov r0,r0` sleds at fixed distances
from a timer overflow and compare the observed counter or flag. The current
model passes 34 of the fork's cases; those eight remain open until the fetch
timing matches, because patching the interrupt semantics alone moved none of
them.

The eight `LDM` cases in the gba-tests forks exercise the ARM7TDMI user-bank
erratum, whose timing depends on the console: the suite's own readme says the
author verified them on a Game Boy Player only. Five pass with the emulator's
bus-conflict model; the nested-load and long-multiply cases would need a
console-specific model, so they stay as known gaps rather than guessed passes.

## Additional coverage

The count-up loop sums were measured with `--trace-store-r0` at the two suite
instructions that store them (0x03000730 and 0x030007BC) and compared against the
suite's own table: the model runs 1-16 loop turns long on the prescaler 64/256/1024
configurations. Two phase hypotheses were measured and both regressed the
section: a free-running prescaler left over from the previous test gives 484/936,
and seeding the phase from the absolute cycle gives 434/936. Clearing the phase
on enable (729/936) stays the best model, so the remaining gap is elsewhere:
the error is concentrated near the first overflow after enable and shrinks to
one turn on the longest runs.

A direct timeline (enable edge to first IRQ) shows the timer itself is exact:
the delay is `prescaler x period` plus the same two-cycle interrupt delivery at
every prescaler, and a unit test pins the first tick at `prescaler` cycles and
the overflow at `prescaler x period`. Comparing the suite's stored loop sums
against its expected table gives the loop cost instead: the model runs the
measured body about 0.1-0.4 cycles per turn faster than the hardware table
(7.9-8.0 vs 8.1-8.4 cycles per turn).

Standing the loop body up on its own in IWRAM gives exactly the documented
one/three/one/three cycle sequence, eight cycles per turn, so the instructions
themselves are not short.

The count-up differences resolve cleanly into a prescaler phase: against the
suite table the first interrupt comes 56, 184 and 184 cycles early at prescaler
64, 256 and 1024, and those map onto one absolute phase (184 mod 1024). The
hardware prescaler therefore free-runs on the system clock, while the emulator
clears the phase on enable. Seeding the phase from the emulator's own cycle does
not work because the emulator's absolute cycle has drifted tens of cycles from
the hardware run the table was recorded on (the two calibration points disagree
by 18 cycles), so matching this section needs whole-machine cycle exactness
rather than a local model.

The obvious missing ARM7TDMI feature is the load-use interlock, since the loop
loads a register and tests it immediately. Implementing it (one internal cycle
when the next instruction reads the loaded register) costs the suite far more
than it explains: Timing drops to 2000/2020, Timer IRQ to 69/90, SIO timing to
0/4 and count-up to 400/936, so it was reverted. The remaining count-up gap stays
open with the loop body and the timer both pinned by tests.

The r94 Timer count-up section reads its expected values from the mGBA suite
source ([src/timers.c](https://github.com/mgba-emu/suite/blob/master/src/timers.c)).
Its remaining failures are all `1xs`/`16xs` loop iteration counts on the
prescaler 64/256/1024 configurations, while the matching `1xv`/`16xv` timer
readings pass; that points at instruction fetch cost inside the measured loop
rather than at preset-cascade semantics.

The alyosha prefetcher cluster was measured the same way: the emulator's first
timer read against the suite's expected value gives deltas of -9, 0, +2, +3, +5,
-1, -6 and -9 cycles across the ROMs. The signs disagree, so no single fetch or
buffer rule explains them; matching the cluster needs the cartridge prefetcher
modelled per cycle together with the instruction pipeline, which is the same
whole-machine exactness the timer count-up section needs.

Two hw-test cases conflict with the mGBA timing section and stay open for that
reason. `bus/128kb-boundary` expects an immediate transfer from IWRAM code to
occupy the bus, while the mGBA suite's `Trivial DMA`/`Short DMA` cases in the
same code region expect it hidden behind the prefetched slot; `force-nseq-access`
wants two more cycles on the same shape of transfer. The suite keeps the mGBA
model and leaves those hw-test cases as known differences.

The remaining suites are tracked separately, without assigning unmeasured
results or requiring external ROMs in CI.

| Test | Integration status |
| --- | --- |
| AGBEEG Aging | Not integrated; the repository has no prebuilt ROM, so it needs a devkitARM build first. |
| AGS Aging Cart decompilation | Test-logic reference ([ags_aging](https://github.com/Normmatt/ags_aging)); run a locally built ROM separately. |
| CiroteMark | Distributed through itch.io rather than a source repository; it benchmarks speed, so record it separately from accuracy. |
| GBA RTC Test | Not integrated: the core has no cartridge RTC yet, so the test would have nothing to measure. |

See [Contributing](../CONTRIBUTING.md#tools) for tool formatting and lint checks.
