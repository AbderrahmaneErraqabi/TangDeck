$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase2"
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$env:MSYSTEM = "UCRT64"
$env:CHERE_INVOKING = "1"
$BashExe = "C:\msys64\usr\bin\bash.exe"
if (-not (Test-Path -LiteralPath $BashExe)) {
    throw "MSYS2 bash.exe not found at $BashExe"
}

$bashScript = @'
set -euo pipefail

RTL_FILES=(
  rtl/common/reset_sync.sv
  rtl/common/uart_rx.sv
  rtl/common/uart_tx.sv
  rtl/common/crc16_ccitt.sv
  rtl/common/sync_fifo.sv
  rtl/dsp/fixed_point_pkg.sv
  rtl/dsp/param_smoother.sv
  rtl/dsp/xfade_lut.sv
  rtl/dsp/mixer_core.sv
  rtl/proto/uart_proto_v1.sv
  rtl/top/tangdeck_phase2_top.sv
)

echo "[LINT] Verilator --lint-only -Wall on Phase 2 full top..."
verilator --lint-only -Wall -DSIM_BYPASS_PLL --top-module tangdeck_phase2_top -Irtl/dsp "${RTL_FILES[@]}"

echo "[VERILATE] Generating C++ model for tangdeck_phase2_top..."
rm -rf artifacts/verilator_phase2/obj_dir
verilator --cc -Wall -O3 \
  -DSIM_BYPASS_PLL -GSIM_FAST_POR=1 -GSIM_RX_TIMEOUT=4000 \
  --Mdir artifacts/verilator_phase2/obj_dir \
  --top-module tangdeck_phase2_top \
  -Irtl/dsp \
  "${RTL_FILES[@]}"

echo "[BUILD] Compiling tb_phase2_top with UCRT64 g++ (-std=c++20 -O3, max 4 jobs)..."
VINC="/ucrt64/share/verilator/include"
OBJ_LIST=()
for f in artifacts/verilator_phase2/obj_dir/*.cpp "$VINC/verilated.cpp" "$VINC/verilated_threads.cpp"; do
  base="$(basename "$f" .cpp)"
  obj="artifacts/verilator_phase2/obj_dir/${base}.o"
  OBJ_LIST+=("$obj")
  g++ -std=c++20 -O3 -pthread \
    -isystem "$VINC" -isystem "$VINC/vltstd" \
    -Iartifacts/verilator_phase2/obj_dir \
    -c "$f" -o "$obj" &
  while [ "$(jobs -rp | wc -l)" -ge 4 ]; do
    sleep 0.05
  done
done
wait

g++ -std=c++20 -O3 -Wall -Wextra -Werror \
  -Iref_model/include \
  -c ref_model/src/tangdeck_ref.cpp -o artifacts/verilator_phase2/obj_dir/tangdeck_ref.o

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" \
  -Iartifacts/verilator_phase2/obj_dir \
  -Iref_model/include \
  sim/verilator/tb_phase2_top.cpp \
  "${OBJ_LIST[@]}" \
  artifacts/verilator_phase2/obj_dir/tangdeck_ref.o \
  -o artifacts/verilator_phase2/tb_phase2_top.exe

echo "[RUN] Executing tb_phase2_top..."
./artifacts/verilator_phase2/tb_phase2_top.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase2/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 2 Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
