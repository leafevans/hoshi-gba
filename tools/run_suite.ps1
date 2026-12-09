# Copyright (c) 2026 LeafEvans
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Runs one mGBA Test Suite section and reports how many cases pass.
#
# The suite ROM is not vendored: place it wherever -Rom points (the default is
# the development cache). Build the headless core first with "zig build
# frame-dump".
param(
    [int]$Suite = 3,
    [int]$Frames = 320,
    [string]$Rom = ".zig-cache/suite/suite.gba",
    [string]$Log = ".zig-cache/suite/score.bin",
    [string]$Core = "zig-out/bin/hoshi_dump_frame.exe"
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Core)) { throw "missing $Core; run: zig build frame-dump" }
if (-not (Test-Path $Rom)) { throw "missing suite ROM at $Rom; pass -Rom <path>" }

# Case counts per section, for a pass/total line. Sections not listed fall back
# to the failure count only.
$totals = @{ 0 = 1552; 1 = 130; 3 = 936; 4 = 90; 8 = 615; 9 = 1244 }

# The menu needs a few idle frames, then one menu step per suite index, then
# START to confirm; the remaining frames let the section run.
$keys = New-Object System.Collections.Generic.List[string]
for ($i = 0; $i -lt 20; $i++) { $keys.Add('0') }
for ($i = 0; $i -lt $Suite; $i++) {
    $keys.Add('128'); $keys.Add('0'); $keys.Add('0')
}
$keys.Add('1'); $keys.Add('0'); $keys.Add('0')
for ($i = 0; $i -lt $Frames; $i++) { $keys.Add('0') }

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Log) | Out-Null
& $Core --sram $Rom $Log @keys

# The suite writes its results to the save log as ASCII; it caps the log at
# 32 KiB, so a run with many failures reports a saturated count.
$text = [System.IO.File]::ReadAllText($Log)
$fails = ([regex]::Matches($text, 'FAIL')).Count
if ($totals.ContainsKey($Suite)) {
    $total = $totals[$Suite]
    "suite {0}: {1}/{2} pass ({3} fail)" -f $Suite, ($total - $fails), $total, $fails
} else {
    "suite {0}: {1} fail" -f $Suite, $fails
}
