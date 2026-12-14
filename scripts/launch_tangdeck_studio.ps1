param(
    [string]$Port = "COM9",
    [int]$HttpPort = 8765,
    [switch]$ProgramSram,
    [switch]$Mock,
    [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$VenvPy = Join-Path $RepoRoot "host\python\.venv\Scripts\python.exe"
$HostPyDir = Join-Path $RepoRoot "host\python"
$Bitstream = Join-Path $RepoRoot "artifacts\gowin_phase5_6_72m\impl\pnr\tangdeck_phase5_6_72m.fs"
$ProgScript = Join-Path $RepoRoot "scripts\program_sram_gowin.ps1"

if (-not (Test-Path -LiteralPath $VenvPy)) {
    throw "Python virtualenv not found at $VenvPy"
}

if ($ProgramSram -and -not $Mock) {
    if (-not (Test-Path -LiteralPath $Bitstream)) {
        throw "Frozen Milestone 3 bitstream not found: $Bitstream"
    }
    Write-Host "[TANGDECK-STUDIO] Programming volatile SRAM (--cable-index 5 --operation_index 2)..."
    & $ProgScript -Bitstream $Bitstream -CableIndex 5
    if ($LASTEXITCODE -ne 0) {
        throw "Volatile SRAM programming failed with exit code $LASTEXITCODE"
    }
}

$Url = "http://127.0.0.1:$HttpPort"
Write-Host ""
Write-Host "=================================================================="
if ($Mock) {
    Write-Host "  TANGDECK STUDIO — MOCK MODE (NO HARDWARE)"
} else {
    Write-Host "  TANGDECK STUDIO — LIVE SILICON ($Port @ 3,000,000 baud)"
}
Write-Host "  Web UI URL: $Url"
Write-Host "=================================================================="
Write-Host ""

$env:PYTHONPATH = $HostPyDir
$ServerArgs = @("-m", "studio.server", "--port", $Port, "--http-port", "$HttpPort")
if ($Mock) {
    $ServerArgs += "--mock"
}

if (-not $NoBrowser) {
    Start-Job -ScriptBlock {
        param($TargetUrl)
        Start-Sleep -Milliseconds 1200
        Start-Process $TargetUrl
    } -ArgumentList $Url | Out-Null
}

& $VenvPy @ServerArgs
exit $LASTEXITCODE
