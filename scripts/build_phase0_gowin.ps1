param(
    [ValidateSet("CFG_27M", "CFG_72M", "CFG_96M")]
    [string]$Define = "CFG_72M"
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$GwSh = Get-Command gw_sh.exe -ErrorAction SilentlyContinue
if (-not $GwSh) {
    $cand = Get-ChildItem -Path "C:\Gowin" -Recurse -Filter "gw_sh.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cand) { $GwSh = $cand.FullName }
} else {
    $GwSh = $GwSh.Source
}

if (-not $GwSh) {
    throw "Gowin EDA gw_sh.exe not found on PATH or C:\Gowin. Use scripts/build_phase0_oss.ps1 instead."
}

Push-Location $Root
try {
    & $GwSh (Join-Path $Root "scripts\build_phase0_gowin.tcl") $Define
    if ($LASTEXITCODE -ne 0) { throw "gw_sh build failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}
