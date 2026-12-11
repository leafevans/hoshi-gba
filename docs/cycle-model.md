# Cycle model

The emulator currently prices an instruction as one body cost plus a fetch
cost that is handed to the prefetch unit in bulk. That is enough for the
default model but not for the clusters that need per-cycle ordering. This file
records the target model and the rollout so the conversion can proceed one
handler class at a time.

## Target

Every cycle the CPU spends reaches the bus in order:

1. instruction fetch cycles (N/S) go through the cartridge prefetch unit and
   the wait-state tables, one halfword access at a time;
2. data access cycles (N/S/I) reach the timer clock, the prefetch burst and the
   DMA scheduler at the moment the access happens;
3. internal cycles (I) advance the timer clock and the prefetch burst without a
   bus access.

This matches NanoBoyAdvance's `Bus::Step(cycles)`, which is called from the
fetch path, every data access and every internal cycle. It is also why a
drop-in prefetch model alone cannot reproduce its numbers.

## Rollout

1. `Bus.tick(cycles)`: advance the timer clock and the prefetch burst by
   `cycles` relative to the start of the instruction. Add a per-instruction
   clock (`ticked`) that the emulator subtracts from the cycles it advances at
   the end, so no cycle is counted twice.
2. Convert the instruction fetch to call `tick` for its N/S cycles and drop the
   `timer_phase` shortcut, which only approximates the same thing.
3. Convert single load/store handlers: tick the access waits before the data
   is read or written, so a timer read inside an instruction sees the cycles
   that elapsed before it. Do not tick a wait from inside `Bus.read`/`Bus.write`
   while the handler still returns it: the ticked cycles are not subtracted from
   the instruction body, so the wait is counted twice (measured: timing delta
   total jumps from 1958 to 7946). The wait must be ticked by the handler and
   omitted from the value it returns.
4. Convert LDM/STM, then multiply/long-multiply, then block data transfers and
   the remaining multi-cycle instructions.
5. Once every handler ticks, switch the default model to the cycle path and
   re-run all suites; drop the legacy credit model.

## Verification

- `zig build test` stays green after every step;
- r94 Timing with `tools/compat/timing-deltas.py --score` must go down;
- `tests/fixtures/probes/fetch_probe` reads 7 cycles with the prefetcher off
  and about 4 with it on;
- the default r94 sections must stay at 2020/2020 while the rollout is behind
  the experimental switch.

## Remaining clusters (experimental model, r94 Timing 1371/2020)

`timing-deltas.py --group` on the current run ranks the failures by absolute
delta:

| cluster | entries | abs delta | typical delta |
| --- | --- | --- | --- |
| C (CpuSet/CpuFastSet window) | 8 | 406 | +66, +102 |
| BIOS | 48 | 212 | -2, -6, -7 |
| ldmia | 60 | 191 | -1, -3, -4 |
| umlal | 40 | 144 | +4, +5 |
| ldr | 54 | 134 | +1, +2 |
| Trivial | 56 | 116 | +1, +2 |
| umull | 36 | 104 | +3, +4 |
| mul | 67 | 97 | -1, +1, +2 |
| smlal | 40 | 96 | +1, +2 |
| nop | 55 | 92 | -1, -2 |

The multiply groups (umlal/umull/smull/smlal) are consistently positive: the
internal cycles of the long multiply are overcounted. ldmia is consistently
negative: the block transfer internal cycles are undercounted. The BIOS group
is negative, which points at the halt/SWI service timing. The C cluster is the
CpuSet window and is the largest single error.

Next targets, in expected-value order: (1) subtract one internal cycle from the
long multiply handlers, (2) add one cycle to LDM internal cycles, (3) revisit
BIOS SWI timing with the `gba_bios` reference, (4) CpuSet start/end window.
Uniform cluster adjustments were tested and rejected: subtracting one internal
cycle from every long multiply drops the timing score from 1371/2020 to
1163/2020, because only the prefetch configurations with certain wait-state
slots show the positive delta; the others are already exact. The multiply
correction has to be conditional on the wait-state slot (the same
`slowSequentialSlot` conditions the handler already uses), not global.