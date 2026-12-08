# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part of
`zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM replay: runs a ROM for a key sequence and writes the final 240x160 RGB555 frame. Built by `zig build frame-dump`. |
| `compare_frames.ps1` | Windows: replays the same sequence through HoshiGBA and the mGBA libretro core, then diffs the frames pixel by pixel. |
| `mgba_frame.c` | The libretro frontend that `compare_frames.ps1` builds. Loads a core, feeds key masks, writes one RGB555 frame. |

## Compatibility probe

Build with `zig build frame-dump`, then run:

```powershell
.\zig-out\bin\hoshi_dump_frame.exe --probe path\to\suite.gba 120
```

The probe sends no input and stops at the requested VBlank sample or at the
first guest fault. Faults exit nonzero and report the frame number, guest PC,
and instruction when available. Reaching the frame limit only proves that no
fault was reported; it does not show that the ROM reached its menu or passed a
suite case. For an upstream ROM, build `suite.gba` from the
[mGBA Test Suite](https://github.com/mgba-emu/suite) with devkitARM and libgba.

### Upstream startup baseline

Rebuild the ROM outside the repository; it is not committed. Cloning the suite
and running `make` inside the `devkitpro/devkitarm` image is the recipe used
below (the current image yields SHA-256
`8cf68cd31c5468a70aca8a1c5b63dc372fe755c40b446cf6aa6d0fc6e3a1f035`, and the
suite results are the same as with the earlier `20260610` image).
The initial startup faults were an unmapped RCNT write at `0x08002924`
(Thumb `0x801a`) and an unmapped SRAM write at `0x08022b08` (Thumb
`0x6019`). With RCNT, volatile SRAM, word reads of IME, and absent debug-port
handling in place, the same ROM runs 120 VBlank samples without a guest
fault. A headless frame dump at sample 12 shows the suite menu.

Measured suite results, driven through the menu with 20 idle frames, one Down
press per suite, A to start, then 300 idle frames:

| Suite | Result |
| --- | --- |
| Timer count-up | 28/936 pass |
| Timer IRQ | 65/90 pass |
| DMA | 898/1244 pass |
| I/O read | 27/130 pass |
| Memory | 1079/1552 pass |

These runs drove five core fixes: SWI `0x04` (`IntrWait`) was missing, so the
timer and DMA suites aborted before reporting; a timer enabled by an instruction
counted that instruction's cycles, overflowing before the guest could finish
configuring it; the BIOS handler never acknowledged `REG_IF`, so a handler that
did not write it re-entered forever; writes to ROM or the BIOS area faulted
instead of being ignored; and an interrupt was taken on the same boundary that a
peripheral raised it, so a handler could preempt the instructions that were meant
to observe the flag. Running the memory suite then exposed four more gaps:
`VBlankIntrWait` only woke on the BIOS flag instead of a raised request (so it
hung with interrupts masked), `CpuSet`/`CpuFastSet` were unimplemented, ROM
mirroring past the image end faulted, and byte writes to the unused VRAM span in
bitmap modes faulted. The remaining failures are timer accuracy and the parts of
I/O that are still unimplemented, not startup.

C sources follow [`.clang-format`](../.clang-format) and the check set in
[`.clang-tidy`](../.clang-tidy); PowerShell follows the PSScriptAnalyzer formatter.
See [CONTRIBUTING.md](../CONTRIBUTING.md#tools-and-reference-checks) for the exact
commands, and the [timing baseline](../docs/architecture.md#timing-baseline) for
what the comparisons currently show.
