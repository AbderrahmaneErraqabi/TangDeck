$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$SrcDir = Join-Path $Root "ref_model"
$BuildDir = Join-Path $Root "artifacts\build_ref_model"
$NinjaExe = "C:/Program Files/Microsoft Visual Studio/18/Community/Common7/IDE/CommonExtensions/Microsoft/CMake/Ninja/ninja.exe"
$VcVars = "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat"

if (Test-Path $BuildDir) {
    Remove-Item -Recurse -Force $BuildDir
}

$cmdLine = "`"$VcVars`" && cmake -S `"$SrcDir`" -B `"$BuildDir`" -G Ninja -DCMAKE_MAKE_PROGRAM=`"$NinjaExe`" -DCMAKE_CXX_COMPILER=`"C:/Program Files/LLVM/bin/clang++.exe`" -DCMAKE_BUILD_TYPE=Release && cmake --build `"$BuildDir`" --parallel 4 && ctest --test-dir `"$BuildDir`" --output-on-failure"
cmd.exe /c $cmdLine
if ($LASTEXITCODE -ne 0) {
    throw "ref_model build/test failed ($LASTEXITCODE)"
}
& (Join-Path $BuildDir "tangdeck_ref_cli.exe") selftest
if ($LASTEXITCODE -ne 0) {
    throw "tangdeck_ref_cli selftest failed ($LASTEXITCODE)"
}
