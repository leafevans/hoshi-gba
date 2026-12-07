# Architecture

| Path | Responsibility |
| --- | --- |
| `src/root.zig` | Public Zig API: borrow ROM bytes, set input, run a frame, and read pixels. |
| `src/core/` | ARM decode and execution, guest bus, and Mode 3 capture. |
| `src/main.zig` | Host CLI and ROM file loading. |
| `src/desktop.zig` | SDL3 window, keyboard mapping, rendering, and host frame pacing. |
| `tests/` | Headless integration tests and the reproducible assembly fixture. |

The host loads SDL at runtime. The core does not use host time, files, or platform APIs. It counts guest cycles and advances the 228-line frame using 1,232 cycles per line. The host submits input as a pressed-bit mask; only the guest bus exposes the inverted KEYINPUT register. On an execution error the core records the guest PC and fetched instruction, if available.

The milestone skips BIOS execution, implements only a subset of ARM instructions, and uses approximate instruction timing without bus wait states. Thumb execution, interrupts, DMA, audio, saves, and other display modes are not implemented. Mode 3 captures an identity-transformed snapshot at a frame boundary; it does not render individual scanlines or emulate affine transformations. Windows is the current desktop target; mobile packaging is out of scope.

The original Mode 3 ROM is checked against [mGBA](https://github.com/mgba-emu/mgba). Use [GBATEK](https://problemkaputt.de/gbatek.htm) for hardware details and the [mGBA Test Suite](https://github.com/mgba-emu/suite) as the core gains the required features.
