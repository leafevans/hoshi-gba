# Architecture

HoshiGBA keeps a host-free guest core separate from its hosts: the Flutter app on
Android and the headless tools on the desktop.

## Modules

| Path | Responsibility |
| --- | --- |
| `src/root.zig` | Public API: the guest machine and frame type. |
| `src/machine.zig` | System-neutral wrapper (`System` GBA/GB/GBC); only GBA exists. |
| `src/emulator.zig` | Frame loop: CPU, bus, video, audio, and save accessors. |
| `src/core/cpu.zig` | ARM/Thumb execution, banked modes, exceptions, HLE interrupt path. |
| `src/core/bus.zig` | Memory map, I/O registers, open bus, save routing. |
| `src/core/video.zig` | Scanline renderer for modes 0-5, windows, mosaic, blending. |
| `src/core/sound.zig` | PSG and direct sound, 32768 Hz stereo mixer. |
| `src/core/timers.zig` | Four timers, prescalers, cascade, IRQ. |
| `src/core/dma.zig` | Four DMA channels, timed transfers, EEPROM bursts. |
| `src/core/save.zig` | SRAM, EEPROM, and FLASH with cartridge detection. |
| `src/core/bios.zig` | HLE software interrupts and the IRQ dispatcher stub. |
| `src/core/arm_mul.zig` | ARM7TDMI multiply model, including its carry flag. |
| `src/mobile.zig` | C ABI for the Android shell. |
| `tests/integration.zig` | Headless ROM tests. |
| `tools/`, `mobile/` | Frame export and runners; Flutter handheld shell. |

`Machine` tags the core by system and `System` is part of the C ABI. Only the
GBA variant exists, and `create` rejects the other tags, so a host never gets a
half-initialised machine. Frame size, pixels, audio, and saves all flow through
the wrapper; hosts do not hard-code 240x160.

## Core loop

The core uses no host time, files, or platform APIs. It counts guest cycles and
advances 228 lines of 1,232 cycles each. `runFrame` returns at line 0 and
`runToVBlank` at line 160, both at instruction boundaries. Hosts pass a
pressed-bit mask in KEYINPUT order; an execution error records the guest PC and
the fetched encoding.

### Video

Modes 0-5 render a scanline at HBlank before that line's DMA, so a mid-frame
transfer appears on the next line. Text modes compose BG0-BG3 with scroll,
4/8-bit tiles, palette banks, and priority; OBJ rendering supports 1D/2D mapping,
rotation, and scaling; affine backgrounds use the 32x32-tile block layout. Modes
3-5 feed the bitmap through the same composite path as BG2, so sprites, windows,
and effects apply over it.

The compositor resolves the two frontmost layers per pixel, then applies alpha
blending, brightening, or darkening from `BLDCNT`/`BLDALPHA`/`BLDY`. WIN0,
WIN1, the OBJ window, and the outside region gate visibility in that order,
sampled per scanline; window bounds wrap when X1 exceeds X2. Mosaic uses the
per-layer registers, and the backdrop shows where every layer is transparent.

### Sound

Four PSG channels share a 512 Hz frame sequencer for envelope, length, sweep, and
noise; direct sound A and B come from two DMA-fed FIFOs. The mixer emits
interleaved stereo 16-bit samples at 32768 Hz. FIFOs advance on the selected
timer overflow and are refilled by DMA1/2, repeating the last sample when dry. A
full host ring drops samples instead of stalling the core.

### Saves

Save devices are autodetected from cartridge markers: SRAM on the byte bus,
EEPROM through the bit-serial DMA protocol (a 512-byte part grows to 8 KiB when
software addresses past it), and FLASH with unlock, ID mode, sector/chip erase,
programming, and 1 Mbit bank switching. The active region is exposed as raw
bytes; the Android shell keeps one file per cartridge game code.

### BIOS and interrupts

The core does not run the BIOS boot code. Software interrupts are emulated:
fixed-point math, `RegisterRamReset`, affine setup, `BitUnPack`,
LZ77/RLE/Huffman, and difference filters run to completion; `Halt` and `Stop`
wait for an enabled source; sound-driver calls are stubs; `SoftReset` restarts
at the cartridge entry. `IntrWait` models the BIOS halt loop: discard once on
entry, return only after the handler records the source in `0x03007FF8`, and
keep `IME` enabled while waiting.

An interrupt raised by a retiring instruction waits for the fitted entry
latency; one already pending after the BIOS stub is entered at once, so nested
timer interrupts cannot let the mainline run between them. `REG_IF` is
acknowledged when the stub returns, and the dispatcher reads the handler pointer
at `0x03007FFC`, falling back to the cartridge vector at `0x08000040`.

## Timing

Costs are charged per instruction; fetch, data, burst, and branch waits come from
the WAITCNT tables in `src/core/waitstates.zig`, and the cartridge prefetch
buffer refunds the sequential part it covered. The measurement model, open
questions, and the next refactor are in [timing-model.md](timing-model.md).

## Performance baseline

Measured on an Android 16 x86_64 emulator with SwiftShader and a profile build,
so the UI numbers are pessimistic for a phone:

| Measurement | Result |
| --- | ---: |
| Core alone, 600 frames through the C ABI | 7.5 ms/frame |
| Core step inside the app isolate | 9.4-10.0 ms/frame |
| RGB555 to RGBA conversion in Dart | 0.75-0.86 ms/frame |
| End-to-end pipeline | about 29 fps (35 ms/frame) |

The core fits the 16.7 ms budget with headroom and the Dart conversion is under
a millisecond; the remaining cost is frame delivery (`decodeImageFromPixels`
plus a full-screen repaint on the software renderer). Re-measure on hardware
before changing that path.

## Validation

`zig build test --summary all` needs neither a frontend nor a BIOS image.
Self-authored fixtures run through headless integration tests, and CPU tests
step instruction bytes through the bus and check registers, flags, and state
(interworking, register shifts, arithmetic flags, unaligned loads).

The public GBA test suite runs under the headless harness:
`tools/run_suite.ps1` boots one section and reports its score.

| Section | Result |
| --- | ---: |
| BIOS math | 615/615 |
| I/O read | 130/130 |
| DMA | 1244/1244 |
| Memory | 1552/1552 |
| Timing | 2020/2020 slots pass |
| Timer count-up | 521/936 |
| Timer IRQ | 84/90 |
| Video / Shifter / Carry / Multiply long / SIO read | 0 failures |
| Misc edge | 7 failures |
| SIO timing | 4 failures |

The math cases check exact registers and flags after `ArcTan`, `ArcTan2`,
`Sqrt`, `Div`, and `DivArm`. The memory section passes fully: reads with no
memory unit behind them report the pipeline's prefetched word or, in the BIOS
window without an image, the service's word; the cartridge past the chip returns
the Game Pak address pattern; the copy services reject a source below EWRAM.

## Limitations

- Interrupts are scheduled at instruction boundaries, so a few timer and timing
  cases still miss by a cycle or two.
- The HLE BIOS covers the documented software interrupts, not the boot code or
  the sound driver's playback engine.
- No RTC save type, no EEPROM settle timing, and FLASH busy polling reports
  ready immediately.
- Commercial ROM compatibility is not claimed; the test suite and the
  self-authored fixtures are the validation surface.
