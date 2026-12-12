# Cycle-accurate core

The default timing model charges each instruction one aggregate cost. That is
enough for the published suite scores but not for the clusters that depend on
per-cycle ordering. This note records the target design, what is already in
place, and the measurements that drive the conversion.

## Status

| model | r94 Timing | SIO timing | delta total |
| --- | --- | --- | --- |
| default (`Bus.use_fetch_unit = false`) | 2020/2020 | 4/4 | - |
| cycle model (`Bus.use_fetch_unit = true`) | 1373/2020 | 4/4 | 1841 |

With the switch off the core reproduces the main line exactly (r94, jsmolka,
Alyosha, png183, hw-test), so the experimental path is carried behind the switch
and never changes default behaviour.

## Reproducing

The switch is off by default, and the frame dumper can turn it on for one run:

```sh
zig build frame-dump -Doptimize=ReleaseFast
./zig-out/bin/hoshi_dump_frame.exe --cycle-model --probe path/to/rom.gba 120
```

`--cycle-model` prefixes any dumper mode, so the same probe or suite command
can be run under either model. The Python runners only take a core path, so
`HOSHI_CYCLE_MODEL=1` in the environment turns the switch on for them:

```powershell
$env:HOSHI_CYCLE_MODEL = "1"
python -B tools/compat/run_baseline.py --rom path/to/suite.gba --core zig-out/bin/hoshi_dump_frame.exe --out .zig-cache/runs/cycle --revision cycle
python -B tools/compat/timing-deltas.py .zig-cache/runs/cycle/02.sav --score
```

That command pair reproduces the status table above: 1373/2020 with 647 failing
slots and an absolute delta total of 1841. The readings below were taken the
same way; `c_loop_probe` stores its TM0 count at the start of VRAM, so the
first four bytes of a `.rgb555` dump are that little-endian word.

## Why the aggregate model cannot be patched

mGBA, ares, NanoBoyAdvance, MesenCE, and GBAHawk pass these timing tests because
their CPU cores decompose an instruction into N/S/I bus cycles, every access
calls the bus one cycle at a time, and one scheduler advances timers, DMA, the
prefetch unit, and the PPU on the same clock. The tests were partly written
against those implementations, so they encode that exact ordering. Porting a
component model into an instruction-aggregate skeleton loses that ordering:
a full NanoBoyAdvance prefetch port scored 2865 delta against 2066 for the ares
unit, and ticking waits from inside `Bus.read`/`Bus.write` while the handler
still returned them counted cycles twice (7946).

## Target design

One absolute clock, no component keeping its own "now", and every observation
(timer read, IRQ sample) made at the cycle it is requested.

```
Scheduler (u64 clock, ordered events)
  ├── Cpu      (cycle-driven ARM7TDMI/Thumb pipeline)
  ├── Bus      (wait states, prefetch, open bus, DMA arbitration)
  ├── Timer    (absolute prescaler phase, cascade)
  ├── Dma      (start delay, latch, bus stealing)
  ├── Ppu      (line based, already close)
  └── Apu/Sio  (timer-driven, consume scheduler cycles)
```

Per-handler cycle counts are the ARM7TDMI sequences: ARM ALU `1S + 1I`, Thumb
ALU `1S + 1I`, LDR/STR `1S + 1N + 1I`, LDM/STM `1S + N + (count-1)S + 1I`,
MUL `1S + mI`, long multiply `1S + mI + 1I`, and B/BL `1S + 1N + 2S` refill.
Bus responsibilities are per-region wait tables, a prefetch buffer drained during
internal cycles, open bus, and DMA stealing accesses.

## In place

- `src/core/scheduler.zig`: an absolute cycle clock with deadline helpers. The
  emulator stamps `bus.now` and `bus.scheduler.now` from `total_cycles` each
  step.
- `src/core/fetch.zig`: a port of ares' prefetch state machine (`stopped`,
  `ahead`, `load`, `addr`, `wait`, eight halfword slots) with sequential
  refill, boundary pause, and blocking reads.
- Cartridge burst modelling: only the first access after another bus access or a
  branch pays non-sequential timing; a stream continues sequentially.
- Timers read `Bus.clock()` instead of `bus.now`, so a per-cycle conversion can
  move them without touching the handlers.
- Long-multiply slot extras and the prefetch credit ledger are retired under the
  cycle model (delta total 1958 -> 1841).

## Migration order

1. **Fetch.** `fetchWait` returns the not-yet-ticked cycles and ticks its first
   access itself, so the prefetch countdown advances between the two halfword
   fetches. Callers tick the remainder.
2. **Data access.** LDR/STR then LDM/STM emit N/S/I cycles; the `ldr` and
   `ldmia` clusters go to zero.
3. **Multiply, BIOS, SWI.** Internal cycles per handler, then HLE BIOS cycles
   emitted as bus and internal cycles rather than a constant offset.
4. **Timer phase and DMA arbitration.** Absolute prescaler phase and DMA start
   delay as scheduler events.
5. **Switch the default**, delete the aggregate model, re-run every suite, and
   merge.

Each step is gated on `zig build test`, the default suite comparison, the probe
readings below, and a falling `timing-deltas.py --score`.

## Probe readings

The probes in `tests/fixtures/probes/` time fixed instruction sequences with
TM0; [the fixture guide](../tests/fixtures/README.md) has the build commands.

| probe | default | cycle model | note |
| --- | ---: | ---: | --- |
| `fetch_probe` (off/on) | 7 / 2 | 7 / 2 | hardware's equivalent window is about 7 / 4 |
| `c_loop_probe` | 263 | 291 | compiler-generated C loop; the next gate |
| `loop_probe` | 476 | 470 | plain 5-instruction loop |
| `loop_mem_probe` | 604 | 613 | one IWRAM load and store added |
| `loop_lit_probe` | 892 | 919 | two ROM constants per iteration |
| `loop_dense_probe` | 796 | 785 | ten instructions, no data access |
| `loop_long_probe` | 1756 | 1730 | 24-instruction body |

## Open clusters (cycle model, r94)

| cluster | delta total | note |
| --- | ---: | --- |
| C loop | 410 | ROM only; worst in the slow slot |
| BIOS | 212 | all prefetch-on; deficit scales with the SWI body |
| ldmia | 182 | ROM only; the sign splits on burst crossing |
| ldr | 134 | - |
| nop / Trivial / mul | ~300 | residual phase errors |

All remaining failures are ROM-region configurations with prefetch on; the IWRAM
and EWRAM variants of the same tests pass.

## Prefetch model: measured variants

The fetch cost is where the two models separate. Three variants, the same probes,
and the cycle model's r94 Timing score:

| variant | `fetch_probe` (hardware 4) | `c_loop_probe` (target 263) | cycle-model Timing |
| --- | ---: | ---: | ---: |
| ares data buffer (current) | 2 | 291 | 1373/2020 |
| NanoBoyAdvance timing-only unit | 5 | 328 | 1250/2020 |
| + target-only data access, branch refill priced by the fetch | 5 | 261 | 819/2020 |

The third variant finally lands the probes and costs 554 timing slots, so it
cannot land alone. The probes and the suite move in opposite directions: the
suite's slots are fitted to the aggregate credit heuristic, so a hardware-true
fetch cost has to bring the data-access and branch accounting with it. That is
the M3/M4 body of work, not a fetch change.

References for that attempt: NanoBoyAdvance `HW/Bus/Timing.cc` (`Bus::Step`
fills the buffer on every cycle, a hit costs one cycle, and 32-bit timings are
`n16 + s16` and `2 * s16`), and GBAHawk's `MemoryMap.cpp` (one
`cpu_Last_Bus_Value`, and the prefetcher re-enabled after each completed ROM
access).

## Rejected experiments

Do not retry these without new evidence.

| experiment | result |
| --- | --- |
| full NanoBoyAdvance prefetch port | 2865 delta total; needs a per-cycle scheduler |
| waits ticked from `Bus.read`/`Bus.write` | 7946, cycles double-counted |
| global long-multiply minus one cycle | 1163/2020; the correction must be slot-dependent |
| `burstWait` `count`-based correction | 1897 and SIO 0/4 |
| empty-buffer hit rejection | probe unchanged, unit test broke |
| timer start tail (all variants) | probe 7/4, r94 worse (1852+) |
| cartridge-crossing burst +3 | 1897 (+3 on 52 entries) |
| uniform branch streaming in the slow slot | no change |
| load-use interlock | 2000/2020 Timing, 69/90 Timer IRQ, 0/4 SIO |
| NanoBoyAdvance timing-only prefetch | probe 2 -> 5, c_loop 291 -> 328, Timing 1373 -> 1250 |
| the same, with target-only data access and branch refill | c_loop 261, Timing 819 |

## Non-goals

- No accuracy feature beyond what the suites measure.
- No behavioural change for the default model during the migration.
- No component keeps its own clock.

## Cycle-stepped core (branch `cycle-handlers`)

The branch carries a second core in `src/core/cycle.zig` that charges every
access where it happens instead of summing a handler's cost at the end. It runs
only when a host calls `Emulator.enableCycleCore`, and the frame dumper turns it
on with `HOSHI_CYCLE_CORE=1`:

```sh
HOSHI_CYCLE_CORE=1 ./zig-out/bin/hoshi_dump_frame.exe path/to/rom.gba out.rgb555 0 0
```

The default core and every published suite score are untouched.

What the new core does today:

| area | state |
| --- | --- |
| ARM data processing, single and halfword transfers, LDM/STM, multiplies, branches, BX | done |
| Thumb decode (shifts, ALU, hi-register/bx, loads and stores, PUSH/POP, LDMIA/STMIA, branches, BL) | done |
| Exceptions: IRQ and SWI entry, banked stacks, return through SPSR | done |
| BIOS calls: Div, DivArm, Sqrt, GetBiosChecksum, CpuSet, CpuFastSet, IntrWait, LZ77, RLE | done |
| Clock: timers see each instruction's cycles in order; a transfer due mid-instruction runs then and stalls the CPU | done |
| mGBA suite through the new core | see scored replay below |

Both cartridge fixtures (ARM and Thumb Mode 3) draw their frames through this
core in the integration tests, and the unit tests pin the timer ordering, the
exception round trip, the block transfers, and the BIOS calls.

### Defects found by running the suite

Each one stopped the suite earlier:

1. PUSH/POP read their fields from the low byte instead of the top byte.
2. The SP adjustment only accepted the add encoding, not `sub sp, #imm`.
3. The Thumb `010001` group (BX and the hi-register moves) ran as ALU operations,
   so BX did not jump and every function-pointer call fell through.
4. A Thumb `pop {pc}` did not select the instruction set from the loaded address.
5. ARM ADC, SBC, and RSC were missing, so the first 64-bit add stopped the suite.
6. A Thumb BL applied its high offset to `first half + 2` instead of `+ 4`, so
   the target landed two bytes early.

### First scored replay

The Thumb interworking veneer uses BX PC. Reading the next halfword instead
of the architectural PC re-executed the veneer as an ARM store and changed SP.
The IRQ dispatcher now calls the installed handler and resumes through 0x138.

ReleaseFast, built-in BIOS, official r94 inputs and scored case ID hashes.
These are CPU suite results only; no video comparisons are included.

| Section | Cycle core | Default |
| --- | ---: | ---: |
| Memory | 1485/1552 | 1552/1552 |
| I/O read | 130/130 | 130/130 |
| Timing | 387/2020 | 2020/2020 |
| Timer count-up | 354/936 | 729/936 |
| Timer IRQ | 4/90 | 90/90 |
| Shifter | 140/140 | 140/140 |
| Carry | 93/93 | 93/93 |
| Multiply long | 72/72 | 72/72 |
| BIOS math | 615/615 | 615/615 |
| DMA | 1244/1244 | 1244/1244 |
| SIO read | 90/90 | 90/90 |
| SIO timing | 0/4 | 4/4 |
| Misc Edge | 4/12 | 7/12 |

IRQ propagation currently counts five charged cycles from the observed line.
Sampling at the ends of bus waits does not establish the exact phase of an
edge inside a wait. Next compare timer overflow, IF, vector entry and the
handler's first timer read before tuning the fetch and refill timings.

### Data beats and timer writes

The wait tables encode extra cycles. Each data beat also consumes one base
cycle and a taken branch has two refill beats. Timer writes through the
stepped core no longer pay the aggregate write charge a second time. The
first clock after enable is reserved for the start edge. ARM halfword loads
sample before the data beat completes. Same replay and ID checks as above.

| Section | Cycle core | Default |
| --- | ---: | ---: |
| Memory | 1485/1552 | 1552/1552 |
| I/O read | 130/130 | 130/130 |
| Timing | 372/2020 | 2020/2020 |
| Timer count-up | 582/936 | 729/936 |
| Timer IRQ | 90/90 | 90/90 |
| Shifter | 140/140 | 140/140 |
| Carry | 93/93 | 93/93 |
| Multiply long | 72/72 | 72/72 |
| BIOS math | 615/615 | 615/615 |
| DMA | 1244/1244 | 1244/1244 |
| SIO read | 90/90 | 90/90 |
| SIO timing | 0/4 | 4/4 |
| Misc Edge | 7/12 | 7/12 |

An unmasked timer can raise IF inside a multi-cycle wait. Its overflow edge
counts as the first of the five propagation cycles. Entry stays at the next
instruction boundary. Video IRQ edges still arrive from the frame loop.

### Halt and prescaler replay

Halt polls stop at serial completion or the next enabled HBlank. Timer
prescalers share the scheduler phase, and CPSR.I gates IRQ entry separately
from propagation. ARM data-processing writes to PC pay refill cycles.
The BIOS wait exit costs are HLE estimates, not hardware measurements.

| Section | Cycle core | Default |
| --- | ---: | ---: |
| Memory | 1552/1552 | 1552/1552 |
| I/O read | 130/130 | 130/130 |
| Timing | 372/2020 | 2020/2020 |
| Timer count-up | 915/936 | 729/936 |
| Timer IRQ | 90/90 | 90/90 |
| Shifter | 140/140 | 140/140 |
| Carry | 93/93 | 93/93 |
| Multiply long | 72/72 | 72/72 |
| BIOS math | 615/615 | 615/615 |
| DMA | 1244/1244 | 1244/1244 |
| SIO read | 90/90 | 90/90 |
| SIO timing | 4/4 | 4/4 |
| Misc Edge | 7/12 | 7/12 |
