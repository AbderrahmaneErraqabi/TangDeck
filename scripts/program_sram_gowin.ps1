param(
    [string]$Bitstream,
    [switch]$ScanOnly,
    [int]$CableIndex = 5,
    [int]$TimeoutSec = 30
)

$ErrorActionPreference = "Stop"
$GowinRoot = if ($env:GOWIN_ROOT) { $env:GOWIN_ROOT } else { "C:\Gowin\Gowin_V1.9.11.03_Education_x64" }
$ProgCli = Join-Path $GowinRoot "Programmer\bin\programmer_cli.exe"
if (-not (Test-Path -LiteralPath $ProgCli)) {
    throw "Gowin programmer_cli.exe not found at $ProgCli"
}

if ($CableIndex -lt 0 -or $CableIndex -gt 5) {
    throw "Invalid CableIndex: $CableIndex"
}

function Invoke-ProgrammerWithTimeout {
    param(
        [string]$Exe,
        [string[]]$ArgList,
        [int]$TimeoutSeconds
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($ArgList -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [void]$proc.Start()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        try { $proc.Kill() } catch {}
        throw "programmer_cli.exe timed out after ${TimeoutSeconds}s (args: $($psi.Arguments))"
    }
    $sw.Stop()
    $out = $stdoutTask.GetAwaiter().GetResult()
    $err = $stderrTask.GetAwaiter().GetResult()
    if ($out) { Write-Host $out.TrimEnd() }
    if ($err) { Write-Host $err.TrimEnd() }
    Write-Host ("[GOWIN-PROG] ExitCode={0} Elapsed={1:N2}s FlashWrites=0" -f $proc.ExitCode, $sw.Elapsed.TotalSeconds)
    return $proc.ExitCode
}

if ($ScanOnly) {
    Write-Host "[GOWIN-PROG] Scanning JTAG chain (--cable-index $CableIndex --scan)..."
    $code = Invoke-ProgrammerWithTimeout -Exe $ProgCli -ArgList @("--cable-index", "$CableIndex", "--scan") -TimeoutSeconds $TimeoutSec
    exit $code
}

if ([string]::IsNullOrWhiteSpace($Bitstream)) {
    throw "Specify -Bitstream <path.fs> or -ScanOnly. Volatile SRAM programming only (--operation_index 2)."
}

$Resolved = (Resolve-Path -LiteralPath $Bitstream).Path
if ($Resolved -match "(?i)(--operation_index\s+(?!2\b)|flash|erase|otp)") {
    throw "FORBIDDEN: Non-SRAM / Flash / Erase flags or targets are prohibited."
}
if (-not (Test-Path -LiteralPath $Resolved)) {
    throw "Bitstream file not found: $Resolved"
}

Write-Host "[GOWIN-PROG] Volatile SRAM ONLY (--device GW2AR-18C --cable-index $CableIndex --operation_index 2): $Resolved"
$argList = @(
    "--device", "GW2AR-18C",
    "--cable-index", "$CableIndex",
    "--operation_index", "2",
    "--fsFile", "`"$Resolved`""
)
$exitCode = Invoke-ProgrammerWithTimeout -Exe $ProgCli -ArgList $argList -TimeoutSeconds $TimeoutSec
if ($exitCode -ne 0) {
    throw "Volatile SRAM programming failed with exit code $exitCode"
}
exit 0
