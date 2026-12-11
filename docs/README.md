# Core timing work

Entry point for the cycle-accurate core effort. Detailed material lives in the
two documents below; this page is the short version.

## Status

| model | r94 Timing | SIO | delta total |
| --- | --- | --- | --- |
| default (`Bus.use_fetch_unit = false`) | 2020/2020 | 4/4 | - |
| cycle model (switch on) | 1373/2020 | 4/4 | 1841 |

The default model matches the main branch across every suite (r94, alyosha
34/86/13, png183 13/37/10, hw-test 7/4/7). `zig build test` is green.

## Documents

- [architecture.md](architecture.md) - module map of the emulator core and its
  hosts.
- [timing-model.md](timing-model.md) - how the default model counts cycles and
  what the timing suite measures today.
- [cycle-core-architecture.md](cycle-core-architecture.md) - target
  scheduler/CPU/bus architecture and the M1-M6 migration order.
- [cycle-model-log.md](cycle-model-log.md) - measurement log: per-cluster
  diagnostics, probes, and every rejected experiment with numbers.

## Probes

`tests/fixtures/probes/` holds ROM probes that time known instruction sequences
with TM0: `fetch_probe` (first fetch window), `loop_probe`, `loop_mem_probe`,
`loop_lit_probe`, `loop_dense_probe`, `loop_long_probe` and `c_loop_probe`
(compiler-generated C loop, the current regression target: 263 cycles with the
legacy model against 291 with the cycle model).

## Tooling

- `tools/compat/timing-deltas.py --score|--group` turns an r94 SRAM log into a
  delta total or a per-test breakdown.
- `tools/compat/run_baseline.py`, `run_jsmolka.py`, `run_screen_suite.py` run the
  external suites.

## Migration status

- M1a done: `Scheduler` exists with absolute deadlines.
- M1b step 1 done: every timer advance reads `Bus.clock()` instead of
  `bus.now`.
- M1b step 2 (DMA absolute deadlines) deferred on purpose: `timer_phase` still
  carries the DMA immediate-start visibility (+2 cycles) that hw-test
  `dma/latch` and `dma/start-delay` depend on, and the fetch phase. Replacing
  it before the per-cycle fetch conversion (M2) is pure regression risk with no
  metric gain; it goes away with the handler conversion instead.
- Next actionable: M2, emit fetch cycles one by one and bring `c_loop_probe`
  from 291 back to 263. The C loop cluster (410) and the BIOS cluster (212) are
  the two targets that follow.
