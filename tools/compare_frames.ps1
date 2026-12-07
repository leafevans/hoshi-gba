param(
    [Parameter(Mandatory)] [string]$MgbaDll,
    [string]$Rom = 'tests/fixtures/mode0_obj.gba',
    [uint16[]]$Keys = @(0, 0, 16, 0),
    [int[]]$SampleFrames = @()
)
$ErrorActionPreference = 'Stop'
if (!$Keys.Count -or ($Keys | Where-Object { $_ -gt 1023 }))
{ throw 'Expected at least one 10-bit key mask.'
}
zig build
if ($LASTEXITCODE)
{ exit $LASTEXITCODE
}
zig cc tools/mgba_frame.c -o .zig-cache/mgba_frame.exe
if ($LASTEXITCODE)
{ exit $LASTEXITCODE
}
if (!$SampleFrames.Count) { $SampleFrames = @($Keys.Count) }
if ($SampleFrames | Where-Object { $_ -lt 1 -or $_ -gt $Keys.Count }) { throw 'Sample frame must be within the input sequence.' }
foreach ($frame in $SampleFrames)
{
    $sequence = $Keys[0..($frame - 1)]
    .\zig-out\bin\hoshi_gba.exe $Rom --dump-frame .zig-cache/hoshi.rgb @sequence
    if ($LASTEXITCODE)
    { exit $LASTEXITCODE
    }
    .\.zig-cache\mgba_frame.exe $MgbaDll $Rom .zig-cache/mgba.rgb @sequence
    if ($LASTEXITCODE)
    { exit $LASTEXITCODE
    }
    $a = [IO.File]::ReadAllBytes((Resolve-Path .zig-cache/hoshi.rgb))
    $b = [IO.File]::ReadAllBytes((Resolve-Path .zig-cache/mgba.rgb))
    if ($a.Length -ne 76800 -or $b.Length -ne 76800)
    { throw 'Invalid frame size.'
    }
    if ((Get-FileHash .zig-cache/hoshi.rgb).Hash -eq (Get-FileHash .zig-cache/mgba.rgb).Hash)
    { continue
    }
    for ($i = 0; $i -lt 38400; $i++)
    {
        $actual = [BitConverter]::ToUInt16($a, 2 * $i)
        $expected = [BitConverter]::ToUInt16($b, 2 * $i)
        if ($actual -ne $expected)
        {
            throw ('Frame {0}, pixel ({1},{2}): HoshiGBA 0x{3:X4}, mGBA 0x{4:X4}' -f $frame, ($i % 240), [Math]::Floor($i / 240), $actual, $expected)
        }
    }
}
"All $($SampleFrames.Count) sampled frames match."
