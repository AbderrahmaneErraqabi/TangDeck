$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase3c"
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$env:MSYSTEM = "UCRT64"
$env:CHERE_INVOKING = "1"
$BashExe = "C:\msys64\usr\bin\bash.exe"
if (-not (Test-Path -LiteralPath $BashExe)) {
    throw "MSYS2 bash.exe not found at $BashExe"
}

$bashScript = @'
set -euo pipefail

TOP_FILES=(
  rtl/common/reset_sync.sv
  rtl/common/uart_rx.sv
  rtl/common/uart_tx.sv
  rtl/common/crc16_ccitt.sv
  rtl/common/sync_fifo.sv
  rtl/dsp/fixed_point_pkg.sv
  rtl/dsp/param_smoother.sv
  rtl/dsp/xfade_lut.sv
  rtl/dsp/mixer_core.sv
  rtl/dsp/dj_eq_filter_core.sv
  rtl/dsp/dsp_perf_counters.sv
  rtl/dsp/phase3c_stim_gen.sv
  rtl/top/tangdeck_phase3c_stress_top.sv
)

echo "[LINT] Verilator --lint-only -Wall on Phase 3C full stress top..."
verilator --lint-only -Wall -DSIM_BYPASS_PLL --top-module tangdeck_phase3c_stress_top -Irtl/dsp "${TOP_FILES[@]}"

echo "[VERILATE] Generating C++ model for tangdeck_phase3c_stress_top..."
rm -rf artifacts/verilator_phase3c/obj_top
verilator --cc -Wall -O3 -DSIM_BYPASS_PLL -GSIM_FAST_POR=1 -GSIM_RX_TIMEOUT=4000 \
  --Mdir artifacts/verilator_phase3c/obj_top --top-module tangdeck_phase3c_stress_top -Irtl/dsp "${TOP_FILES[@]}"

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

echo "[BUILD] Compiling ref_model + tb_phase3c_stress (max 4 jobs)..."
mkdir -p artifacts/verilator_phase3c/ref
g++ -std=c++20 -O3 -Wall -Wextra -Werror -Iref_model/include -c ref_model/src/tangdeck_ref.cpp -o artifacts/verilator_phase3c/ref/tangdeck_ref.o &
g++ -std=c++20 -O3 -Wall -Wextra -Werror -Iref_model/include -c ref_model/src/dj_eq_filter.cpp -o artifacts/verilator_phase3c/ref/dj_eq_filter.o &
wait

compile_dir artifacts/verilator_phase3c/obj_top

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" -Iartifacts/verilator_phase3c/obj_top -Iref_model/include \
  sim/verilator/tb_phase3c_stress.cpp artifacts/verilator_phase3c/obj_top/*.o \
  artifacts/verilator_phase3c/ref/*.o -o artifacts/verilator_phase3c/tb_phase3c_stress.exe

echo "[RUN] Executing tb_phase3c_stress (4,800 paced + 128 burst)..."
./artifacts/verilator_phase3c/tb_phase3c_stress.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase3c/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 3C Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
