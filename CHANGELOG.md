# Changelog

All notable changes are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and tagged releases
use [Semantic Versioning](https://semver.org/).

## [Unreleased]

First release to be tagged `0.1.0`.

### Added

- Android handheld shell: local game library, ROM import through the system
  file picker, touch gamepad, save list, settings tab, and system light/dark
  appearance. A self-authored demo cartridge ships with the app.
- Core: ARM7TDMI interpreter for ARM and Thumb, banked CPU modes, exceptions,
  interworking, and the hardware alignment and shifter edge cases. The host
  passes keypad bits in KEYINPUT order.
- Memory map: EWRAM, IWRAM, palette, VRAM, OAM, I/O, and cartridge, with
  WAITCNT-programmed ROM and save-bus wait states, a cartridge prefetch buffer,
  and open-bus behaviour for unmapped and write-only locations.
- Video: scanline renderer for modes 0-5, text and affine backgrounds, bitmap
  modes, sprites with 1D/2D mapping and rotation/scaling, priority composition,
  alpha blending and brightness effects, WIN0/WIN1/OBJ windows, and mosaic.
  Display state is latched per scanline.
- Audio: four PSG channels with envelope, length, sweep, wave RAM, and noise;
  two DMA-fed direct-sound FIFOs; a 32768 Hz stereo mixer exposed to hosts.
- DMA: four channels with immediate, HBlank, and VBlank starts, address
  control, per-channel data latches, and the bit-serial EEPROM protocol.
- Timers: TM0-TM3 with prescalers, cascade, reload, and interrupt requests.
- Serial I/O: normal 8/32-bit, multi-player, UART, GPIO, and JOY bus register
  behaviour, with normal-mode transfer completion and interrupts.
- Saves: SRAM, EEPROM (512 B and 8 KiB), and FLASH (64 KiB and 128 KiB), chosen
  by cartridge markers, plus the host save API and one save file per game code.
- High-level BIOS: `Div`/`DivArm`, `Sqrt`, `ArcTan`, `ArcTan2`,
  `BgAffineSet`, `ObjAffineSet`, `CpuSet`/`CpuFastSet`, `BitUnPack`,
  LZ77/RLE/Huffman decompression, the difference filters,
  `RegisterRamReset`, `Halt`/`Stop`, `MidiKey2Freq`, the checksum call, and
  `IntrWait`/`VBlankIntrWait` following the BIOS halt loop. The sound-driver
  calls are stubs and `SoftReset` restarts at the cartridge entry point.
- System-neutral core interface (`Machine`/`System`, `hoshi_create_system`,
  `hoshi_frame_width`, `hoshi_frame_height`) so hosts size their buffers from
  the machine. GB and GBC tags are reserved and rejected until those cores exist.
- Cheat codes: GameShark (8/16/32-bit writes, ROM patches, if-equal and
  if-equal-block conditions, the GameShark button), CodeBreaker (OR, AND, and
  add assigns, writes, and its comparison conditions), and Pro Action Replay v3
  (assign/indirect/add at three widths, comparisons and blocks, I/O writes, ROM
  patches, the button, and fill) evaluated when the guest reaches the hook
  address the list names. Hosts supply decrypted lists; nothing is applied
  unless one is loaded.
- Headless tooling: frame export, save dumps, and full test-suite console and
  numeric logs, plus PC, timer, serial, and per-instruction timing traces.
- Android audio output over a streaming `AudioTrack`, and a settings card with
  the sound toggle, the active save file, and a two-step erase.
- Continuous integration for formatting, linting, building, and testing on
  Windows and Linux, and for the Android shell.

### Changed

- Frames draw each visible line at its HBlank instead of capturing VRAM once at
  the frame boundary.
- The desktop SDL3 frontend was removed; the product targets Android.

### Fixed

- Thumb BLX, coprocessor encodings, malformed BX, MRS/MSR misuse, multiplies
  with PC destinations, and the ARMv5TE doubleword store raise the
  undefined-instruction exception instead of stopping the host.
- The ARM7TDMI `LDM^` erratum is modelled: the instruction after a user-bank
  load whose list has no PC reads the OR of the user and current bank for the
  banked registers, and an interrupt between the two drops the glitch.
- Swap with R15 as the source and a long multiply with equal destination
  registers execute the way the reference emulators do instead of aborting.
- Cartridge and interrupt timing was reworked and re-calibrated: timed DMA and
  `CpuSet` block copies are charged from the source and destination wait states,
  timer and serial interrupts carry absolute delivery cycles, and the
  `Halt`-wake and IRQ entry paths follow the BIOS stub.
- Unmapped memory reads as open bus and ignores writes instead of faulting the
  guest; reads with no memory unit behind them report the pipeline's second
  prefetched word.
- `CpuSet` and `CpuFastSet` reject a source below EWRAM and leave the
  destination untouched.
- DMA counts written while a channel runs are latched and applied at the reload;
  `DMA3` keeps its reserved control bit and invalid address writes mask instead
  of dropping.
- An interrupt raised after the guest clears the old `IF` bit, or while another
  is in flight, is no longer lost; `REG_IF` is acknowledged when the BIOS stub
  returns.
- A DMA word transfer from the BIOS window repeats the value that channel
  latched last instead of the shared bus value; `hw-test` `dma/latch` and the
  first two Hades latch cases agree.
- A `/1` timer enabled with its counter already at `0xFFFF` overflows in the
  enable cycle, before the reload value is loaded, so it clocks the cascade and
  raises its interrupt the way hardware does. `hw-test`'s
  `timer/tick-before-reload` passes.
- The post-boot flag at `0x04000300` reads as set and ignores writes; `HALTCNT`
  reads back as zero.
- VRAM follows DISPCNT's mode for out-of-range addresses, and the bitmap modes
  hide sprites that use the overlapping first 512 OBJ tiles.
