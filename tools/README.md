# Host tooling

Development helpers only. Nothing here ships in the Android app or runs as part of
`zig build test`.

| File | Purpose |
| --- | --- |
| `dump_frame.zig` | Headless ROM replay: runs a ROM for a key sequence and writes the final 240x160 RGB555 frame. Built by `zig build frame-dump`. |
| `compare_frames.ps1` | Windows: replays the same sequence through HoshiGBA and the mGBA libretro core, then diffs the frames pixel by pixel. |
| `mgba_frame.c` | The libretro frontend that `compare_frames.ps1` builds. Loads a core, feeds key masks, writes one RGB555 frame. |

C sources follow [`.clang-format`](../.clang-format) and the check set in
[`.clang-tidy`](../.clang-tidy); PowerShell follows the PSScriptAnalyzer formatter.
See [CONTRIBUTING.md](../CONTRIBUTING.md#tools-and-reference-checks) for the exact
commands, and the [timing baseline](../docs/architecture.md#timing-baseline) for
what the comparisons currently show.
