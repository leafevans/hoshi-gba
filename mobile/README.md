# HoshiGBA mobile shell

Flutter frontend for the Zig emulator core, Android only for now. The app opens
to a local library. Import `.gba` files with the Android picker or launch the
bundled demo cartridge from the library. The save tab lists local cartridge
saves, and the library follows the system light or dark appearance.

## Layout

| Path | Responsibility |
| --- | --- |
| `lib/main.dart` | Application entry point and light/dark theme. |
| `lib/home_shell.dart` | Library shell: game library, save list, and settings tabs. |
| `lib/library_chrome.dart` | Frosted top and bottom bars and the icon navigation. |
| `lib/game_library.dart` | ROM import into app storage, cartridge titles, and save listing. |
| `lib/handheld.dart` | Screen composition: header, pixel display, gamepad, lifecycle. |
| `lib/controls.dart` | Touch gamepad: per-finger tracking, key masks, `PadKey` bits. |
| `lib/emulator_session.dart` | Emulator isolate lifecycle: open, step, close. |
| `lib/emulator_worker.dart` | The isolate itself: FFI calls into `libhoshi_mobile.so`. |
| `lib/save_slot.dart` | Save file location: the app files directory from the platform channel, and the per-cartridge file name. |
| `lib/audio_sink.dart` | Streams the core's 32768 Hz stereo samples to the platform audio channel. |
| `lib/rom_loader.dart` | Bundled ROM plus the system file picker. |
| `lib/app_settings.dart` | Preferences persisted next to the saves (`settings.json`). |
| `lib/settings_panel.dart` | Settings card: sound toggle, cartridge save, and erase. |

The Zig side lives in the repository root; see [`src/mobile.zig`](../src/mobile.zig)
for the C ABI and [`docs/architecture.md`](../docs/architecture.md) for the
mobile design notes.

## Build and install

Install Flutter, the [required Zig version](../README.md#quick-start), and the
Android SDK with the NDK version selected by Flutter. From the repository root:

```sh
cd mobile
flutter pub get
flutter build apk --debug --target-platform android-x64  # x86_64 emulator
flutter build apk --debug                               # arm64-v8a and x86_64
flutter install
```

Choose one APK build command for your target. [Gradle](android/app/build.gradle.kts)
builds the Zig libraries automatically. If `download.flutter.io` is unreachable,
set `FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` before building.

Gradle's Kotlin daemon can stall when a sandbox blocks its sockets or named pipes;
forcing in-process compilation avoids it and still finishes in a few minutes:

```sh
flutter build apk --debug --target-platform android-x64 --android-project-arg=-Pkotlin.compiler.execution.strategy=in-process
```

### Build the native library without Flutter

Run from the repository root with Zig and an Android NDK. Replace `/path/to/ndk`
with the NDK root; the app build gets it from Gradle's `android.ndkDirectory`.

```sh
zig build android-core        -Doptimize=ReleaseSafe -Dandroid-ndk="/path/to/ndk"
zig build android-core-x86_64 -Doptimize=ReleaseSafe -Dandroid-ndk="/path/to/ndk"
```

### Device check

Run on the Android 16 x86_64 emulator with SwiftShader and a debug build:

- The app starts, shows the bundled ROM, and opens a pushed `.gba` through the
  picker; holding the on-screen Right button moves the guest block, so touch
  input reaches the core.
- The audio channel opens a 32768 Hz stereo `AudioTrack` and is fed every frame.
  Audio underruns and restarts about once a second in this emulator run.
- The save file appears in the app files directory (`save-<game code>.sav`,
  32 KiB for the SRAM fixture).
- The settings card shows the stored save and its size; the sound toggle takes
  the 32768 Hz track from active to inactive and back without a restart, and
  "Erase save" (two taps) zeroes the file. `settings.json` keeps the choice
  across a force-stop.

## Settings and saves

The header's Settings button opens an inline card. The sound toggle mutes the
platform audio immediately and is stored in `settings.json` in the app files
directory, so the choice survives a restart. The card also names the current
cartridge save file and its size; "Erase save" asks for a second tap, then
clears the core's save device and writes the erased image to the file.

## Test

```sh
flutter analyze
flutter test
```

Widget tests inject their own ROM sources, so they need neither the native library
nor the file picker. Audio and save persistence go through platform channels, and a
missing handler just disables that feature.

## HarmonyOS build

The HarmonyOS Flutter fork adds `TargetPlatform.ohos`; `shadcn_ui 0.57.0` has
two exhaustive switches that miss it and fail to compile. The standard Flutter
SDK does not define that enum, so the patched copy must never be committed
(CI would fail).

Before building with the HarmonyOS SDK:

```powershell
flutter pub get
powershell -ExecutionPolicy Bypass -File tool/apply_ohos_patch.ps1
flutter build apk --debug
```

The script copies the package from the pub cache into `.dart_tool/shadcn_ui_ohos`,
overlays the two patched files from `tool/ohos-patch/` (see the diff there: only
`case TargetPlatform.ohos:` branches), and writes the gitignored
`pubspec_overrides.yaml`. Plain Flutter builds and CI ignore all of this and use
the pristine package from pub.dev.
