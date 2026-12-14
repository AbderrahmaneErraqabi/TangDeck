param(
    [switch]$IncludeHardware,
    [string]$Port = "COM9",
    [int]$CableIndex = 5,
    [int]$HttpPort = 8766
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$PyExe = Join-Path $RepoRoot "host\python\.venv\Scripts\python.exe"
$PytestExe = Join-Path $RepoRoot "host\python\.venv\Scripts\pytest.exe"
$Bitstream = Join-Path $RepoRoot "artifacts\gowin_phase5_6_72m\impl\pnr\tangdeck_phase5_6_72m.fs"

if (-not (Test-Path -LiteralPath $PyExe)) {
    throw "Python virtualenv not found at $PyExe"
}
if (-not (Test-Path -LiteralPath $PytestExe)) {
    throw "pytest not found at $PytestExe"
}

$Results = New-Object System.Collections.Generic.List[object]
$TotalSw = [System.Diagnostics.Stopwatch]::StartNew()
$AnyFailed = $false

function Invoke-Gate {
    param(
        [string]$Name,
        [string]$Tag,
        [scriptblock]$Action
    )
    Write-Host ""
    Write-Host "------------------------------------------------------------------"
    Write-Host ("[GATE] {0} {1}" -f $Name, $Tag)
    Write-Host "------------------------------------------------------------------"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $status = "PASS"
    $errMsg = ""
    Push-Location $RepoRoot
    try {
        $global:LASTEXITCODE = 0
        & $Action
        if ($LASTEXITCODE -ne 0) {
            throw "Command exited with code $LASTEXITCODE"
        }
    } catch {
        $status = "FAIL"
        $errMsg = $_.Exception.Message
        $script:AnyFailed = $true
        Write-Host ("[FAIL] {0}: {1}" -f $Name, $errMsg)
    } finally {
        Pop-Location
        $sw.Stop()
    }
    $Results.Add([PSCustomObject]@{
        Gate    = $Name
        Tag     = $Tag
        Status  = $status
        Elapsed = ("{0:N2}s" -f $sw.Elapsed.TotalSeconds)
    }) | Out-Null
    if ($status -eq "FAIL") {
        throw "Regression gate '$Name' failed: $errMsg"
    }
}

try {
    # 1. C++20 Golden Reference Model (Build + CTest + selftest)
    Invoke-Gate -Name "01. C++20 Golden Model (Build + CTest + selftest)" -Tag "[SIMULATED]" -Action {
        & (Join-Path $PSScriptRoot "build_ref_model.ps1")
    }

    # 2. Phase 1 Python Reference Model Tests
    Invoke-Gate -Name "02. Phase 1 Ref Model Pytest" -Tag "[SIMULATED]" -Action {
        & $PytestExe (Join-Path $RepoRoot "host\python\tests\test_phase1_ref_model.py") -v
    }

    # 3-8. Verilator 5.054 Lint & Bit-Exact RTL Co-Simulation Suites
    $VerilatorGates = @(
        @{ Name = "03. Phase 1 Verilator 5.054 (Mixer Core)"; Script = "run_phase1_verilator.ps1" },
        @{ Name = "04. Phase 2 Verilator 5.054 (UART Mixer Top)"; Script = "run_phase2_verilator.ps1" },
        @{ Name = "05. Phase 3B Verilator 5.054 (EQ + Filter)"; Script = "run_phase3b_verilator.ps1" },
        @{ Name = "06. Phase 4A Verilator 5.054 (8 MiB SDRAM)"; Script = "run_phase4a_verilator.ps1" },
        @{ Name = "07. Phase 4 Verilator 5.054 (Dual-Deck DJ Engine)"; Script = "run_phase4_verilator.ps1" },
        @{ Name = "08. Phase 5_6 Verilator 5.054 (I2S + Limiter + VU + FFT)"; Script = "run_phase5_6_verilator.ps1" }
    )
    foreach ($vg in $VerilatorGates) {
        $scriptPath = Join-Path $PSScriptRoot $vg.Script
        Invoke-Gate -Name $vg.Name -Tag "[SIMULATED]" -Action {
            & $scriptPath
        }.GetNewClosure()
    }

    # 9. Studio Backend & WebSocket Tests (Mock Mode)
    Invoke-Gate -Name "09. Phase 7 Studio Pytest (Mock API/WS/0-LSB)" -Tag "[SIMULATED]" -Action {
        & $PytestExe (Join-Path $RepoRoot "host\python\tests\test_phase7_studio.py") -v
    }

    # 10. Studio Frontend ES6 JS Syntax Check
    Invoke-Gate -Name "10. Phase 7 Frontend JS Syntax (node --check)" -Tag "[SIMULATED]" -Action {
        $nodeCmd = Get-Command node -ErrorAction Stop
        $staticDir = Join-Path $RepoRoot "host\python\studio\static"
        foreach ($js in @("controls.js", "canvas_views.js", "app.js")) {
            & $nodeCmd.Source --check (Join-Path $staticDir $js)
            if ($LASTEXITCODE -ne 0) {
                throw "node --check failed for $js"
            }
        }
        Write-Host "[JS] controls.js, canvas_views.js, app.js: OK"
    }

    # 11-13. Optional Physical Tang Nano 20K Silicon Verification Gates
    if ($IncludeHardware) {
        if (-not (Test-Path -LiteralPath $Bitstream)) {
            throw "Frozen Milestone 3 bitstream not found: $Bitstream"
        }

        Invoke-Gate -Name "11. Volatile SRAM Program (GW2AR-18C, FlashWrites=0)" -Tag "[MEASURED]" -Action {
            & (Join-Path $PSScriptRoot "program_sram_gowin.ps1") -Bitstream $Bitstream -CableIndex $CableIndex
        }

        Invoke-Gate -Name "12. Phase 5_6 Physical Silicon COM9 Suite" -Tag "[MEASURED]" -Action {
            & $PyExe (Join-Path $RepoRoot "host\python\tests\test_phase5_6_hw.py") --port $Port
        }

        Invoke-Gate -Name "13. Phase 7 Studio Live COM9 Integration" -Tag "[MEASURED]" -Action {
            & $PyExe (Join-Path $RepoRoot "host\python\tests\test_phase7_studio.py") --live-hw --port $Port --http-port $HttpPort
        }
    }
} finally {
    $TotalSw.Stop()
    Write-Host ""
    Write-Host "=================================================================="
    Write-Host "  TANGDECK MASTER REGRESSION SCORECARD"
    Write-Host "=================================================================="
    foreach ($r in $Results) {
        Write-Host ("  [{0}] {1,-54} {2,-11} ({3})" -f $r.Status, $r.Gate, $r.Tag, $r.Elapsed)
    }
    Write-Host "------------------------------------------------------------------"
    $passedCount = ($Results | Where-Object { $_.Status -eq "PASS" }).Count
    Write-Host ("  TOTAL: {0}/{1} PASSED | ELAPSED: {2:N2}s | MODE: {3}" -f $passedCount, $Results.Count, $TotalSw.Elapsed.TotalSeconds, $(if ($IncludeHardware) { "OFFLINE + HARDWARE ($Port)" } else { "OFFLINE" }))
    Write-Host "=================================================================="
}

if ($AnyFailed) {
    exit 1
}
exit 0
