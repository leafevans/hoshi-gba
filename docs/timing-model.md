# Timing model

How guest cycles are counted, what the suite measures, and where the model still
misses.

## How the suite measures

- Each test covers 20 slots: ARM or Thumb code in ROM, IWRAM, or EWRAM, with the
  ROM slots repeated under eight WAITCNT settings (prefetch off/on, WS0 and
  WS0-seq combinations).
- Every routine is the same: `START` clears and enables TM0CNT at one cycle per
  tick, the code under test runs, `END` reads TM0CNT_L, stops the timer, and
  returns the low half.
- A calibration routine runs before every test and is subtracted, so only the
  incremental cost of the code under test matters.
- **Current score: 2020/2020 slots.** The harness reads every result from the
  suite's debug console, so the score is the full matrix rather than the
  truncated 32 KiB SRAM summary.

## Model

- One cycle count per instruction, charged when it retires. The fetch phase is
  virtual: a timer read inside the instruction sees it, and the channels advance
  once by the instruction's real total, so credits cannot leave the timer ahead.
- A fetch pays the code region's sequential wait. A load or store pays the
  target region's non-sequential wait plus the code region's N/S difference; a
  burst pays one non-sequential plus one sequential per unit; a branch pays the
  refill.
- WAITCNT follows the hardware derivations
  (`nonseq32 = nonseq16 + 1 + seq16`, `seq32 = 2 * seq16 + 1`).
- While the CPU is busy the cartridge prefetches ahead: covered sequential loads
  shorten the access and the saving is credited against the instruction. A
  multi-cycle instruction leaves the next fetch non-sequential.
- A timed DMA charges two internal cycles per unit plus source and destination
  timing; CpuSet/CpuFastSet charge their block transfers; BIOS math services pay
  an entry/exit cost on top of the modelled body.
- Open bus follows the pipeline: unmapped reads repeat the second prefetched
  word, the BIOS window without an image repeats the service word, and the
  cartridge past the chip returns the Game Pak address pattern.

## Gaps

1. **Timer and IRQ timing is approximate.** The suite expects cycle-exact
   deferred register writes, a three-stage IRQ commit (IF, IE&IF, IRQ line), and
   the real BIOS stub cost; the current per-instruction model and fitted
   constants reproduce the timing section but leave timer count-up (415 failing
   results), timer IRQ (6), SIO timing (4), and misc edge (7).
2. The next step is a coordinated rewrite of the timer channels, the IRQ
   controller, the CPU exception entry, and the HLE stub cycle costs, validated
   against the full matrix after each stage.
