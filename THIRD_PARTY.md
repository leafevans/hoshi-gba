# Third-party notices

HoshiGBA is licensed under [MPL-2.0](LICENSE). This file lists third-party
material included in the repository.

## Included code

- **multiplication-algorithm**, Copyright (c) 2024 zaydlang, MIT. Ported to Zig
  as `src/core/arm_mul.zig` (the ARM7TDMI Booth multiplier and its carry flag).
  The MIT notice applies to that file in addition to the project license.
- **shadcn_ui** 0.57.0, Copyright (c) 2023 Alexandru Mariuti, MIT. The files in
  `mobile/tool/ohos-patch/` are copies of the package's `app.dart` and
  `input.dart` with HarmonyOS `TargetPlatform.ohos` cases added; they are
  overlaid onto a pub-cache copy by `mobile/tool/apply_ohos_patch.ps1` and are
  not linked into the standard Flutter build.

## Test material

The public test-suite ROMs are downloaded by the operator from their upstream
projects and are not distributed here. The BIOS image is never distributed. The
ROMs under `tests/` are authored for this project; see
[tests/fixtures/README.md](tests/fixtures/README.md).
