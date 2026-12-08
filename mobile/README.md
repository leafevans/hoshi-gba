# HoshiGBA mobile shell

Flutter frontend for the Zig emulator core. Android only for now; the app runs a
built-in self-authored ROM so the core, the touch controls, and the pixel path can
be exercised without any ROM import UI yet.

## Layout

| Path | Responsibility |
| --- | --- |
| `lib/main.dart` | Application entry point. |
| `lib/handheld.dart` | Handheld screen: pixel display, touch controls, lifecycle handling, frame pacing. |
| `lib/emulator_worker.dart` | Background isolate that loads `libhoshi_mobile.so` through FFI and emits frames as RGBA. |

The Zig side lives in the repository root; see [`src/mobile.zig`](../src/mobile.zig)
for the C ABI and [`docs/architecture.md`](../docs/architecture.md) for the
mobile design notes.

## Build

The Android build compiles the Zig core itself: `android/app/build.gradle.kts`
runs `zig build android-core` and `zig build android-core-x86_64`, and packages
both `arm64-v8a` and `x86_64` libraries. A local Android SDK with the Flutter
NDK version, the Zig toolchain, and `flutter pub get` are required.

```sh
flutter build apk --debug
flutter build apk --debug --target-platform android-x64   # emulator
```

The NDK path comes from Gradle's `android.ndkDirectory`, so the standalone Zig
step needs it passed explicitly: `zig build android-core -Dandroid-ndk=<ndk root>`.

On networks where `download.flutter.io` is unreachable, set
`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` before building.

## Test

```sh
flutter analyze
flutter test
```

Widget tests inject their own ROM loader, so they do not need the native library.
