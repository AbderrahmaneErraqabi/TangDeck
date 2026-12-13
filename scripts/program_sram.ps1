param(
    [string]$Bitstream,
    [switch]$DetectOnly
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$OssRoot = Join-Path $Root "tools\oss-cad-suite"
$OssBin = Join-Path $OssRoot "bin"
$OssLib = Join-Path $OssRoot "lib"
$OpenFpga = Join-Path $OssBin "openFPGALoader.exe"

if (-not (Test-Path $OpenFpga)) {
    throw "openFPGALoader.exe not found at $OpenFpga"
}

$env:PATH = "$OssBin;$OssLib;$env:PATH"
$env:OPENFPGALOADER_SOJ_DIR = Join-Path $OssRoot "share\openFPGALoader"

if ($DetectOnly) {
    Write-Host "[PROG] Detecting Tang Nano 20K JTAG target (read-only)..."
    & $OpenFpga -b tangnano20k --detect
    exit $LASTEXITCODE
}

if ([string]::IsNullOrWhiteSpace($Bitstream)) {
    throw "Specify -Bitstream <path.fs> or -DetectOnly. Flash programming is forbidden."
}

$Resolved = (Resolve-Path -LiteralPath $Bitstream).Path
if ($Resolved -match "\s-f(\s|$)|--write-flash") {
    throw "FORBIDDEN: SPI Flash programming is not permitted in TangDeck Phase 0."
}

Write-Host "[PROG] Programming VOLATILE SRAM ONLY (-b tangnano20k -m): $Resolved"
& $OpenFpga -b tangnano20k -m $Resolved
exit $LASTEXITCODE
