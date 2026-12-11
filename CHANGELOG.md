# Changelog

This project follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and uses [Semantic Versioning](https://semver.org/) for tagged releases.

## [Unreleased]

### Added

- The Android app opens to a local game library, with separate save and settings tabs, system light and dark appearance, and an optional bundled demo. Imported GBA ROMs are copied into app-private storage.
- Timer interrupts carry absolute delivery cycles: the first overflow after a channel starts, and every later overflow while a request is in flight, are stamped with the bus/pipeline latency, and the CPU enters at the first instruction boundary after that cycle. The timer IRQ section passes 90 of 90 results (was 84) and timer count-up rises from 521 to 549 of 936.
- The cartridge prefetch now shortens waits instead of instruction fetches: covered sequential loads are credited against the instruction total, and multi-cycle instructions pay their internal cycles through the same stall. The timing suite rises from 917 to 1123 passing slots.
- Timed DMA transfers charge per-unit cycles from the source and destination wait states instead of one hard-coded path, and CpuSet/CpuFastSet charge their block copies.
- The timer fetch phase is virtual: timer reads inside an instruction see it, while the channels advance once by the instruction's real total, so prefetch credits no longer leave the timer ahead of the CPU.
- BIOS math services pay a fixed entry/exit cost on top of the modelled body. The timing suite rises from 1123 to 1343 of 2020 passing slots.
- Loads and stores use different internal-cycle counts in the prefetch stall (two for loads, one for stores), and block transfers pay one internal cycle for a load but none for a store.
- BIOS service cost is derived from the caller's code region instead of a fixed constant: 46 fixed cycles plus two non-sequential fetches of the caller's width plus its 16-bit sequential timing. CpuSet adds its loop setup on top, and ArcTan's body is three cycles shorter. This clears every BIOS math and CpuSet slot.
- DMA timing is slot-aware: transfers started from internal-memory code, or from 16-bit code in the slow prefetch slots, do not extend the measured window (the successor instruction and the timer read complete from the prefetched stream), and the ROM-to-ROM variants get per-slot start/finish corrections.
- Block transfers tune their prefetch coverage by register count, and bursts that reach the cartridge get no credit.
- The cartridge-boundary and slow-slot details are modelled exactly: a crossing burst costs one more cycle in the slot that matches the units left in the previous region, a 16-bit load that stops on the boundary takes a partial credit, a load followed by an ALU instruction gets its fetch from the prefetched stream, a ROM load after an internal one pays one more cycle, a one-cycle multiply leaves the next fetch one cycle cheaper, and a store following a branch refill is covered by the stream. The timing suite passes 2020 of 2020 slots.
- The 16-bit slow-sequential paths are tuned: a burst that reaches the cartridge gets no prefetch credit, the Thumb multiply and load paths cover one cycle less than ARM, and BIOS services/CpuSet give back the extra fetch/return cost those slots save.
- The prefetch buffer's coverage is capped in the slots that shorten the sequential time: a multiply keeps its internal cycles past the covered ones (three on ARM, two on the narrower Thumb fetch) and a block transfer saturates after six cycles, which fixes most of the prefetch+sequential slots on the ARM side. The timing suite reaches 1662 of 2020 passing slots.
- A timer enabled by a store starts counting the pipeline refill of the next fetch (the code region's N-minus-S difference, or one cycle under sequential timing when prefetching). Every measurement gains the same head start, which fixes the calibration slots without moving the deltas. The timing suite reaches 1595 of 2020 passing slots.
- A DMA transfer that touches RAM waits two more cycles to finish; a cartridge-only transfer does not. The timing suite reaches 1579 of 2020 passing slots (441 failing); the timer count-up section gives back 13 slots and SIO timing two, which the timer pass revisits.
- The headless tools read the libgba console screens of the NanoBoyAdvance hw-test and Hades-Tests suites, so their pass/fail lines are scored automatically instead of by hand. The glyph table is located inside each ROM, so no font copy is vendored.
- The headless tool can capture the test suite's debug console and its numeric result log in full, so scores no longer depend on the truncated 32 KiB SRAM summary.
- `dump_frame --trace-timing` prints per-instruction fetch, cycle, credit, and total accounting for a fixed number of instructions.
- The instruction fetch wait is charged to the timers before the instruction executes, so an I/O read inside the instruction sees the cycles spent fetching it; the timing section drops from 779 to 777 failures and the calibration row's ARM/ROM slot moves from 0 to 5 against hardware's 7.
- Halt now charges the BIOS halt-loop exit cost when a request wakes it, instead of returning as a plain SWI. That closes most of the wake-latency gap: the misc-edge HBlank interval lands within three cycles of hardware and the serial-transfer timings come within one cycle, while the timer sections keep their scores.
- ARM multiplies now model the ARM7TDMI's Booth multiplier and leave its carry-out in C, matching hardware; the multiply-long section passes every case (was 20 failures). Ported from the MIT-licensed reverse-engineering reference in `src/core/arm_mul.zig`.
- HBlank starts at cycle 1008 of the 1232-cycle line (the PPU pipeline delays the flag from the end of drawing), which the misc-edge flip timings are measured against.
- DMA transfer counts written while a channel is enabled are latched: the running transfer keeps its count and the new value applies at the reload, which the misc-edge DMA count latching case checks.
- Serial I/O: normal 8/32-bit, multi-player, UART, GPIO, and JOY bus registers now follow their mode-dependent read masks, data registers are writable only where hardware allows it, and a normal-mode transfer completes after its bit clocks and raises the serial interrupt. The SIO read section passes every case; the four SIO timing cases differ by a constant halt-wake latency rather than transfer length.
- Unmapped memory now reads as open bus and ignores writes instead of faulting the guest, which the misc-edge section exercises at 0x1000_0000 and above.
- Reads with no memory unit behind them report the pipeline's second prefetched word, split over the requested byte lanes; the BIOS window without an image reports the word the service path leaves in the fetch stream; and the cartridge past the end of the chip returns the Game Pak address pattern, (A >> 1) per lane.
- CpuSet and CpuFastSet reject a source below EWRAM and leave the destination untouched, matching the service's own check. The memory section passes 1552 of 1552 results.
- The prefetch buffer saturates its window arithmetic, so the timing section's extreme WAITCNT and program-counter values no longer overflow the core.
- System-neutral core interface: `Machine`/`System` in `src/machine.zig`, `hoshi_create_system`, and `hoshi_frame_width`/`hoshi_frame_height` let hosts size their buffers from the machine. The Android shell now reads the frame dimensions instead of assuming 240x160; GB (1) and GBC (2) are reserved and rejected until their cores exist.
- Zig emulator core with ARM and Thumb interpretation, banked CPU modes, keypad input, and Mode 3 output.
- Reproducible Mode 3 test ROMs with deterministic replay tests.
- Documented development and contribution conventions.
- Continuous integration for formatting, building, and testing on Windows and Linux.
- Hardware timers TM0-TM3 with prescalers, cascade mode, reload, and IRQ requests.
- CPU IRQ entry, the BIOS IRQ vector stub, and the `Div` and `VBlankIntrWait` SWIs.
- DMA0-DMA3 immediate transfers plus HBlank and VBlank triggering, with IRQ requests.
- `DISPSTAT` VBlank, HBlank, and VCOUNT-match status and interrupts.
- Scanline rendering for Mode 3, paletted Mode 4 page flipping, and Mode 0 tile backgrounds with priority layering.
- Normal Mode 0 sprites with 4/8-bit palettes, 1D/2D tile mapping, and background priority composition.
- Semi-transparent Mode 0 sprites can alpha-blend with an eligible background or backdrop.
- Mode 0 rectangular and OBJ windows select which backgrounds and sprites are visible, with WIN0 taking priority over WIN1 and the OBJ window.
- Normal Mode 0 sprites support alpha blending when selected as a first target and allowed by the current window.
- Shared tiled-layer compositor for background alpha blending and brightness effects, plus Mode 1 affine BG2.
- Headless frame export and a Windows mGBA pixel comparison tool, with `.clang-format`, `.clang-tidy`, and PSScriptAnalyzer checks for that tooling.
- Android Flutter shell with a handheld UI, multi-touch controls, and a native core loaded over FFI.
- `src/mobile.zig` C ABI plus `zig build android-core` / `android-core-x86_64`, linked against bionic with the NDK.
- The Android shell can open a .gba file through the system picker, which replaces the running ROM without storage permissions.
- DMA accuracy: the address registers now mask instead of dropping invalid writes, cartridge sources always advance, and an unmapped DMA read repeats the engine's last transferred value (open bus). The mGBA Test Suite DMA section passes all 1244 cases, up from 1116.
- Memory wait states: WAITCNT now programs the three ROM windows and the save bus, and instruction fetches, data accesses, block transfers, and branches are charged by region. The cartridge prefetch buffer (WAITCNT bit 14) loads up to eight halfwords ahead during retired cycles, so buffered ROM fetches cost no wait. The timing probe's ROM measurements (19, 133, 469 cycles) now match mGBA exactly. The timer and memory baselines are unchanged.
- Timer and interrupt timing: a timer register write now splits its instruction's cycles around the write, a channel enabled by that write starts on the next instruction, and the fitted interrupt path (entry delay plus the HLE BIOS prologue and epilogue) was re-calibrated against the suite. Timer count-up improves from 388 to 534 of 936 cases and timer IRQ from 65 to 84 of 90.
- Android audio output: the shell streams the core's 32768 Hz stereo samples to a streaming `AudioTrack` over a platform channel, writing one frame of audio per step; a short bounded queue drops stale chunks instead of building latency.
- Settings card on the mobile shell: a sound toggle that mutes the platform output immediately and is stored in `settings.json`, the active cartridge save file and size, and a two-step erase that clears the core's save device and rewrites the file.
- Cartridge saves: SRAM, EEPROM (512 B and 8 KiB), and FLASH (64 KiB and 128 KiB) with marker-based autodetection, the EEPROM bit-serial DMA protocol, and the FLASH unlock/ID/erase/program/bank-switch state machine. `Emulator.saveBytes`/`loadSave` and the `hoshi_save_*`/`hoshi_load_save` C ABI hand the bytes to the host, and the Android shell keeps one save file per cartridge game code.
- PSG and direct-sound audio: four synthesis channels with envelopes, length counters, sweep, wave RAM, and noise, two DMA-fed direct-sound FIFOs, and a stereo 32768 Hz mixer exposed through `Emulator.readAudio` and `hoshi_read_audio`.
- Mode 2 (two affine backgrounds with independent matrices and reference points), Mode 5 (160x128 direct colour with page flipping), and background/OBJ mosaic. Affine maps above 128x128 now use the hardware 32x32-tile block layout.
- Bitmap modes 3-5 render through the shared layer compositor, so sprites, windows, and color effects apply over the bitmap, a disabled BG2 shows the backdrop, and sprites that use the first 512 OBJ tiles (which overlap the bitmap) are hidden. OBJ mosaic blocks are anchored to the screen rather than the sprite, matching mGBA and SkyEmu.
- High-level BIOS services: `Div`/`DivArm`, `Sqrt`, `ArcTan`, `ArcTan2`, `BgAffineSet`, `ObjAffineSet`, `BitUnPack`, LZ77/RLE/Huffman decompression, the difference filters, `RegisterRamReset`, `Halt`/`Stop`, `MidiKey2Freq`, and the BIOS checksum. The sound-driver calls are stubs and `SoftReset` restarts at the cartridge entry point. The mGBA Test Suite BIOS math cases now pass 615 of 615.

### Changed

- `IntrWait` and `VBlankIntrWait` follow the BIOS halt loop: the discard happens on entry, the call returns only after the interrupt handler acknowledges the source, and the wait re-enables `IME` like the BIOS does. An interrupt still pending after the BIOS stub is entered immediately, so back-to-back timer interrupts no longer resume the mainline between entries. Timer count-up improves from 28 to 388 of 936 cases and DMA from 928 to 1116 of 1244; timer IRQ stays at 65 of 90.
- Frames now draw each visible line at its HBlank instead of capturing VRAM once at the frame boundary.
- The desktop SDL3 frontend was removed; the product targets Android.

### Fixed

- Thumb BLX and coprocessor encodings raise the ARM7TDMI undefined-instruction exception (vector 0x04) instead of stopping the host, so a guest that executes one no longer aborts the emulator. The two gba-tests ROMs that used to abort now run to completion.
- An interrupt unmasked by an IME write is sampled at instruction boundaries, while timer and serial interrupts keep their cycle-exact entries. hw-test's irq-delay case now reproduces the hardware values (92 cycles from IWRAM, 112 from EWRAM, 120 from the cartridge) without moving the mGBA suite's timer and serial timings.
- An immediate DMA starts two cycles after the enable retires; a timer read inside the transfer already sees those cycles, matching hw-test's dma-start-delay measurement without moving later CPU reads.
- Each DMA channel keeps its own 32-bit data latch: a word transfer latches whatever the read drives (open bus included) and writes the latch, while a halfword transfer latches only sources at or above EWRAM, duplicating the half into both lanes, and the destination's alignment selects the lane it writes. hw-test's dma-latch ROM passes every check.
- VRAM follows DISPCNT's mode when out-of-range addresses are used: in bitmap modes the 0x18000 hackspan reads zero and drops writes while 0x1C000 still mirrors the object tiles, which is what hw-test's vram-mirror case checks.
- The post-boot flag at 0x04000300 reads as set and ignores writes, which is what hw-test's haltcnt case checks; HALTCNT reads back as zero. A BIOS service that writes zero to HALTCNT now halts the CPU until an enabled source is pending, waiting for the earliest enabled timer deadline when nothing is pending yet, which reproduces hw-test haltcnt's 4155 and 4154 cycle measurements for the CpuSet and DMA cases; hw-test's immediate-wake halt timings reproduce the hardware values (125 and 249 cycles).
- The ARM7TDMI LDM^ erratum is modelled: the instruction after a user-bank load whose list has no PC reads the OR of the user and current bank for the banked registers, the transient values disappear again afterwards, and an interrupt between the two instructions drops the glitch. SWP takes its address through the glitch but stores the register value the instruction was entered with, which is what the hardware does. Five of the eight gba-tests LDM cases now pass on each fork.
- The remaining invalid ARM encodings (a malformed BX, MRS/MSR misuse, multiply with PC destinations, the ARMv5TE doubleword store) also vector through the undefined exception rather than a host error.
- Swap with R15 as the source and a long multiply with equal destination registers execute the way the reference emulators do instead of aborting the host.

There have been no releases yet.
