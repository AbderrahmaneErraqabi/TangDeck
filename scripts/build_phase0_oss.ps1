param(
    [ValidateSet("All", "A", "B", "C96")]
    [string]$Config = "All"
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$OssRoot = Join-Path $Root "tools\oss-cad-suite"
$OssBin = Join-Path $OssRoot "bin"
$OssLib = Join-Path $OssRoot "lib"

$env:PATH = "$OssBin;$OssLib;$env:PATH"

$YosysExe    = Join-Path $OssBin "yosys.exe"
$NextpnrExe  = Join-Path $OssBin "nextpnr-himbaechel.exe"
$Python3Exe  = Join-Path $OssLib "python3.exe"
$GowinPackPy = Join-Path $OssBin "gowin_pack-script.py"

$RtlFiles = @(
    "rtl/common/reset_sync.sv",
    "rtl/common/uart_tx.sv",
    "rtl/common/uart_rx.sv",
    "rtl/common/crc16_ccitt.sv",
    "rtl/common/sync_fifo.sv",
    "rtl/common/phase0_diag_engine.sv",
    "rtl/top/tangdeck_phase0_top.sv"
)

$Configs = @{
    "A"   = @{ Define = "CFG_27M"; Freq = 27; Dir = "artifacts\build_configA_27m"; Name = "tangdeck_phase0_27m"; Sdc = "constraints/tang_nano_20k_phase0_27m.sdc" }
    "B"   = @{ Define = "CFG_72M"; Freq = 72; Dir = "artifacts\build_configB_72m"; Name = "tangdeck_phase0_72m"; Sdc = "constraints/tang_nano_20k_phase0_72m.sdc" }
    "C96" = @{ Define = "CFG_96M"; Freq = 96; Dir = "artifacts\build_configC_96m"; Name = "tangdeck_phase0_96m"; Sdc = "constraints/tang_nano_20k_phase0_96m.sdc" }
}

$Targets = if ($Config -eq "All") { @("A", "B", "C96") } else { @($Config) }

function Invoke-Checked {
    param(
        [string]$Exe,
        [string[]]$ToolArgs,
        [string]$LogPath
    )
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $out = & $Exe @ToolArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prevPref
    $lines = $out | ForEach-Object { "$_" }
    $lines | Set-Content -Path $LogPath -Encoding UTF8
    if ($code -ne 0) {
        $lines | Select-Object -Last 30 | ForEach-Object { Write-Host $_ }
        throw "Command failed ($code): $Exe $($ToolArgs -join ' ')"
    }
    return $lines
}

Push-Location $Root
try {
    foreach ($key in $Targets) {
        $c = $Configs[$key]
        $outDir = $c.Dir
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null

        $synthJson  = "$outDir/$($c.Name)_synth.json"
        $pnrJson    = "$outDir/$($c.Name)_pnr.json"
        $reportJson = "$outDir/$($c.Name)_report.json"
        $fsOut      = "$outDir/$($c.Name).fs"
        $yosysLog   = "$outDir/yosys.log"
        $nextpnrLog = "$outDir/nextpnr.log"
        $packLog    = "$outDir/gowin_pack.log"

        Write-Host "============================================================"
        Write-Host "[BUILD] Config $key ($($c.Define), target $($c.Freq) MHz)"
        Write-Host "============================================================"

        $readCmd = "read_verilog -sv -D$($c.Define) $($RtlFiles -join ' '); synth_gowin -family gw2a -no-rw-check -top tangdeck_phase0_top -json $synthJson"
        Write-Host "[YOSYS] Synthesizing..."
        Invoke-Checked -Exe $YosysExe -ToolArgs @("-p", $readCmd) -LogPath $yosysLog | Out-Null

        Write-Host "[NEXTPNR] Place, route & STA (--freq $($c.Freq) --threads 4)..."
        $pnrArgs = @(
            "--device", "GW2AR-LV18QN88C8/I7",
            "--vopt", "family=GW2A-18C",
            "--vopt", "cst=constraints/tang_nano_20k_phase0.cst",
            "--freq", "$($c.Freq)",
            "--threads", "4",
            "--json", $synthJson,
            "--write", $pnrJson,
            "--report", $reportJson
        )
        $pnrLines = Invoke-Checked -Exe $NextpnrExe -ToolArgs $pnrArgs -LogPath $nextpnrLog

        Write-Host "[PACK] Packing bitstream ($fsOut)..."
        Invoke-Checked -Exe $Python3Exe -ToolArgs @($GowinPackPy, "-d", "GW2A-18C", "-o", $fsOut, $pnrJson) -LogPath $packLog | Out-Null

        Write-Host "[SUMMARY] Config $key PnR/STA highlights:"
        $pnrLines | Select-String -Pattern "Info: Max frequency for clock|Info:\s+LUT4|Info:\s+DFF|Info:\s+BSRAM|Info:\s+MULT|Info:\s+ALU|Device utilisation" -Context 0,0 | ForEach-Object {
            Write-Host ("  " + $_.Line)
        }
    }
} finally {
    Pop-Location
}
