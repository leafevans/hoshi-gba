# Copyright (c) 2026 LeafEvans
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Compares HoshiGBA's headless frame output with the mGBA libretro core.
# The pinned reference version and the expected results are in docs/architecture.md.
param(
    [Parameter(Mandatory)] [string]$MgbaDll,
    [string]$Rom = 'tests/fixtures/mode0_obj.gba',
    [uint16[]]$Keys = @(0, 0, 16, 0),
    [int[]]$SampleFrames = @()
)

$ErrorActionPreference = 'Stop'

$screenWidth = 240
$screenHeight = 160
$pixelCount = $screenWidth * $screenHeight
$frameBytes = $pixelCount * 2
$maxKeyMask = 1023
$hoshiFrame = '.zig-cache/hoshi.rgb'
$mgbaFrame = '.zig-cache/mgba.rgb'

if (!$Keys.Count -or ($Keys | Where-Object { $_ -gt $maxKeyMask }))
{
    throw "Expected at least one key mask within 0..$maxKeyMask."
}
if (!$SampleFrames.Count)
{
    $SampleFrames = @($Keys.Count)
}
if ($SampleFrames | Where-Object { $_ -lt 1 -or $_ -gt $Keys.Count })
{
    throw 'Sample frame must be within the input sequence.'
}

zig build frame-dump
if ($LASTEXITCODE)
{
    exit $LASTEXITCODE
}

zig cc -std=c11 -Wall -Wextra -Wpedantic tools/mgba_frame.c -o .zig-cache/mgba_frame.exe
if ($LASTEXITCODE)
{
    exit $LASTEXITCODE
}

foreach ($frame in $SampleFrames)
{
    $sequence = $Keys[0..($frame - 1)]

    .\zig-out\bin\hoshi_dump_frame.exe $Rom $hoshiFrame @sequence
    if ($LASTEXITCODE)
    {
        exit $LASTEXITCODE
    }

    .\.zig-cache\mgba_frame.exe $MgbaDll $Rom $mgbaFrame @sequence
    if ($LASTEXITCODE)
    {
        exit $LASTEXITCODE
    }

    $actualBytes = [IO.File]::ReadAllBytes((Resolve-Path $hoshiFrame))
    $expectedBytes = [IO.File]::ReadAllBytes((Resolve-Path $mgbaFrame))
    if ($actualBytes.Length -ne $frameBytes -or $expectedBytes.Length -ne $frameBytes)
    {
        throw 'Invalid frame size.'
    }
    if ((Get-FileHash $hoshiFrame).Hash -eq (Get-FileHash $mgbaFrame).Hash)
    {
        continue
    }

    for ($i = 0; $i -lt $pixelCount; $i++)
    {
        $actual = [BitConverter]::ToUInt16($actualBytes, 2 * $i)
        $expected = [BitConverter]::ToUInt16($expectedBytes, 2 * $i)
        if ($actual -ne $expected)
        {
            $x = $i % $screenWidth
            $y = [Math]::Floor($i / $screenWidth)
            throw ('Frame {0}, pixel ({1},{2}): HoshiGBA 0x{3:X4}, mGBA 0x{4:X4}' -f $frame, $x, $y, $actual, $expected)
        }
    }
}

"All $($SampleFrames.Count) sampled frames match."
