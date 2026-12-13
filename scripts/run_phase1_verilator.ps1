$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $Root "artifacts\verilator_phase1"
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

$env:MSYSTEM = "UCRT64"
$env:CHERE_INVOKING = "1"
$BashExe = "C:\msys64\usr\bin\bash.exe"
if (-not (Test-Path -LiteralPath $BashExe)) {
    throw "MSYS2 bash.exe not found at $BashExe"
}

$bashScript = @'
set -euo pipefail

echo "[LINT] Verilator --lint-only -Wall on rtl/dsp/*.sv..."
verilator --lint-only -Wall --top-module mixer_core -Irtl/dsp \
  rtl/dsp/fixed_point_pkg.sv \
  rtl/dsp/param_smoother.sv \
  rtl/dsp/xfade_lut.sv \
  rtl/dsp/mixer_core.sv

echo "[VERILATE] Generating C++ model with Verilator --cc..."
rm -rf artifacts/verilator_phase1/obj_dir
verilator --cc -Wall -O3 \
  --Mdir artifacts/verilator_phase1/obj_dir \
  --top-module mixer_core \
  -Irtl/dsp \
  rtl/dsp/fixed_point_pkg.sv \
  rtl/dsp/param_smoother.sv \
  rtl/dsp/xfade_lut.sv \
  rtl/dsp/mixer_core.sv

echo "[BUILD] Compiling tb_mixer_core with UCRT64 g++ (-std=c++20 -O3, max 4 jobs)..."
VINC="/ucrt64/share/verilator/include"
OBJ_LIST=()
for f in artifacts/verilator_phase1/obj_dir/*.cpp "$VINC/verilated.cpp" "$VINC/verilated_threads.cpp"; do
  base="$(basename "$f" .cpp)"
  obj="artifacts/verilator_phase1/obj_dir/${base}.o"
  OBJ_LIST+=("$obj")
  g++ -std=c++20 -O3 -pthread \
    -isystem "$VINC" -isystem "$VINC/vltstd" \
    -Iartifacts/verilator_phase1/obj_dir \
    -c "$f" -o "$obj" &
  while [ "$(jobs -rp | wc -l)" -ge 4 ]; do
    sleep 0.05
  done
done
wait

g++ -std=c++20 -O3 -Wall -Wextra -Werror \
  -Iref_model/include \
  -c ref_model/src/tangdeck_ref.cpp -o artifacts/verilator_phase1/obj_dir/tangdeck_ref.o

g++ -std=c++20 -O3 -Wall -Wextra -Werror -pthread \
  -isystem "$VINC" -isystem "$VINC/vltstd" \
  -Iartifacts/verilator_phase1/obj_dir \
  -Iref_model/include \
  sim/verilator/tb_mixer_core.cpp \
  "${OBJ_LIST[@]}" \
  artifacts/verilator_phase1/obj_dir/tangdeck_ref.o \
  -o artifacts/verilator_phase1/tb_mixer_core.exe

echo "[RUN] Executing tb_mixer_core (Suites A-D)..."
./artifacts/verilator_phase1/tb_mixer_core.exe
'@

$tmpSh = Join-Path $BuildDir "run_verilator.sh"
[System.IO.File]::WriteAllText($tmpSh, ($bashScript -replace "`r`n", "`n"))

Push-Location $Root
try {
    & $BashExe -lc "bash artifacts/verilator_phase1/run_verilator.sh"
    if ($LASTEXITCODE -ne 0) {
        throw "Phase 1 Verilator lint/co-sim failed ($LASTEXITCODE)"
    }
} finally {
    Pop-Location
}
