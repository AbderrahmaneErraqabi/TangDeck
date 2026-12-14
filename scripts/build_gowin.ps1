param(
    [ValidateSet("0", "1", "2", "3a_bench", "3a", "3b", "3c", "4a", "4", "5_6")]
    [string]$Phase = "0",
    [ValidateSet("All", "A", "B")]
    [string]$Config = "All",
    [string]$ExtraMacros = ""
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$GowinRoot = if ($env:GOWIN_ROOT) { $env:GOWIN_ROOT } else { "C:\Gowin\Gowin_V1.9.11.03_Education_x64" }
$GwSh = Join-Path $GowinRoot "IDE\bin\gw_sh.exe"
$PyExe = Join-Path $Root "host\python\.venv\Scripts\python.exe"
$ParserPy = Join-Path $Root "scripts\parse_gowin_reports.py"

if (-not (Test-Path -LiteralPath $GwSh)) {
    throw "Gowin gw_sh.exe not found at $GwSh"
}

function Invoke-GowinBuild {
    param(
        [string]$WorkDir,
        [string]$TclScript,
        [string[]]$TclArgs
    )
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -Recurse -Force -LiteralPath $WorkDir
    }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

    Push-Location $WorkDir
    try {
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $out = & $GwSh $TclScript @TclArgs 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        $logPath = Join-Path $WorkDir "gw_sh.log"
        $out | ForEach-Object { "$_" } | Set-Content -Path $logPath -Encoding UTF8
        if ($code -ne 0) {
            $out | Select-Object -Last 40 | ForEach-Object { Write-Host $_ }
            throw "gw_sh failed ($code) in $WorkDir"
        }
    } finally {
        Pop-Location
    }

    $implDir = Join-Path $WorkDir "impl"
    if (Test-Path -LiteralPath $ParserPy) {
        & $PyExe $ParserPy $implDir
        if ($LASTEXITCODE -ne 0) { throw "parse_gowin_reports.py failed" }
    }
}

if ($Phase -eq "0") {
    $Tcl0 = Join-Path $Root "scripts\build_phase0_gowin.tcl"
    $targets = if ($Config -eq "All") { @("B", "A") } elseif ($Phase -eq "5_6") {
    $Tcl56 = Join-Path $Root "scripts\build_phase5_6_gowin.tcl"
    Write-Host "=== GOWIN PHASE 5A + 6 (72 MHz + rPLL #2 I2S + Limiter/VU/FFT256) ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase5_6_72m") -TclScript $Tcl56 -TclArgs $tclArgs
} else { @($Config) }
    foreach ($t in $targets) {
        if ($t -eq "B") {
            Write-Host "=== GOWIN PHASE 0 CONFIG B (72.000 MHz rPLL) ==="
            Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase0_72m") -TclScript $Tcl0 -TclArgs @($Root, "CFG_72M")
        } elseif ($Phase -eq "5_6") {
    $Tcl56 = Join-Path $Root "scripts\build_phase5_6_gowin.tcl"
    Write-Host "=== GOWIN PHASE 5A + 6 (72 MHz + rPLL #2 I2S + Limiter/VU/FFT256) ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase5_6_72m") -TclScript $Tcl56 -TclArgs $tclArgs
} else {
            Write-Host "=== GOWIN PHASE 0 CONFIG A (27.000 MHz) ==="
            Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase0_27m") -TclScript $Tcl0 -TclArgs @($Root, "CFG_27M")
        }
    }
} elseif ($Phase -eq "1") {
    $Tcl1 = Join-Path $Root "scripts\build_phase1_gowin.tcl"
    Write-Host "=== GOWIN PHASE 1 (72.000 MHz rPLL + mixer_core) ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase1_72m") -TclScript $Tcl1 -TclArgs @($Root)
} elseif ($Phase -eq "2") {
    $Tcl2 = Join-Path $Root "scripts\build_phase2_gowin.tcl"
    Write-Host "=== GOWIN PHASE 2 (72.000 MHz rPLL + uart_proto_v1 + mixer_core) ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase2_72m") -TclScript $Tcl2 -TclArgs @($Root)
} elseif ($Phase -eq "3a_bench") {
    $Tcl3b = Join-Path $Root "scripts\build_phase3a_bench.tcl"
    Write-Host "=== GOWIN PHASE 3A BENCH (72.000 MHz rPLL + stream_bench_engine) ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase3a_bench_72m") -TclScript $Tcl3b -TclArgs @($Root)
} elseif ($Phase -eq "3a") {
    $Tcl3a = Join-Path $Root "scripts\build_phase3a_gowin.tcl"
    Write-Host "=== GOWIN PHASE 3A LIVE STREAMING ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase3a_72m") -TclScript $Tcl3a -TclArgs @($Root)
} elseif ($Phase -eq "3b") {
    $Tcl3p = Join-Path $Root "scripts\build_phase3b_gowin.tcl"
    Write-Host "=== GOWIN PHASE 3B PILLAR A ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase3b_72m") -TclScript $Tcl3p -TclArgs @($Root)
} elseif ($Phase -eq "3c") {
    $Tcl3c = Join-Path $Root "scripts\build_phase3c_gowin.tcl"
    Write-Host "=== GOWIN PHASE 3C TIMING & 10-MIN STRESS ==="
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase3c_72m") -TclScript $Tcl3c -TclArgs @($Root)
} elseif ($Phase -eq "4a") {
    $Tcl4a = Join-Path $Root "scripts\build_phase4a_gowin.tcl"
    Write-Host "=== GOWIN PHASE 4A GW2AR-18 8MB SDRAM ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } elseif ($Phase -eq "5_6") {
    $Tcl56 = Join-Path $Root "scripts\build_phase5_6_gowin.tcl"
    Write-Host "=== GOWIN PHASE 5A + 6 (72 MHz + rPLL #2 I2S + Limiter/VU/FFT256) ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase5_6_72m") -TclScript $Tcl56 -TclArgs $tclArgs
} else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase4a_72m") -TclScript $Tcl4a -TclArgs $tclArgs
} elseif ($Phase -eq "5_6") {
    $Tcl56 = Join-Path $Root "scripts\build_phase5_6_gowin.tcl"
    Write-Host "=== GOWIN PHASE 5A + 6 (72 MHz + rPLL #2 I2S + Limiter/VU/FFT256) ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase5_6_72m") -TclScript $Tcl56 -TclArgs $tclArgs
} else {
    $Tcl4 = Join-Path $Root "scripts\build_phase4_gowin.tcl"
    Write-Host "=== GOWIN PHASE 4 FULL DJ ENGINE ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } elseif ($Phase -eq "5_6") {
    $Tcl56 = Join-Path $Root "scripts\build_phase5_6_gowin.tcl"
    Write-Host "=== GOWIN PHASE 5A + 6 (72 MHz + rPLL #2 I2S + Limiter/VU/FFT256) ($ExtraMacros) ==="
    $tclArgs = if ([string]::IsNullOrWhiteSpace($ExtraMacros)) { @($Root) } else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase5_6_72m") -TclScript $Tcl56 -TclArgs $tclArgs
} else { @($Root, $ExtraMacros) }
    Invoke-GowinBuild -WorkDir (Join-Path $Root "artifacts\gowin_phase4_72m") -TclScript $Tcl4 -TclArgs $tclArgs
}
