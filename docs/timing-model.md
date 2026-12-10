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
- Current score: 1123 of 2020 slots pass. The headless tool reads every result
  from the suite's debug console, so the score is the full matrix, not the
  truncated 32 KiB SRAM summary.

## Current model

- One cycle count per instruction, charged when it retires. The fetch phase is
  charged before execution, so an intra-instruction timer read sees it.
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

## Gaps

1. Phase: the calibration routine's timer read sees the fetch phase but not the
   instruction's data cycles.
2. DMA timing tests: a timed transfer is still charged atomically instead of
   beat by beat, so the whole DMA block fails.
3. BIOS service costs are close but per-slot calibration still misses a few
   cycles, and bursts that cross a memory region need their own accounting.
4. Interrupts land on instruction boundaries rather than cycle by cycle, which
   also shows in the timer sections.

## Plan

1. Split each instruction's cost into fetch and data phases and charge the data
   phase at the access.
2. Replace the window with refill/stall accounting that only hides what the
   cartridge could have loaded.
3. Gate every step on the calibrated fixtures (for example the 469-cycle DMA
   probe) and the timer sections, and keep the full-matrix score trending up.
4. Model a timed DMA beat by beat so the DMA block can start matching.
