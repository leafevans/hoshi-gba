# Copyright (c) 2026 LeafEvans
# SPDX-License-Identifier: MPL-2.0
#
# Prepare a HarmonyOS build: copy shadcn_ui from the pub cache, overlay the two
# files that add TargetPlatform.ohos, and write the local dependency override.
# The standard Flutter SDK does not define TargetPlatform.ohos, so this copy is
# never committed and CI resolves the pristine package from pub.dev.
param([string]$Version = "0.57.0")

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$cache = Join-Path $env:LOCALAPPDATA "Pub/Cache/hosted/pub.dev/shadcn_ui-$Version"
if (-not (Test-Path $cache)) { throw "shadcn_ui $Version not in the pub cache; run flutter pub get first" }

$copy = Join-Path $root ".dart_tool/shadcn_ui_ohos"
Remove-Item -Recurse -Force $copy -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $copy | Out-Null
Copy-Item (Join-Path $cache "lib") -Destination $copy -Recurse
Copy-Item (Join-Path $cache "fonts") -Destination $copy -Recurse
Copy-Item (Join-Path $cache "pubspec.yaml"),(Join-Path $cache "LICENSE") -Destination $copy

$patchDir = Join-Path $PSScriptRoot "ohos-patch"
Copy-Item (Join-Path $patchDir "app.dart") (Join-Path $copy "lib/src/app.dart") -Force
Copy-Item (Join-Path $patchDir "input.dart") (Join-Path $copy "lib/src/components/input.dart") -Force

@("dependency_overrides:","  shadcn_ui:","    path: .dart_tool/shadcn_ui_ohos") |
  Set-Content (Join-Path $root "pubspec_overrides.yaml")
Write-Host "HarmonyOS shadcn_ui ready (override -> .dart_tool/shadcn_ui_ohos)"
