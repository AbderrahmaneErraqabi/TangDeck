$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase4a"
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$env:MSYSTEM = "UCRT64"
$env:CHERE_INVOKING = "1"
$BashExe = "C:\msys64\usr\bin\bash.exe"
if (-not (Test-Path -LiteralPath $BashExe)) {
    throw "MSYS2 bash.exe not found at $BashExe"
}

$bashScript = @'
set -euo pipefail

SIM_FILES=(
  rtl/mem/gw2ar_sdram_ctrl.sv
  rtl/mem/sdram_stream_fifo.sv
  rtl/mem/sdram_arbiter.sv
  sim/verilator/sdram_model_gw2ar18.sv
  sim/sv/phase4a_sim_wrap.sv
)

echo "[LINT] Verilator --lint-only -Wall on Phase 4A SDRAM + arbiter + JEDEC model..."
verilator --lint-only -Wall --top-module phase4a_sim_wrap "${SIM_FILES[@]}"

echo "[VERILATE] Generating C++ model for phase4a_sim_wrap..."
rm -rf artifacts/verilator_phase4a/obj_sim
verilator --cc -Wall -O3 --Mdir artifacts/verilator_phase4a/obj_sim --top-module phase4a_sim_wrap "${SIM_FILES[@]}"

VINC="/ucrt64/share/verilator/include"

compile_dir() {
  local odir="$1"
  for f in "$odir"/*.cpp "$VINC/verilated.cpp" "$VINC/verilated_threads.cpp"; do
    local base
    base="$(basename "$f" .cpp)"
    local obj="${odir}/${base}.o"
    g++ -std=c++20 -O3 -pthread -isystem "$VINC" -isystem "$VINC/vltstd" -I"$odir" -c "$f" -o "$obj" &
    while [ "$(jobs -rp | wc -l)" -ge 4 ]; do sleep 0.05; done
  done
  wait
}

echo "[BUILD] Compiling tb_phase4a_sdram (max 4 jobs)..."
compile_dir artifacts/verilator_phase4a/obj_sim

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" -Iartifacts/verilator_phase4a/obj_sim \
  sim/verilator/tb_phase4a_sdram.cpp artifacts/verilator_phase4a/obj_sim/*.o \
  -o artifacts/verilator_phase4a/tb_phase4a_sdram.exe

echo "[RUN] Executing tb_phase4a_sdram..."
./artifacts/verilator_phase4a/tb_phase4a_sdram.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase4a/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 4A Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
