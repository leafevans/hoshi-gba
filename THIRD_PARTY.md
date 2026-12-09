# Third-party notices

HoshiGBA is licensed under the [Mozilla Public License 2.0](LICENSE). This file
records the external projects whose code or behaviour it builds on.

## Code included in this repository

- **multiplication-algorithm** (https://github.com/zaydlang/multiplication-algorithm),
  Copyright (c) 2024 zaydlang, MIT. Ported to Zig as `src/core/arm_mul.zig`
  (the ARM7TDMI Booth multiplier and its carry-flag behaviour). The MIT notice
  applies to that port in addition to the project license.

## Behavioural references

The emulator's hardware behaviour is cross-checked against, and in places
modelled after, the following projects. No source code from them is copied
unless noted above.

- **mGBA** (https://github.com/mgba-emu/mgba), Mozilla Public License 2.0.
  Reference for the GBA memory map, WAITCNT wait-state tables, prefetch
  behaviour, DMA/timer/interrupt semantics, and the planned pipeline model.
- **mGBA Test Suite** (https://github.com/mgba-emu/suite), MIT. The ROM used
  for the suite baselines is built outside this repository and is not
  committed.
- **SkyEmu** (https://github.com/skylersaleh/SkyEmu), MIT. Reference for the
  planned Game Boy / Game Boy Color core.
- **SameBoy** (https://github.com/LIJI32/SameBoy), Expat license. Accuracy
  reference for the planned Game Boy / Game Boy Color core.
- **mooneye-test-suite** (https://github.com/Gekkio/mooneye-test-suite), MIT,
  and **gb-test-roms** (Blargg's test ROMs). Validation ROMs for the planned
  Game Boy core; not committed.

Reference checkouts live outside the repository and are not redistributed.
