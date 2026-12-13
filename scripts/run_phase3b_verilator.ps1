$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase3b"
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$env:MSYSTEM = "UCRT64"
$env:CHERE_INVOKING = "1"
$BashExe = "C:\msys64\usr\bin\bash.exe"
if (-not (Test-Path -LiteralPath $BashExe)) {
    throw "MSYS2 bash.exe not found at $BashExe"
}

$bashScript = @'
set -euo pipefail

CORE_FILES=(
  rtl/dsp/fixed_point_pkg.sv
  rtl/dsp/param_smoother.sv
  rtl/dsp/xfade_lut.sv
  rtl/dsp/mixer_core.sv
  rtl/dsp/dj_eq_filter_core.sv
  sim/sv/phase3b_core_wrap.sv
)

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
  rtl/proto/uart_proto_v2.sv
  rtl/top/tangdeck_phase3b_top.sv
)

echo "[LINT] Verilator --lint-only -Wall on Phase 3B full top..."
verilator --lint-only -Wall -DSIM_BYPASS_PLL --top-module tangdeck_phase3b_top -Irtl/dsp "${TOP_FILES[@]}"

echo "[VERILATE] Core wrapper + Full Top..."
rm -rf artifacts/verilator_phase3b/obj_core artifacts/verilator_phase3b/obj_top
verilator --cc -Wall -O3 --Mdir artifacts/verilator_phase3b/obj_core --top-module phase3b_core_wrap -Irtl/dsp "${CORE_FILES[@]}"
verilator --cc -Wall -O3 -DSIM_BYPASS_PLL -GSIM_FAST_POR=1 -GSIM_RX_TIMEOUT=4000 \
  --Mdir artifacts/verilator_phase3b/obj_top --top-module tangdeck_phase3b_top -Irtl/dsp "${TOP_FILES[@]}"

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

echo "[BUILD] Compiling ref_model + tb_phase3b_eq_filter + tb_phase3b_top (max 4 jobs)..."
mkdir -p artifacts/verilator_phase3b/ref
g++ -std=c++20 -O3 -Wall -Wextra -Werror -Iref_model/include -c ref_model/src/tangdeck_ref.cpp -o artifacts/verilator_phase3b/ref/tangdeck_ref.o &
g++ -std=c++20 -O3 -Wall -Wextra -Werror -Iref_model/include -c ref_model/src/dj_eq_filter.cpp -o artifacts/verilator_phase3b/ref/dj_eq_filter.o &
wait

compile_dir artifacts/verilator_phase3b/obj_core
compile_dir artifacts/verilator_phase3b/obj_top

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" -Iartifacts/verilator_phase3b/obj_core -Iref_model/include \
  sim/verilator/tb_phase3b_eq_filter.cpp artifacts/verilator_phase3b/obj_core/*.o \
  artifacts/verilator_phase3b/ref/*.o -o artifacts/verilator_phase3b/tb_phase3b_eq_filter.exe

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" -Iartifacts/verilator_phase3b/obj_top -Iref_model/include \
  sim/verilator/tb_phase3b_top.cpp artifacts/verilator_phase3b/obj_top/*.o \
  artifacts/verilator_phase3b/ref/*.o -o artifacts/verilator_phase3b/tb_phase3b_top.exe

echo "[RUN] Executing tb_phase3b_eq_filter (20,000 frames)..."
./artifacts/verilator_phase3b/tb_phase3b_eq_filter.exe

echo "[RUN] Executing tb_phase3b_top..."
./artifacts/verilator_phase3b/tb_phase3b_top.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase3b/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 3B Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
