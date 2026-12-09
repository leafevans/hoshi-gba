# Architecture

| Path | Responsibility |
| --- | --- |
| `src/root.zig` | Public Zig API: borrow ROM bytes, set input, run a frame, and read pixels. |
| `src/core/` | ARM decode and execution, guest bus, and Mode 3 capture. |
| `tools/dump_frame.zig` | Headless ROM replay and frame export for development. |
| `src/mobile.zig` | C ABI for the mobile shell: create, run a frame, destroy. |
| `mobile/` | Flutter Android shell: handheld UI, touch input, and the FFI worker isolate. |

## Mobile shell

The Flutter app owns presentation only. `lib/emulator_session.dart` owns the core
isolate: it copies the ROM once when opened, runs one frame per `step`, and closes
the isolate before another ROM is opened, so a superseded ROM cannot deliver a
frame. `lib/emulator_worker.dart` is that isolate and talks to `libhoshi_mobile.so`
over FFI. `lib/controls.dart` maps multi-touch to the ten-bit key mask, one finger
per key, so chords such as Right+A work; `lib/handheld.dart` paces frames, clears
input when the app leaves the foreground, and draws each frame with `RawImage` at
nearest-neighbour scaling on a 3:2 screen area. `lib/rom_loader.dart` supplies
either the bundled ROM or a file from the system picker, which needs no storage
permission.

Android links against bionic, which Zig cannot supply on its own, so the build
compiles the core to a position-independent object and links it with the NDK's
clang (`zig build android-core` and `android-core-x86_64`, both driven by
`android/app/build.gradle.kts`). The APK carries `arm64-v8a` and `x86_64`.

### Performance baseline

Measured on the Android 16 x86_64 emulator with SwiftShader (software GL) and the
profile build, so the UI-side numbers are pessimistic for a phone:

| Measurement | Result |
| --- | ---: |
| Core alone, 600 frames via the C ABI | 7.5 ms/frame |
| Core step inside the app isolate | 9.4–10.0 ms/frame |
| RGB555 to RGBA conversion in Dart | 0.75–0.86 ms/frame |
| End-to-end pipeline | about 29 fps (35 ms/frame) |

The core fits inside the 16.7 ms frame budget with headroom, and the Dart
conversion is under a millisecond. The remaining cost is frame delivery —
`decodeImageFromPixels` plus a full-screen repaint on the software renderer.
That is why the shell still uses `RawImage` with nearest-neighbour scaling: moving
to `Texture` would trade Dart work for native plumbing without evidence that the
GPU path is the limit. Re-measure on a physical device before changing it.
| `tests/` | Headless integration tests and the reproducible assembly fixture. |

The core does not use host time, files, or platform APIs. It counts guest cycles and advances the 228-line frame using 1,232 cycles per line. The sound unit synthesizes the four PSG channels with a 512 Hz frame sequencer, envelope, length, sweep, and noise logic, plus direct sound A/B from two DMA-fed FIFOs. The mixer emits interleaved stereo samples at 32768 Hz and the host drains them with `readAudio`/`hoshi_read_audio`; the ring drops samples if the host falls behind. The Android shell writes one frame of audio per step over a platform channel, and a short bounded queue feeds a streaming `AudioTrack` so a slow frame drops a chunk instead of piling up latency. Direct-sound FIFOs advance one sample per overflow of the timer selected in SOUNDCNT_H and are refilled by DMA1/DMA2 on the special timing request; the last sample repeats if the queue runs dry. Saves are autodetected from the cartridge markers: SRAM through the byte bus at 0x0E000000, EEPROM through the bit-serial DMA protocol at 0x0D000000 (a 512-byte part grows to 8 KiB when software addresses past it), and FLASH with its unlock sequence, ID mode, sector/chip erase, programming, and 1 Mbit bank switching. The active region is exposed as raw bytes so the host owns persistence, and the Android shell keeps one file per cartridge game code. The host submits input as a pressed-bit mask; only the guest bus exposes the inverted KEYINPUT register. On an execution error the core records the guest PC and fetched instruction, if available.

The core skips BIOS execution and interprets ARM and Thumb instructions, including banked CPU modes. Timers, CPU IRQ entry, and immediate and display-triggered DMA are implemented with approximate timing. The built-in IRQ stub dispatches to the cartridge's callback without a BIOS image. Software interrupts are emulated in [`src/core/bios.zig`](../src/core/bios.zig): the fixed-point math services, `RegisterRamReset`, affine setup, `BitUnPack`, LZ77/RLE/Huffman, and the difference filters run to completion; `Halt`/`Stop` wait for an enabled source; the sound-driver calls are stubs, and `SoftReset` restarts at the cartridge entry because the core does not run the BIOS boot code. Instruction timing does not model CPU bus wait states. Only incrementing 32-bit immediate DMA3 from EWRAM to IWRAM charges guest cycles; the copy is still atomic, not modeled beat by beat. Modes 3 and 4 draw visible lines at HBlank before that line's DMA, using an identity BG2 transform. Mode 4 reads 8-bit indices from the selected VRAM page and resolves them through the background palette. Mode 0 composes tile backgrounds BG0-BG3 with per-background control, scroll, 4/8-bit tile data, palette banks, and priority ordering. Mode 0 also renders normal and affine OBJ with 4/8-bit tile data, 1D/2D mapping, and BG/OBJ priority composition. Semi-transparent OBJ can alpha-blend with the visible background or backdrop selected in BLDCNT. Mode 0 supports WIN0, WIN1, and OBJ windows for BG and OBJ visibility, with WIN0 taking priority over WIN1, then OBJ, then the outside region. Window bounds are sampled per scanline. Mode 0 resolves the two frontmost visible layers per pixel before applying alpha blending or BLDY brightening and darkening. Normal effects require first-target selection and window permission; semi-transparent OBJ forces alpha blending with an eligible second target even if the window disables effects. Mode 1 reuses the text BG0/BG1 and OBJ samplers and the same pixel compositor, adding tiled affine BG2 with signed reference coordinates, 8.8 matrix coefficients, and optional coordinate wrapping. Mode 2 applies the same affine sampler to BG2 and BG3 with independent matrices and reference points, and affine maps above 128x128 are read in 32x32-tile blocks like hardware. Mode 5 reads the 160x128 direct-colour page selected by DISPCNT bit 4 and shows the backdrop outside it. Background mosaic (BGxCNT bit 6) and OBJ mosaic (attribute 0 bit 12) sample the top-left pixel of each block using MOSAIC. Per-line OBJ cycle limits are not implemented. The product targets mobile devices, starting with Android. The headless test matrix verifies core behavior on development hosts, not desktop app support.

## Reference validation

On Windows, run the optional headless comparison from the repository root with Zig 0.17.1 and the x86-64 [mGBA libretro core](https://buildbot.libretro.com/nightly/windows/x86_64/latest/mgba_libretro.dll.zip):

```powershell
.\tools\compare_frames.ps1 -MgbaDll .zig-cache/mgba/mgba_libretro.dll -SampleFrames 2,4
```

Headless export samples at VBlank entry (line 160), matching when mGBA completes a visible frame. The core `runFrame` still returns at line 0. With the old export boundary, each new key mask arrived after the fixture's previous VBlank input update, so movement appeared one sample later. With no input, a one-frame Right press, or a two-frame Right press followed by release, samples 2 through 5 match byte for byte against mGBA `0.11-205-1cf9aba` (DLL SHA-256 `d90365d5d6b779efb1d45957b3de76deaac0472c0adb09a408b263f2687b2a75`). Sample 1 still first differs at (0,5), blue versus forced-blank white. The reference's BIOS-less video reset starts at VCOUNT 126, whereas HoshiGBA starts at line 0; the first sample therefore begins from different video state. This is separate from the input sampling boundary. The initial line difference is known, but the two startup paths have not been fully aligned or verified against hardware. The upstream suite ROM runs under the same harness: BIOS math passes all 615 cases, timer count-up passes 534 of 936 cases, timer IRQ passes 84 of 90, DMA passes 1116 of 1244, I/O read passes all 130 cases, and memory passes 1484 of 1552. The math cases check the exact registers and flags after `ArcTan`, `ArcTan2`, `Sqrt`, `Div`, and `DivArm`. Getting there required SWI `0x04` (`IntrWait`), starting a timer only after the instruction that enables it, acknowledging `REG_IF` when the BIOS handler returns, ignoring writes to ROM and the BIOS area, and giving interrupt entry a fixed cost so a handler does not preempt the instructions that observe the flag. `IntrWait` now models the BIOS halt loop: the entry-time discard happens once, the call returns only after the handler records the source in `0x03007FF8`, and the wait keeps `IME` enabled like `hle-bios.s`. A request raised by a retiring instruction waits for the fitted entry latency, while a request still pending after the BIOS stub is entered immediately, so nested timer interrupts do not let the mainline run between them. A timer register write lands after the store's first cycle: one cycle is charged before it and the rest after, and a channel enabled by that write starts counting only on the next instruction; a newly enabled channel is not advanced by the rest of its own instruction. These three details (a 5-cycle entry delay, a 17-cycle BIOS prologue and 12-cycle epilogue in the HLE stub, and the split write) are what the timer suites pin down. The entry cost is a calibrated approximation, not a cycle-accurate pipeline model; the remaining timer cases turn on instruction and bus waitstate timing, which the core still does not model.

### Timing baseline

The self-authored [timing probe](../tests/fixtures/README.md#timer-and-dma-timing-probe) runs on both HoshiGBA and mGBA `0.11-205-1cf9aba`. The first two pixels of sample 2 encode the results:

| Measurement | HoshiGBA before | HoshiGBA now | mGBA |
| --- | ---: | ---: | ---: |
| First TM0 read after enabling `/1` | 2 | 2 | 7 |
| TM0 delta, DMA disabled (16 or 64 words) | 5 | 5 | 19 |
| TM0 delta, DMA enabled (16 words) | 5 | 119 | 133 |
| TM0 delta, DMA enabled (64 words) | 5 | 455 | 469 |

Subtracting the disabled control gives an added DMA stall of 114 or 450 cycles in both emulators. This matches two setup cycles plus six cycles per 32-bit EWRAM read and one per IWRAM write. During the modeled stall, the CPU stops while timers and video advance; the transfer itself is still atomic. Other DMA paths and CPU bus wait states remain unmodeled. The IRQ fixture verifies callback delivery and return, not interrupt latency.

## Verified behavior

Run `zig build test --summary all` with Zig 0.17.1. The tests do not require a frontend or a BIOS image. Both self-authored Mode 3 ROMs are covered by headless integration tests. The CPU tests step instruction bytes through the guest bus and check registers, flags, and execution state:

| Area | CPU regression coverage |
| --- | --- |
| Interworking | ARM `BX` enters Thumb; Thumb `BX` returns to ARM with word alignment; Thumb `BLX` (an ARMv5T encoding) reports an unsupported instruction. |
| Register shifts | ARM and Thumb `ROR` with counts 0, 32, 33, and 256; check result and carry, and verify overflow is preserved. |
| Arithmetic flags | ARM and Thumb `ADC` and `SBC` across the signed overflow boundary. |
| Unaligned RAM loads | ARM word rotation; ARM and Thumb unsigned rotation and signed-byte fallback for odd-address halfword loads. |

The new vectors are local tests informed by the [mGBA Test Suite](https://github.com/mgba-emu/suite) carry, shifter, and memory tests and the [mGBA](https://github.com/mgba-emu/mgba) Thumb decoder. The upstream ROM now runs far enough to report its timer, timer-IRQ, and DMA suites, but those cases mostly fail as described under [timing baseline](#timing-baseline); these results do not yet cover its BIOS and IRQ services or exact timing. This baseline is not a claim of full instruction or commercial ROM compatibility.

The original Mode 3 ROM was previously checked against mGBA. See [GBATEK](https://problemkaputt.de/gbatek.htm) for hardware details.
