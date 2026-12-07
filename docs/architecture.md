# Architecture

| Path | Responsibility |
| --- | --- |
| `src/root.zig` | Public Zig API: borrow ROM bytes, set input, run a frame, and read pixels. |
| `src/core/` | ARM decode and execution, guest bus, and Mode 3 capture. |
| `src/main.zig` | Host CLI and ROM file loading. |
| `src/desktop.zig` | SDL3 window, keyboard mapping, rendering, and host frame pacing. |
| `tests/` | Headless integration tests and the reproducible assembly fixture. |

The host loads SDL at runtime. The core does not use host time, files, or platform APIs. It counts guest cycles and advances the 228-line frame using 1,232 cycles per line. The host submits input as a pressed-bit mask; only the guest bus exposes the inverted KEYINPUT register. On an execution error the core records the guest PC and fetched instruction, if available.

The core skips BIOS execution and interprets ARM and Thumb instructions, including banked CPU modes. Timers, CPU IRQ entry, and immediate and display-triggered DMA are implemented with approximate timing. The built-in IRQ stub dispatches to the cartridge's callback without a BIOS image; it is not a full BIOS implementation. Instruction timing does not model bus wait states, and DMA transfers do not consume guest cycles yet. Modes 3 and 4 draw visible lines at HBlank before that line's DMA, using an identity BG2 transform. Mode 4 reads 8-bit indices from the selected VRAM page and resolves them through the background palette. Mode 0 composes tile backgrounds BG0-BG3 with per-background control, scroll, 4/8-bit tile data, palette banks, and priority ordering. Mode 0 also renders normal and affine OBJ with 4/8-bit tile data, 1D/2D mapping, and BG/OBJ priority composition. Semi-transparent OBJ can alpha-blend with the visible background or backdrop selected in BLDCNT. Mode 0 supports WIN0, WIN1, and OBJ windows for BG and OBJ visibility, with WIN0 taking priority over WIN1, then OBJ, then the outside region. Window bounds are sampled per scanline. Mode 0 resolves the two frontmost visible layers per pixel before applying alpha blending or BLDY brightening and darkening. Normal effects require first-target selection and window permission; semi-transparent OBJ forces alpha blending with an eligible second target even if the window disables effects. Mode 1 reuses the text BG0/BG1 and OBJ samplers and the same pixel compositor, adding tiled affine BG2 with signed reference coordinates, 8.8 matrix coefficients, and optional coordinate wrapping. Per-line OBJ cycle limits and the remaining display modes are not implemented. Windows is the current desktop target; mobile packaging is out of scope.

## Reference validation

On Windows, run the optional headless comparison from the repository root with Zig 0.17.1 and the x86-64 [mGBA libretro core](https://buildbot.libretro.com/nightly/windows/x86_64/latest/mgba_libretro.dll.zip):

```powershell
.\tools\compare_frames.ps1 -MgbaDll .zig-cache/mgba/mgba_libretro.dll -SampleFrames 2,4
```

The Mode 0 fixture uses input masks `0,0,16,0` and outputs 240x160 little-endian RGB555 frames. With mGBA `0.11-205-1cf9aba` (DLL SHA-256 `d90365d5d6b779efb1d45957b3de76deaac0472c0adb09a408b263f2687b2a75`), sampled frames 2 and 4 match byte for byte. Frame 1 first differs at (0,5), blue versus forced-blank white; frame 3 differs in when the movement is visible. These are startup and frame/input-boundary discrepancies, not resolved timing fixes. Use `-SampleFrames 1,2,3,4` to reproduce the first discrepancy. The upstream mGBA Test Suite timer, timer-IRQ, and DMA ROM cases have not been run; the local timer-IRQ fixture tests one complete overflow-to-return path independently.

## Verified behavior

Run `zig build test --summary all` with Zig 0.17.1. The tests do not require SDL or a BIOS image. Both self-authored Mode 3 ROMs are covered by headless integration tests. The CPU tests step instruction bytes through the guest bus and check registers, flags, and execution state:

| Area | CPU regression coverage |
| --- | --- |
| Interworking | ARM `BX` enters Thumb; Thumb `BX` returns to ARM with word alignment; Thumb `BLX` (an ARMv5T encoding) reports an unsupported instruction. |
| Register shifts | ARM and Thumb `ROR` with counts 0, 32, 33, and 256; check result and carry, and verify overflow is preserved. |
| Arithmetic flags | ARM and Thumb `ADC` and `SBC` across the signed overflow boundary. |
| Unaligned RAM loads | ARM word rotation; ARM and Thumb unsigned rotation and signed-byte fallback for odd-address halfword loads. |

The new vectors are local tests informed by the [mGBA Test Suite](https://github.com/mgba-emu/suite) carry, shifter, and memory tests and the [mGBA](https://github.com/mgba-emu/mgba) Thumb decoder. The upstream ROM itself was not run: these results do not cover its BIOS and IRQ services, timer and DMA cases, or exact timing. This baseline is not a claim of full instruction or commercial ROM compatibility.

The original Mode 3 ROM was previously checked against mGBA. See [GBATEK](https://problemkaputt.de/gbatek.htm) for hardware details.
