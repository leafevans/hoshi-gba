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
    [ValidateRange(0, 13)][int]$Suite = 3,
    [ValidateRange(0, 10000)][int]$Frames = 320,
    [string]$Rom = ".zig-cache/suite/suite.gba",
    [string]$Log = ".zig-cache/suite/score.bin",
    [string]$Core = "zig-out/bin/hoshi_dump_frame.exe"
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Core))
{ throw "missing $Core; run: zig build frame-dump"
}
if (-not (Test-Path $Rom))
{ throw "missing suite ROM at $Rom; pass -Rom <path>"
}

# Scored results for the baseline ROM; video requires frame comparison.
$totals = @(1552, 130, 2020, 936, 90, 140, 93, 72, 615, 1244, 90, 4, 12)

# The menu needs a few idle frames, then one menu step per suite index, then
# START to confirm; the remaining frames let the section run.
$keys = New-Object System.Collections.Generic.List[string]
for ($i = 0; $i -lt 20; $i++)
{ $keys.Add('0')
}
for ($i = 0; $i -lt $Suite; $i++)
{
    $keys.Add('128'); $keys.Add('0'); $keys.Add('0')
}
$keys.Add('1'); $keys.Add('0'); $keys.Add('0')
for ($i = 0; $i -lt $Frames; $i++)
{ $keys.Add('0')
}

$console = "$Log.console"
$parent = Split-Path -Parent $Log
if ($parent)
{ New-Item -ItemType Directory -Force -Path $parent | Out-Null
}
& $Core --sram-debug $Rom $Log $console @keys
if ($LASTEXITCODE -ne 0)
{ throw "headless core exited with code $LASTEXITCODE"
}

if ($Suite -eq 13)
{
    'suite 13: not scored; verify captured frames separately'
    return
}

$text = Get-Content -LiteralPath $console -Raw
$passes = [regex]::Matches($text, '(?m)^PASS:').Count
$fails = [regex]::Matches($text, '(?m)^FAIL:').Count
$total = $totals[$Suite]
if ($passes + $fails -ne $total)
{
    throw ('suite {0}: expected {1} results, captured {2}; check ROM revision and frame budget' -f $Suite, $total, ($passes + $fails))
}
'suite {0}: {1}/{2} pass ({3} fail)' -f $Suite, $passes, $total, $fails
