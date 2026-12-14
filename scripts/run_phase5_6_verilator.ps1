$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase5_6"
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
  rtl/common/reset_sync.sv
  rtl/common/sync_fifo.sv
  rtl/common/uart_rx.sv
  rtl/common/uart_tx.sv
  rtl/audio/async_fifo_gray.sv
  rtl/audio/i2s_tx_24bit.sv
  rtl/dsp/fixed_point_pkg.sv
  rtl/dsp/param_smoother.sv
  rtl/dsp/xfade_lut.sv
  rtl/dsp/dj_eq_filter_core.sv
  rtl/dsp/mixer_core.sv
  rtl/dsp/master_soft_limiter.sv
  rtl/dsp/vu_meter_bank.sv
  rtl/dsp/fft256_spectrum.sv
  rtl/dsp/dsp_perf_counters.sv
  rtl/dsp/deck_engine_dual.sv
  rtl/mem/gw2ar_sdram_ctrl.sv
  rtl/mem/sdram_stream_fifo.sv
  rtl/mem/sdram_arbiter.sv
  rtl/mem/mix_recorder.sv
  rtl/proto/hw_event_logger.sv
  rtl/proto/uart_proto_v3.sv
  rtl/top/tangdeck_phase5_6_top.sv
  sim/verilator/sdram_model_gw2ar18.sv
  sim/sv/phase5_6_sim_wrap.sv
)

echo "[LINT] Verilator --lint-only -Wall on Phase 5A + 6 full RTL..."
verilator --lint-only -Wall -DSIM_BYPASS_PLL -DSIM_SPLIT_SDRAM_DQ \
  -Irtl/dsp --top-module phase5_6_sim_wrap "${SIM_FILES[@]}"

echo "[VERILATE] Generating C++ model for phase5_6_sim_wrap..."
rm -rf artifacts/verilator_phase5_6/obj_sim
verilator --cc -Wall -O3 -DSIM_BYPASS_PLL -DSIM_SPLIT_SDRAM_DQ \
  -Irtl/dsp --Mdir artifacts/verilator_phase5_6/obj_sim \
  --top-module phase5_6_sim_wrap "${SIM_FILES[@]}"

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

echo "[BUILD] Compiling tb_phase5_6_full + C++20 ref_model (max 4 jobs)..."
compile_dir artifacts/verilator_phase5_6/obj_sim

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" \
  -Iartifacts/verilator_phase5_6/obj_sim -Iref_model/include \
  sim/verilator/tb_phase5_6_full.cpp \
  ref_model/src/tangdeck_ref.cpp \
  ref_model/src/dj_eq_filter.cpp \
  ref_model/src/deck_engine.cpp \
  ref_model/src/soft_limiter.cpp \
  artifacts/verilator_phase5_6/obj_sim/*.o \
  -o artifacts/verilator_phase5_6/tb_phase5_6_full.exe

echo "[RUN] Executing tb_phase5_6_full..."
./artifacts/verilator_phase5_6/tb_phase5_6_full.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase5_6/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 5A+6 Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
