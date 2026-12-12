# ARM7TDMI core

[Core](../src/core/cpu.zig) executes ARM and Thumb instructions. There is one
CPU per emulator and no runtime CPU selector. The CPU borrows the emulator's
bus, so initialize the emulator in its final storage location.

## Execution

The PC records the next instruction. Operand reads account for the pipeline;
branches charge the refill and invalidate fallthrough prefetch progress.
Register banks hold SP, LR and SPSR. User and system share a bank. FIQ also
swaps R8-R12. Exceptions save CPSR before entering ARM state.

The built-in BIOS handles supported SWIs and dispatches IRQs through the
handler pointer at 0x03007FFC. BIOS timings are estimates. See the
[timing model](timing-model.md) for clock ownership and limitations.

## Verification

Run `zig build test` and `zig build frame-dump -Doptimize=ReleaseFast`.
The [compatibility tools](../tools/README.md) verify ROM hashes and record
per-case results. Compare case IDs, not just totals. Treat undetermined
screens and execution errors separately from passes.

The migration baseline covered r94 (13 scored sections and seven video
comparisons), jsmolka, Hades, hw-test, png183 and Alyosha. The r94 manifest
remains the historical comparison point, not a list of current failures.
