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

## Roadmap

State: the default (legacy) model is green (r94 Timing 2020/2020, SIO 4/4).
The experimental cycle model reaches 1371/2020 with 649 failing entries and an
absolute delta total of 1958; all changes stay behind `Bus.use_fetch_unit`
until the exit criteria below are met.

### Phase A - close the r94 timing gap (experimental path)

Ordered by measured absolute delta, each step conditional on the wait-state
slot or region it belongs to (global constants were tried and rejected):

1. long multiply internal cycles: DONE. The slot `extra` cycles that the legacy
   model needs are not needed by the cycle model at all (the deltas matched the
   `extra` formula exactly); zeroing them under `use_fetch_unit` removes the
   whole multiply cluster and moves the delta total from 1958 to 1848.
2. block transfer internal cycles (ldmia 191, stmia 46): add the missing
   internal cycles under the same slot conditions.
3. single load/store internal cycles (ldr 134, str 44).
4. BIOS cluster (212, delta -2/-6/-7): compare the SWI/halt service timing with
   the `gba_bios` reference.
5. C cluster (406, delta +66/+102): the CpuSet/CpuFastSet window; read the
   suite's timing.c cases and the HALTCNT/wait interaction.
6. residual phase errors (nop 92, Trivial 116) once the structural clusters are
   gone.

Exit criteria for Phase A: Timing 2020/2020 with the switch on, SIO timing 4/4,
no regression in Memory/I-O read/SIO read/video sections, default model still
2020/2020.

### Phase B - switch the default

Flip `use_fetch_unit` to true, delete the legacy credit model and the
`timer_phase` shortcut, run every suite (r94, jsmolka, alyosha, png183,
hw-test, hades), fix regressions, update CHANGELOG.

### Phase C - clusters outside r94

- alyosha prefetcher (18 failing): the buffer semantics once fetch timing is
  exact;
- hw-test `timer/tick-before-reload` (Codeberg upstream, 0/2) and the DMA
  `force-nseq-access` / `burst-into-tears` cases;
- alyosha DMA/interrupt interactions: use the mGBA `dma.c` expected tables and
  the GBAHawk/MesenCE implementations;
- r94 timer count-up (729/936): needs whole-machine cycle alignment.

### Phase D - finish

Merge to main, update CHANGELOG and the suite tables, remove the experimental
switch and dead ledger code.
Uniform cluster adjustments were tested and rejected: subtracting one internal
cycle from every long multiply drops the timing score from 1371/2020 to
1163/2020, because only the prefetch configurations with certain wait-state
slots show the positive delta; the others are already exact. The multiply
correction has to be conditional on the wait-state slot (the same
`slowSequentialSlot` conditions the handler already uses), not global.
### Phase A progress log

- prefetch credit ledger: DISABLED under `use_fetch_unit` (the unit drives the
  burst itself); Timing 1371 -> 1373/2020, delta total 1848 -> 1841.
- long multiply: DONE (commit "drop the legacy multiply slot extra");
  delta total 1958 -> 1848, the umlal/umull/smlal/smull clusters vanish.
- ldmia diagnostics (delta by config, from the run above): the first ldmia
  cases are positive under the "P.." / "PN." slots (+1, +2, +4, +8) and
  negative under "P.S" / "PNS" (-1, -2, -3, -5), plus Thumb "P.." cases at -3/-4.
  The sign split follows the sequential-wait slot, so the block-transfer
  correction has to be conditional on the same `slowSequentialSlot` split the
  multiply path used, and on ARM vs Thumb.
- remaining phase A clusters after the multiply fix: C (406), BIOS (212),
  ldmia (191), ldr (134), Trivial (116), mul (95), nop (92).
### BIOS cluster diagnostics

All failing BIOS entries are prefetch-on configurations; the prefetch-off
configurations pass. The delta grows with the SWI body size (division, ArcTan,
Sqrt loops): -1/-2 for the short calls, -6/-7 for the long ones, with the slow
sequential slot two cycles closer for Thumb. `PN.` is one cycle worse than
`P..`, i.e. the missing cycles scale with the BIOS bus accesses that the HLE
replaces. The fix therefore belongs in the HLE cycle accounting: the unit must
step through the BIOS internal/bus cycles the real BIOS would spend, not a
constant offset.
### ldmia cluster: per-test deltas

`ldmia sp,{r2}`: only the slow slots fail (-2); others pass.
`ldmia sp,{r2,r3}`: P.. +1, P.S -1.
`ldmia sp,{r2-r7}`: P.. +4, P.S -1 (and doubles with a second transfer).
`ldmia [0x07fffffc]!,{r3-r7}` (wraps into cartridge): consistently -3..-5,
more so in ARM than Thumb.

So two independent errors coexist: cartridge prefetch covers too much when the
base is outside the cartridge (positive), and not enough when the burst wraps
into it (negative). They have to be fixed in `burstWait`, not with one offset.
A first `burstWait` correction for this (subtract `count-2` outside the slow
slot, add one inside it) was tried and rejected: the delta total worsens from
1848 to 1897 and the SIO timing section drops to 0/4, so the burst wait is not
the right place for the whole correction either. The next attempt should
compare the unit state at each LDM unit against the expected `count`-dependent
values test by test.
### Probe reading (current cycle model)

`tests/fixtures/probes/fetch_probe` reads 7 cycles with the prefetcher off and 2
with it on. Hardware's equivalent window (the suite calibration entry with the
same instruction sequence shape) is about 7 and 4, so the cycle model is still
two cycles short on the very first fetch after the WAITCNT write. That deficit
lines up with the short BIOS/ldr deltas and with the C loop reading, and it is
the narrowest target for the next iteration: make that single fetch pay the
non-sequential cost while the unit is empty.
### Timer start tail experiment

Counting a short tail of the enabling store instruction for a freshly enabled
timer confirms the probe diagnosis: in the slow wait-state slot a two-cycle
tail makes the probe read exactly 7/4 (off/on) against hardware, and the SIO
timing section stays at 4/4. The r94 score however rises from 1848 to 1864
(1365/2020), and a one-cycle tail gives 1856, so the tail is not uniform: the
timing cases expect it only for some start writes. The next step is to find the
predicate (timer start register plus the instruction shape) instead of a
constant tail. A refined predicate (prefetch on, slow slot, ARM only)
reproduces hardware's 7/4 probe reading and keeps SIO at 4/4 but still scores
1852 against 1848, so the tail is not adopted; the r94 configurations that it
helps and hurts balance out with the current prefetch accounting.
### Rejected: uniform cartridge-crossing burst correction

Adding three cycles to every load burst that crosses into the cartridge (from
the per-test ldmia diagnostics) overcorrects: the cluster moves from 182 to 238
(+3 on 52 entries) and the delta total from 1841 to 1897. The crossing cases
are not uniform; split them by the starting region and the remaining count
before touching `burstWait` again.
### Default-path equivalence (verified)

With `use_fetch_unit` off the branch reproduces the main-branch suite results:
r94 Timing 2020/2020 and SIO 4/4; alyosha 34 pass / 86 fail / 13 undetermined;
png183 13 / 37 / 10; hw-test 7 pass / 4 fail / 7 undetermined (Codeberg pin,
including the new `timer/tick-before-reload` at 0/2). The branch is therefore
safe to keep as an experimental vehicle without changing default behaviour.
### Loop probe

`tests/fixtures/probes/loop_probe` runs a five-instruction 16-iteration ROM
loop with the slow-slot WAITCNT value and times it with TM0. The legacy model
reads 476 cycles and the cycle model 470, i.e. basic loop fetch throughput is
already aligned between the two models. The C-loop cluster (410) therefore
comes from its specific instruction mix (memory operations plus branch), not
from generic loop fetching.
### Memory loop probe

`tests/fixtures/probes/loop_mem_probe` adds an IWRAM load and store to the loop
body. The legacy model reads 604 cycles and the cycle model 613, a 1.5% gap;
still far below the C-loop cluster delta, so the C-loop gap comes from its much
richer body (multiple literal-pool loads and register pressure), not from
adding single memory operations to a loop.
### Literal-pool loop probe

`tests/fixtures/probes/loop_lit_probe` reads two ROM constants per iteration.
The legacy model reads 892 cycles and the cycle model 919 (+3%), still far
below the C-loop gap (+102 in the slow slot). Before adding more probe shapes,
check whether the suite executes `CLoop` from IWRAM or EWRAM for some of its
configurations (the region would change the fetch path entirely).
### Step 1 result: which configurations fail

The suite macros (`include/macros.s`) run every timing test from four regions:
ROM text, IWRAM and EWRAM, in ARM and Thumb (`TEST_SINGLE`/`TEST_ARM`/
`TEST_THUMB`). Checking the SRAM logs shows that all remaining failures - C loop,
ldmia, BIOS, ldr - are **ROM-region, prefetch-on configurations only**; the
IWRAM and EWRAM variants of the same tests pass. The gap is therefore in the ROM
prefetch path, not in RAM instruction fetch, and it is largest in the slow
sequential slot (C loop +102 there, +18 in the normal slot).
### Dense loop probe

`tests/fixtures/probes/loop_dense_probe` runs a ten-instruction body with no
data accesses in the slow slot: legacy 796, cycle model 785. The cycle model is
not slower on dense sequential fetch, so the C-loop gap is not explained by
instruction count alone either. The remaining difference is likely that the
compiled C body is far longer per iteration (30+ instructions) and mixes the
literal loads, which is the next probe shape to try (a 24-32 instruction body).
### Long-body loop probe

`tests/fixtures/probes/loop_long_probe` runs 24 instructions before the branch
in the slow slot: legacy 1756, cycle model 1730. Even a C-sized body does not
reproduce the C-loop gap (the cycle model is still faster here). The next step
is therefore not another guessed probe shape: dump the actual disassembly of
the suite's `CLoop` body from `suite.gba` and replay that exact instruction
sequence in a probe/unit test.
### Compiler-generated C loop probe (reproduces the C-loop gap)

Build:

```
zig cc -target arm-freestanding-eabi -mcpu=arm7tdmi -marm -O2 -nostdlib \
  "-Wl,--entry=_start" tests/fixtures/probes/c_loop_probe.s \
  tests/fixtures/probes/c_loop_probe.c -o /tmp/c_loop.elf
zig objcopy -O binary -j .text /tmp/c_loop.elf tests/fixtures/probes/c_loop_probe.gba
```

The harness starts TM0, calls the compiler-generated loop and stops the timer.
Legacy model: 263 cycles; cycle model: 291 (+10.6%). Unlike every hand-written
probe, this reproduces the direction of the suite C-loop delta, so it is the
regression target for the next fix. Tracing this probe per instruction in both
models will show which instruction class accumulates the extra cycles
(probably the function prologue/epilogue and the loop counter access).
## Why the reference emulators pass and this port does not (yet)

mGBA, ares, NanoBoyAdvance, MesenCE and GBAHawk pass these timing tests because
their CPU cores are **cycle-driven from the ground up**: an instruction is
decomposed into N/S/I bus cycles, every access calls the bus one cycle at a
time, and the scheduler advances timers, DMA, the prefetch unit and the PPU on
the same clock. The tests were in part written against those implementations
(the mGBA suite by its author, alyosha/hw-test by the NanoBoyAdvance author),
so they encode that exact cycle ordering.

This port is **instruction-driven**: each handler returns one aggregate cycle
count that the emulator advances at once. Porting a component model (ares
prefetch, the full NanoBoyAdvance model) into that skeleton loses the ordering
information those models depend on. Measured evidence from this branch: the
NBA port scored worse (2865 vs 2066), bus-level wait ticking double-counted
(7946), and the timer tail that fixes the probe (7/4) costs r94 score because
it interacts with the aggregate fetch charges. The gap is architectural, not a
matter of one more constant.

## Complete plan

### Phase 1 - cycle-stepped instruction core (the enabler)

1. Add a per-cycle bus clock shared by CPU, timers, DMA, prefetch and PPU;
   `Bus.tick(cycles)` already exists for timers and is extended to every
   component (the hook is in place, it is only used for timers so far).
2. Decompose each instruction into its N/S/I cycles: the handlers stop
   returning aggregate costs and instead emit cycle-by-cycle accesses; the
   emulator advances exactly the emitted cycles.
3. Keep the legacy model behind the switch for the whole phase so main stays
   green; every step is verified against the probes and r94.

Gate: `c_loop_probe` reads 263 with the cycle model (it reads 291 today), and
the probe plus unit tests pass; default r94 still 2020/2020.

### Phase 2 - cartridge fetch exact (regression target)

1. Drive the prefetch unit from the per-cycle fetch phases (N refill, S drain),
   removing the remaining `timer_phase`/credit interactions.
2. Reproduce the slow-slot behavior with the compiler-generated `c_loop_probe`
   and then the C-loop cluster (410).
3. Re-check the timer start tail (probe 7/4) once fetch phases are ordered.

Gate: C loop cluster zero, probe 263, Timing P-mode calibration entries exact.

### Phase 3 - data accesses exact

1. LDR/STR: N/S access cycle then I cycle, wait states per access. ldr/str
   clusters (178) zero.
2. LDM/STM: N start + S units + I cycles; crossing-burst cases split by
   starting region and remaining count. ldmia cluster (182) zero.
3. Multiply/long multiply: I cycles per internal cycle. All multiply clusters
   zero.

### Phase 4 - BIOS, DMA and interrupts

1. HLE BIOS cycles emitted as bus/I cycles through the scheduler (BIOS cluster
   212).
2. DMA start delay, latch and open-bus as scheduler events; IRQ sampling at
   instruction boundaries (hw-test irq-delay/haltcnt cases).
3. Timer count-up absolute phase (r94 Timer count-up 729/936).

Gate: r94 Timing 2020/2020 with the cycle model, SIO timing 4/4, all other
sections unchanged.

### Phase 5 - switch and merge

1. Make the cycle model the default, delete the legacy aggregate model and the
   dead credit/phase code paths.
2. Run every suite (r94, jsmolka, alyosha, png183, hw-test, hades) and fix
   regressions; update CHANGELOG and the suite tables.
3. Merge the branch.

## Milestones and acceptance

| milestone | metric | today | goal |
| --- | --- | --- | --- |
| M1 cycle clock for all components | default r94 unchanged, tests green | done (timers only) | every component ticks |
| M2 c_loop_probe | cycles | 291 | 263 |
| M3 C loop cluster | absolute delta | 410 | 0 |
| M4 ldr/str, ldmia, multiply clusters | absolute delta | 178+182+~300 | 0 |
| M5 BIOS + DMA/timer clusters | absolute delta | 212 + count-up 729/936 | 0 |
| M6 r94 Timing with cycle model | passed | 1373/2020 | 2020/2020 |
| M7 all suites, default switched | summaries | legacy-equal | no regression |

Each milestone is a separate commit with the probe and delta numbers in the
message, and the default model must stay at its published results throughout.