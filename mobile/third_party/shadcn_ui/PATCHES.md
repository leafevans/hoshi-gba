# shadcn_ui 0.57.0, vendored for HarmonyOS

Upstream: https://github.com/nank1ro/flutter-shadcn-ui (MIT), version 0.57.0.

## Why

The HarmonyOS Flutter fork (`flutter-oh-3.50.0`) adds `TargetPlatform.ohos` to
the `TargetPlatform` enum. Two exhaustive switches in shadcn_ui 0.57.0 do not
handle it and fail to compile:

- `lib/src/app.dart`: the `ShadApp` platform switch
- `lib/src/components/input.dart`: the keyboard type switches

## Patch

Both files add `case TargetPlatform.ohos:` branches next to the Android ones.
Only `lib/`, `pubspec.yaml`, `LICENSE` and `README.md` are vendored (2 MB);
examples, tests and skills are pruned.

## Updating

1. Copy the new upstream version into this directory (keep the patches above).
2. `flutter pub get` and run the app on Android and HarmonyOS.
3. Update the version in `pubspec.yaml` and this file.

Remove the override once upstream handles `TargetPlatform.ohos`.
