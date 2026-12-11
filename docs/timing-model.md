# Timing model

How guest cycles are counted, what the suite measures, and where the model still
misses.

## How the suite measures

- Each mGBA timing test covers 20 slots: ARM or Thumb code in ROM, IWRAM, or
  EWRAM, with the ROM slots repeated under eight WAITCNT settings (prefetch
  off/on, WS0 and WS0-seq combinations).
- Every routine is the same: `START` clears and enables TM0CNT at one cycle per
  tick, the code under test runs, `END` reads TM0CNT_L, stops the timer, and
  returns the low half.
- A calibration routine runs before every test and is subtracted, so only the
  incremental cost of the code under test matters.
- **Score: 2020/2020 slots.** The harness reads every result from the suite's
  debug console, so the score is the full matrix rather than the truncated 32 KiB
  SRAM summary.

## Model

- One cycle count per instruction, charged when it retires. The fetch phase is
  virtual: a timer read inside the instruction sees it, and the channels advance
  once by the instruction's real total, so credits cannot leave the timer ahead.
- A fetch pays the code region's sequential wait. A load or store pays the target
  region's non-sequential wait plus the code region's N/S difference; a burst
  pays one non-sequential plus one sequential per unit; a branch pays the refill.
- WAITCNT follows the hardware derivations
  (`nonseq32 = nonseq16 + 1 + seq16`, `seq32 = 2 * seq16 + 1`).
- While the CPU is busy the cartridge prefetches ahead: covered sequential loads
  shorten the access and the saving is credited against the instruction. A
  multi-cycle instruction leaves the next fetch non-sequential.
- Directly clocked timer IRQs have per-channel deadlines. Timer advancement
  records the first wrap in a batch and the CPU checks pending deadlines at
  instruction boundaries, using a 7-cycle startup delay and a 5-cycle delay for
  later overflows. These are suite-tested approximations; cascade IRQs still use
  the fallback entry delay. An IRQ return preserves a request raised after the
  guest clears the old `IF` bit.
- The HLE IRQ epilogue charges 11 cycles for internal memory: eight to restore
  six registers and three for the exception return. The serial `Halt` path ends
  its poll at transfer completion; normal-mode SIO timing passes 4/4.
- A timed DMA charges two internal cycles per unit plus source and destination
  timing; `CpuSet`/`CpuFastSet` charge their block transfers; BIOS math
  services pay an entry/exit cost on top of the modelled body. When several
  HBlank channels are pending, a timed grant advances peripherals before the next
  source read, and consecutive HBlank grants share the terminal overhead.
- Open bus follows the pipeline: unmapped reads repeat the second prefetched
  word, the BIOS window without an image repeats the service word, and the
  cartridge past the chip returns the Game Pak address pattern.
- The display latches per scanline: vertical window comparators change state only
  when `VCOUNT` matches, sprites use the attributes sampled at the previous
  HBlank, and background enables are sampled at cycle 40. HBlank status and its
  enabled IRQ are raised at cycle 1008, and HBlank DMA is requested at cycle 1010
  on visible lines; the emulator services the request at an instruction boundary.
- In text modes the drawing clock advances background samples, palette reads, and
  priority selection before HBlank. The next map entry is read before its tile
  data. Windows, sprites, and final layer composition still run at HBlank. A late
  enable still uses an approximate tile restart and can reuse retained samples at
  the left edge.

## Gaps

- **Timer count-up:** 207 of 936 results differ. The shorter repeat IRQ delay
  fixes 38 results; the remaining failures are loop sums, not stop counts. The
  error resolves into a free-running prescaler phase on the hardware that the
  emulator clears on enable, which needs whole-machine cycle exactness rather
  than a local rule. A load-use interlock was implemented and reverted: it cost
  Timing (2000/2020), Timer IRQ (69/90), SIO timing (0/4), and count-up
  (400/936).
- **Misc edge:** five results differ on the official r94 ROM: the DMA prefetch
  break position and four HBlank measurements. The r94 SRAM log prints the
  expected value before the observed one despite its `Got` label.
- **Open bus:** a DMA word transfer from the BIOS window repeats that channel's
  own latch, which Hades `dma-latch` 1 and 2 check. Hardware also keeps one bus
  value that any access can drive, so a DMA read from the unmapped I/O hole
  returns whatever the last access carried; the model instead keeps the CPU's
  prefetched word, a DMA latch and a one-instruction flag apart. Serving
  `dma-latch` 3 and 4 needs that single value, and also needs the DMA to start
  after the next instruction fetch rather than before it, which the aggregate
  step cannot express.
- **Video:** six of seven cases are pixel-exact. `Layer toggle 2` differs by two
  pixels at the start of row 65 across seven consecutive captures. The fixture
  expects the backdrop there but retained samples appear at the start of row 146.
  Suppressing the retained prefix on both rows moves the mismatch rather than
  resolving it.

This describes the default, instruction-aggregate model. The per-cycle
replacement and its progress are in [cycle-core.md](cycle-core.md).
