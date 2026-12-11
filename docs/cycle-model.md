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
