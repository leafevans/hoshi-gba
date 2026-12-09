# Timing model

How the core accounts for guest cycles, what the mGBA Test Suite's timing
section measures, and where the model still falls short.

## What the timing section measures

The suite's `src/tests/*.s` files build every timing routine from
`TEST_ALL`/`TEST_ARM`/`TEST_THUMB` in `include/macros.s`. Each test has
20 slots: ARM or Thumb code placed in ROM `.text`, IWRAM, or EWRAM, and ROM
slots run under WAITCNT `0x0000`, `0x4000` (prefetch on), `0x0004`,
`0x4004`, `0x0010`, `0x4010`, `0x0014`, `0x4014` (WS0/WS0-seq and
WS1/WS1-seq combinations).

Every routine is the same shape:

```asm
START          ; write 0x00800000 to TM0CNT: count = 0, enable, 1 cycle/tick
<code under test>
END            ; read TM0CNT_L, stop the timer, return the low half
```

`runTimingSuite` measures a fresh `calibrate` routine before every test and
reports `value - calibration`, so only the incremental cost of the code under
test matters, not the wrapper's absolute time.

## Current model

- The interpreter returns one cycle count per instruction; the frame loop then
  advances timers, video, sound, SIO, and DMA after the instruction retires.
- Instruction fetch cost is base cycles plus `Prefetcher.fetchCost`; data
  accesses add `waitstates.data()`, branches add `waitstates.branch()`.
- The wait-state tables match mGBA's `GBA_BASE_WAITSTATES_*` and
  `GBA_ROM_WAITSTATES*` tables, including the 16/32-bit derivations
  (`nonseq32 = nonseq16 + 1 + seq16`, `seq32 = 2 * seq16 + 1`).

## Known gaps

1. **Phase granularity.** A timer read inside an instruction only sees the
   cycles retired before that instruction started. The calibration routine
   (empty body) therefore reads 0 where hardware reads 7 for ARM/ROM, so the
   whole calibration row fails, and any test whose instruction mix differs from
   the calibration inherits the phase error.
2. **Prefetch.** The window model makes a fetch free as soon as the address
   falls inside the buffered range. Hardware still pays the first load after a
   branch and only hides the sequential cost once the cartridge has caught up,
   so prefetch-on slots come out too cheap (a nop measures 1 where hardware
   measures 6).
3. **Pipeline decomposition.** mGBA charges instruction fetches through its
   two-stage pipeline (`ARM_PREFETCH_CYCLES = 1 + activeSeqCycles32`) and
   applies `GBAMemoryStall` to data accesses; our interpreter has no pipeline
   stages, so the same wall-clock cost is attributed differently.

## Status

Fetch-phase accounting is in place: the fetch wait of each instruction is
charged to the timers before the instruction executes, and the frame loop only
charges the remainder afterwards. The calibration row improved from 0 to 5 for
the ARM/ROM slot (hardware: 7), and the timing section moved from 779 to 777
failures without moving the timer sections (534/936 and 84/90) or any other
section.

A first attempt at a refill rule (charge the non-sequential wait on the fetch
following any data access) was rejected by the mGBA-calibrated fixtures: the
`timing_probe.gba` fixture expects 469 cycles and the rule produced 473, and
the Mode 3 fixture lost its expected pixels. The pipeline has to be modelled
the way mGBA does it - prefetch array plus the `GBAMemoryStall` function -
instead of a one-bit refill flag.

## Plan

1. Port `GBAMemoryStall` (mGBA `src/gba/memory.c`, "Memory stall" section)
   into `Prefetcher.stall`, replacing the window model. It tracks
   `lastPrefetchedPc`, turns the access's non-sequential wait into a
   sequential one, and hides only the stalls the cartridge can cover.
2. Charge cycles at access time instead of instruction end: split each
   instruction's cost into fetch and data phases and advance the timers between
   them so a mid-instruction timer read sees the right count. The timer
   sections are the guard for this change.
3. Re-measure the 20 timing slots per test after each step; the section score
   should move monotonically up from the current 779 failures.
