# Timing model

How guest cycles are counted and where the model still misses.

## How the timing section measures

- Each test covers 20 slots: ARM or Thumb code in ROM, IWRAM, or EWRAM, with the
  ROM slots repeated under eight WAITCNT settings (prefetch off/on, WS0 and
  WS0-seq combinations).
- Every routine is the same: `START` writes TM0CNT to clear and enable the
  timer at one cycle per tick, the code under test runs, `END` reads TM0CNT_L,
  stops the timer, and returns the low half.
- A calibration routine is measured before every test and subtracted, so only
  the incremental cost of the code under test matters.
- Current score: 1579 of 2020 slots pass. The headless tool reads every result
  from the suite's debug console, so the score is the full matrix, not the
  truncated 32 KiB SRAM summary.

## Current model

- One cycle count per instruction, charged when it retires. The fetch phase is
  virtual: a timer read inside the instruction sees it, and the channels advance
  once by the instruction's real total, so credits cannot leave the timer ahead.
- A fetch pays the code region's sequential wait. A load or store pays the
  target region's non-sequential wait plus the code region's N/S difference; a
  burst pays one non-sequential plus one sequential per unit; a branch pays the
  refill.
- WAITCNT follows the hardware derivations
  (`nonseq32 = nonseq16 + 1 + seq16`, `seq32 = 2 * seq16 + 1`).
- Instruction fetches always pay the code region's wait. While the CPU is busy
  the cartridge prefetches ahead: the covered sequential loads shorten the
  access, and the saving is credited against the instruction's total.
- A multi-cycle instruction (multiply, block transfer) leaves the next fetch
  non-sequential, and its own internal cycles are subject to the same prefetch
  credit.
- A timed DMA charges two internal cycles per unit plus the source and
  destination region timing; CpuSet/CpuFastSet charge their block transfers, and
  BIOS math services pay a fixed entry/exit cost on top of the modelled body.

## Gaps

1. The calibration routine reads a few cycles short in every slot. Its expected
   values are exactly the code region's non-sequential fetch (or one cycle under
   the sequential fetch with prefetch), which means the fetch after the enabling
   store refills the pipeline. Charging that refill globally regresses the suite
   (866 failures instead of 441) because the instruction body costs are fitted to
   sequential-fetch accounting; the fix rides with the phase split below.
2. DMA transfers that touch ROM still miss their per-unit timing, and bursts
   that cross a memory region need their own accounting.
3. Interrupts land on instruction boundaries rather than cycle by cycle, which
   also shows in the timer sections.

## Plan

1. Split each instruction's cost into fetch and data phases, charge the refill
   fetch after a data access, and re-fit the body costs on top of that.
2. Re-fit the BIOS service costs per slot once the phase split lands, then give
   region-crossing bursts their own wait computation.
3. Gate every step on the calibrated fixtures (for example the 469-cycle DMA
   probe) and the timer sections, and keep the full-matrix score trending up.
