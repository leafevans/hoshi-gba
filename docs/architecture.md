# Architecture

HoshiGBA separates a host-free guest core from the hosts that drive it: a
Flutter app on Android and headless tools on the desktop.

## Module layout

| Path | Responsibility |
| --- | --- |
| `src/root.zig` | Public API surface: re-exports the guest machine and the frame type. |
| `src/machine.zig` | System-neutral machine wrapper: GBA today, Game Boy and Game Boy Color reserved as union members. |
| `src/emulator.zig` | GBA guest machine: CPU, bus, and video wired into the frame loop, plus save and audio accessors. |
| `src/core/cpu.zig` | ARM and Thumb decode and execution, banked modes, exceptions, and the HLE interrupt path. |
| `src/core/bus.zig` | Memory map, I/O register file, open bus, and save-device routing. |
| `src/core/video.zig` | 228-line timing, Mode 0-5 rendering, windows, mosaic, and color effects. |
| `src/core/sound.zig` | Four PSG channels, direct-sound FIFOs, and the 32768 Hz mixer. |
| `src/core/timers.zig` | Four timers with prescalers, cascade, and IRQ flags. |
| `src/core/dma.zig` | Four DMA channels, immediate and timed transfers, and EEPROM bit bursts. |
| `src/core/save.zig` | SRAM, EEPROM, and FLASH devices with cartridge autodetection. |
| `src/core/bios.zig` | High-level emulation of the BIOS SWIs plus the IRQ dispatcher and return stub. |
| `src/mobile.zig` | C ABI for the Android shell. |
| `tests/integration.zig` | Headless ROM tests: video, input, timing, and fault reporting. |
| `tools/` | Headless frame export, test-suite runner, and mGBA comparison. |
| `mobile/` | Flutter Android shell: handheld UI, input, FFI worker, and audio. |

### Systems

`src/machine.zig` wraps the per-system core behind a tagged union. The
`System` enum (GBA 0, GB 1, GBC 2) is part of the C ABI. Only the GBA variant
exists today; `create` rejects the other tags so a host never receives a
half-initialised machine. Everything a host needs (frame size, pixels, audio,
saves) goes through the wrapper, which is why the Flutter shell and the native
ABI do not hard-code 240x160 any more.

## Core design

The core uses no host time, files, or platform APIs. It counts guest cycles and
advances a 228-line frame at 1,232 cycles per line, which makes the frame an
observable boundary: `runFrame` returns at line 0 and `runToVBlank` returns when
line 160 is reached, both at instruction boundaries. The host submits input as a
pressed-bit mask in KEYINPUT order; only the guest bus exposes the inverted
`KEYINPUT` register. On an execution error the core records the guest PC and, if
it was fetched, the instruction encoding, plus the bus address for an unmapped
access.

### Video

Modes 0 through 5 render per scanline: the visible line is drawn at HBlank before
that line's DMA, so a mid-frame transfer shows up on the next line. Text modes
compose BG0-BG3 with per-background control, scroll, 4/8-bit tile data, palette
banks, and priority ordering, and render normal and affine OBJ with 1D/2D mapping,
rotation and scaling, and BG/OBJ priority. Affine backgrounds use the 32x32-tile
block layout. Mode 1 reuses the text samplers and compositor, adding an affine
BG2; Mode 2 draws two affine backgrounds; Modes 3-5 put the direct-color or
8-bit indexed bitmap into the same layer compositor as BG2, so sprites, windows,
and color effects apply over the bitmap and a disabled BG2 shows the backdrop.

The compositor resolves the two frontmost visible layers per pixel, then applies
alpha blending, brightening, or darkening selected by `BLDCNT`/`BLDALPHA`/`BLDY`.
Normal effects require first-target selection and window permission; a
semi-transparent OBJ forces alpha blending with an eligible second target even when
the window disables effects. WIN0, WIN1, and the OBJ window gate BG and OBJ
visibility in that order, with the outside region last, sampled per scanline.
The OBJ window comes from the same sprite pass as visible sprites, so it needs
the OBJ layer to be displayed (DISPCNT bit 12) as well as the window enable
(bit 15); both mGBA and SkyEmu gate it that way. Window bounds wrap when X1 is
greater than X2.
Mosaic applies to backgrounds and OBJ through their respective registers. When
every layer is transparent the backdrop color shows through.

### Sound

The sound unit synthesizes the four PSG channels with a 512 Hz frame sequencer
covering envelope, length, sweep, and noise logic, plus direct sound A and B from
two DMA-fed FIFOs. The mixer emits interleaved stereo 16-bit samples at 32768 Hz
and the host drains them with `readAudio`/`hoshi_read_audio`; the ring drops
samples if the host falls behind rather than stalling the core. Direct-sound
FIFOs advance one sample per overflow of the timer selected in `SOUNDCNT_H` and
are refilled by DMA1 or DMA2 on the special timing request; the last sample
repeats if the queue runs dry. The Android shell writes one frame of audio per
step over a platform channel, and a short bounded queue feeds a streaming
`AudioTrack` so a slow frame drops a chunk instead of building latency.

### Saves

Save devices are autodetected from the cartridge markers: SRAM through the byte
bus at `0x0E000000`, EEPROM through the bit-serial DMA protocol at `0x0D000000`
(a 512-byte part grows to 8 KiB when software addresses past it), and FLASH with
its unlock sequence, ID mode, sector and chip erase, programming, and 1 Mbit bank
switching. The active region is exposed as raw bytes so the host owns
persistence, and the Android shell keeps one file per cartridge game code.

### BIOS and interrupts

The core does not run the BIOS boot code. Software interrupts are emulated in
[`src/core/bios.zig`](../src/core/bios.zig): the fixed-point math services,
`RegisterRamReset`, affine setup, `BitUnPack`, LZ77/RLE/Huffman, and the
difference filters run to completion; `Halt` and `Stop` wait for an enabled
source; the sound-driver calls are stubs; and `SoftReset` restarts at the
cartridge entry. `IntrWait` models the BIOS halt loop: the entry-time discard
happens once, the call returns only after the handler records the source in
`0x03007FF8`, and the wait keeps `IME` enabled like `hle-bios.s`.

A request raised by a retiring instruction waits for the fitted entry latency,
while a request still pending after the BIOS stub is entered immediately, so
nested timer interrupts do not let the mainline run between them. `REG_IF` is
acknowledged when the stub returns, writes to ROM and the BIOS area are ignored,
and the dispatcher reads the handler pointer from `0x03007FFC`, falling back to
the cartridge IRQ vector at `0x08000040` when it is zero.

## Timing model

See [timing-model.md](timing-model.md) for how the suite measures instruction
costs and the remaining gaps in the cycle model.

Instruction costs are charged per instruction, not per bus cycle. The memory
controller is programmed through WAITCNT and applied per access, using the region
tables in [`src/core/waitstates.zig`](../src/core/waitstates.zig):

- An instruction fetch pays the code region's sequential wait.
- A load or store pays the target region's non-sequential wait plus the code
  region's non-sequential/sequential difference.
- LDM/STM and PUSH/POP pay one non-sequential cycle, sequential cycles for the
  remaining registers, and the code penalty once.
- A branch pays the refill cost of the target region.
- A timer register write lands after the store's first cycle, so one cycle is
  charged before the write and the rest after it; a channel enabled by that write
  starts counting on the next instruction.
- The interrupt path is fitted against the timer suites: a 5-cycle entry delay,
  then a 17-cycle BIOS prologue and a 12-cycle epilogue in the HLE stub, which
  stand in for the real handler's instructions.
- A timed DMA transfer from EWRAM to IWRAM stalls the CPU while timers and video
  keep advancing; the transfer itself is atomic rather than beat by beat.
- DMA address registers only mask the value (DMA0 cannot reach the cartridge
  window, so a ROM address wraps into open bus). Cartridge sources always
  stream forward regardless of the source-control bits, and a DMA read that
  finds no memory repeats the last value the engine transferred, which is what
  the suite's open-bus cases measure.

The cartridge prefetch buffer (WAITCNT bit 14) is modeled: while an instruction
executes, the cartridge loads up to eight halfwords ahead, one every
`seq16 + 1` cycles, and a fetch that lands inside that window costs no wait. The
window is dropped when execution leaves the cartridge ROM, so a branch or a
return into IWRAM does not reuse it. The remaining timer cases miss by a few
cycles because interrupts are scheduled at instruction boundaries rather than
cycle by cycle. See the [timing baseline](#timing-baseline) for the measured gap.

### Timing baseline

The self-authored [timing probe](../tests/fixtures/README.md#timer-and-dma-timing-probe)
runs on both HoshiGBA and mGBA `0.11-205-1cf9aba`. The first two pixels of
sample 2 encode the results:

| Measurement | HoshiGBA before | HoshiGBA now | mGBA |
| --- | ---: | ---: | ---: |
| First TM0 read after enabling `/1` | 2 | 0 | 7 |
| TM0 delta, DMA disabled (16 or 64 words) | 5 | 19 | 19 |
| TM0 delta, DMA enabled (16 words) | 119 | 133 | 133 |
| TM0 delta, DMA enabled (64 words) | 455 | 469 | 469 |

Three of the four measurements now match mGBA exactly: with cartridge wait states
modeled, the surrounding instruction cycles grow from 5 to 19, which is the whole
gap the probe showed before. The first counter read still differs because the
instruction that enables the timer skips the rest of its own cycles; the timer-IRQ
suite requires that behavior. Subtracting the disabled control gives an added DMA
stall of 114 or 450 cycles in both emulators, matching two setup cycles plus six
cycles per 32-bit EWRAM read and one per IWRAM write. The IRQ fixture verifies
callback delivery and return, not interrupt latency.

## Mobile shell

The Flutter app owns presentation only. `lib/emulator_session.dart` owns the core
isolate: it copies the ROM once when opened, runs one frame per `step`, and
closes the isolate before another ROM is opened, so a superseded ROM cannot
deliver a frame. `lib/emulator_worker.dart` is that isolate and talks to
`libhoshi_mobile.so` over FFI while forwarding the core's audio to
`lib/audio_sink.dart`. `lib/controls.dart` maps multi-touch to the ten-bit key
mask, one finger per key, so chords such as Right+A work; `lib/handheld.dart`
paces frames, clears input when the app leaves the foreground, and draws each
frame with `RawImage` at nearest-neighbour scaling on a 3:2 screen area.
`lib/rom_loader.dart` supplies either the bundled ROM or a file from the system
picker, which needs no storage permission, and `lib/save_slot.dart` names the
per-cartridge save file. The header opens `lib/settings_panel.dart`: it shows the
current save file and size, erases it after a confirming second tap (the isolate
clears the core's save device and writes the erased image), and mutes audio
through a control message. Preferences live in `settings.json` beside the saves
and are applied before the first ROM opens.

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
| Core step inside the app isolate | 9.4-10.0 ms/frame |
| RGB555 to RGBA conversion in Dart | 0.75-0.86 ms/frame |
| End-to-end pipeline | about 29 fps (35 ms/frame) |

The core fits inside the 16.7 ms frame budget with headroom, and the Dart
conversion is under a millisecond. The remaining cost is frame delivery:
`decodeImageFromPixels` plus a full-screen repaint on the software renderer. That
is why the shell still uses `RawImage` with nearest-neighbour scaling; moving to
`Texture` would trade Dart work for native plumbing without evidence that the GPU
path is the limit. Re-measure on a physical device before changing it.

## Validation

Run `zig build test --summary all` with Zig 0.17.1. The tests need neither a
frontend nor a BIOS image. Both self-authored Mode 3 fixtures are covered by
headless integration tests, and the CPU tests step instruction bytes through the
guest bus and check registers, flags, and execution state:

| Area | CPU regression coverage |
| --- | --- |
| Interworking | ARM `BX` enters Thumb; Thumb `BX` returns to ARM with word alignment; Thumb `BLX` (an ARMv5T encoding) reports an unsupported instruction. |
| Register shifts | ARM and Thumb `ROR` with counts 0, 32, 33, and 256; check result and carry, and verify overflow is preserved. |
| Arithmetic flags | ARM and Thumb `ADC` and `SBC` across the signed overflow boundary. |
| Unaligned RAM loads | ARM word rotation; ARM and Thumb unsigned rotation and signed-byte fallback for odd-address halfword loads. |

The upstream [mGBA Test Suite](https://github.com/mgba-emu/suite) runs under the
headless harness; `tools/run_suite.ps1` boots a section and reports its score:

| Section | Pass |
| --- | ---: |
| BIOS math | 615/615 |
| I/O read | 130/130 |
| Timer count-up | 534/936 |
| Timer IRQ | 84/90 |
| DMA | 1244/1244 |
| Memory | 1484/1552 |
| Video | 0 failures |
| Shifter | 0 failures |
| Carry | 0 failures |
| Multiply long | 0 failures |
| Misc edge | 6 failures |
| SIO read | 0 failures |
| SIO timing | 2 failures |
| Timing | 777 failures |

The math cases check the exact registers and flags after `ArcTan`, `ArcTan2`,
`Sqrt`, `Div`, and `DivArm`. The memory score has an environmental ceiling: 102
results read the BIOS contents, which needs a real BIOS image, and 44 bake in the
data layout of the suite's build; without those inputs the section cannot reach
full marks. The remaining timer cases differ by a few cycles because fetch and
bus wait states are not modeled.

### Reference comparison

On Windows, run the optional headless comparison from the repository root with
Zig 0.17.1 and the x86-64 [mGBA libretro core](https://buildbot.libretro.com/nightly/windows/x86_64/latest/mgba_libretro.dll.zip):

```powershell
.\tools\compare_frames.ps1 -MgbaDll .zig-cache/mgba/mgba_libretro.dll -SampleFrames 2,4
```

Headless export samples at VBlank entry (line 160), matching when mGBA completes
a visible frame. The core `runFrame` still returns at line 0. With the old export
boundary, each new key mask arrived after the fixture's previous VBlank input
update, so movement appeared one sample later. With no input, a one-frame Right
press, or a two-frame Right press followed by release, samples 2 through 5 match
byte for byte against mGBA `0.11-205-1cf9aba` (DLL SHA-256
`d90365d5d6b779efb1d45957b3de76deaac0472c0adb09a408b263f2687b2a75`). Sample 1
still first differs at (0,5), blue versus forced-blank white: the reference's
BIOS-less video reset starts at VCOUNT 126 while HoshiGBA starts at line 0, so
the first sample begins from different video state. That startup difference is
known but not yet aligned with hardware.

## Known limitations

- No per-cycle interrupt scheduling; interrupts land on instruction boundaries,
  so a few timer cases still miss by a cycle or two.
- The HLE BIOS covers the documented software interrupts, not the boot code or
  the sound driver's playback engine.
- No RTC save type, no EEPROM settle timing, and FLASH busy polling reports ready
  immediately.
- Commercial ROM compatibility is not claimed; the suite and self-authored
  fixtures are the validation surface.
