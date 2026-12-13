param(
    [switch]$DumpVcd
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$OssRoot = Join-Path $Root "tools\oss-cad-suite"
$OssBin = Join-Path $OssRoot "bin"
$OssLib = Join-Path $OssRoot "lib"
$SimOutDir = Join-Path $Root "artifacts\sim"
$LogDir = Join-Path $Root "artifacts\logs"
New-Item -ItemType Directory -Force -Path $SimOutDir | Out-Null
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

$env:PATH = "$OssBin;$OssLib;$env:PATH"
$env:VERILATOR_ROOT = "tools\oss-cad-suite\share\verilator"

$RtlFiles = @(
    "rtl\common\reset_sync.sv",
    "rtl\common\uart_tx.sv",
    "rtl\common\uart_rx.sv",
    "rtl\common\crc16_ccitt.sv",
    "rtl\common\sync_fifo.sv",
    "rtl\common\phase0_diag_engine.sv"
)

$VerilatorBin = Join-Path $OssBin "verilator_bin.exe"
$IverilogExe  = Join-Path $OssBin "iverilog.exe"
$VvpExe       = Join-Path $OssBin "vvp.exe"
$LogFile      = Join-Path $LogDir "sim_phase0.log"

$LogLines = New-Object System.Collections.Generic.List[string]

function Invoke-NativeTool {
    param(
        [string]$Exe,
        [string[]]$ToolArgs
    )
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = & $Exe @ToolArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prevPref
    foreach ($line in $output) {
        $s = "$line"
        $LogLines.Add($s)
        Write-Host $s
    }
    return $code
}

Push-Location $Root
try {
    Write-Host "[LINT] Running verilator_bin.exe --lint-only -Wall on reset_sync and phase0_diag_engine..."
    $LintResetExit = Invoke-NativeTool -Exe $VerilatorBin -ToolArgs @("--lint-only", "-Wall", "rtl\common\reset_sync.sv")
    if ($LintResetExit -ne 0) {
        $LogLines | Set-Content -Path $LogFile -Encoding UTF8
        throw "Verilator lint failed on reset_sync.sv ($LintResetExit)"
    }

    $EngineFiles = @("rtl\common\uart_tx.sv", "rtl\common\uart_rx.sv", "rtl\common\crc16_ccitt.sv", "rtl\common\sync_fifo.sv", "rtl\common\phase0_diag_engine.sv")
    $LintEngineExit = Invoke-NativeTool -Exe $VerilatorBin -ToolArgs (@("--lint-only", "-Wall", "--top-module", "phase0_diag_engine") + $EngineFiles)
    if ($LintEngineExit -ne 0) {
        $LogLines | Set-Content -Path $LogFile -Encoding UTF8
        throw "Verilator lint failed on phase0_diag_engine ($LintEngineExit)"
    }
    Write-Host "[LINT] Verilator lint passed with 0 errors/warnings."

    $TbFile = "sim\sv\tb_phase0_uart.sv"
    $VvpOut = "artifacts\sim\tb_phase0_uart.vvp"

    Write-Host "[SIM] Compiling tb_phase0_uart with iverilog.exe -g2012 -Wall..."
    $CompileArgs = @("-g2012", "-Wall", "-s", "tb_phase0_uart", "-o", $VvpOut) + $RtlFiles + @($TbFile)
    $CompileExit = Invoke-NativeTool -Exe $IverilogExe -ToolArgs $CompileArgs
    if ($CompileExit -ne 0) {
        $LogLines | Set-Content -Path $LogFile -Encoding UTF8
        throw "iverilog compilation failed ($CompileExit)"
    }

    $PlusArgs = @()
    if ($DumpVcd) {
        $PlusArgs += "+DUMP_VCD=1"
    }

    Write-Host "[SIM] Running vvp.exe..."
    $SimArgs = @($VvpOut) + $PlusArgs
    $SimExit = Invoke-NativeTool -Exe $VvpExe -ToolArgs $SimArgs
    $LogLines | Set-Content -Path $LogFile -Encoding UTF8
    if ($SimExit -ne 0) { throw "vvp simulation failed ($SimExit)" }
} finally {
    Pop-Location
}
