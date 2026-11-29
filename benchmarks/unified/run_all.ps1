# Run the unified GoogiVM benchmark in all modes, sequentially.
# Sequential execution matters: parallel runs compete for the CPU and make the
# numbers meaningless.
#
#   powershell -ExecutionPolicy Bypass -File benchmarks/unified/run_all.ps1
#
# To include FiOne, set these first (see benchmarks/unified/README.md):
#   $env:FIONE_PATH = "C:\tools\FiOne\source.lua"
#   $env:LUAC51     = "C:\tools\luabin\luac51.exe"

$ErrorActionPreference = "Stop"

$root = Resolve-Path (Join-Path $PSScriptRoot "../..")
Push-Location $root
try {
    $lj = (Get-Command luajit -ErrorAction SilentlyContinue).Source
    if (-not $lj) {
        $candidate = Join-Path $env:LOCALAPPDATA "Programs\LuaJIT\bin\luajit.exe"
        if (Test-Path $candidate) { $lj = $candidate }
    }
    if (-not $lj) {
        throw "luajit not found. Install it or put it on PATH."
    }

    Write-Host "== LuaJIT, JIT on =="
    & $lj -jon benchmarks/unified/runner.lua luajit-jit-on

    Write-Host "== LuaJIT, JIT off =="
    & $lj -joff benchmarks/unified/runner.lua luajit-jit-off

    $lua = (Get-Command lua -ErrorAction SilentlyContinue).Source
    $labels = @("luajit-jit-on", "luajit-jit-off")
    if ($lua) {
        Write-Host "== PUC Lua =="
        & $lua benchmarks/unified/runner.lua lua54
        $labels += "lua54"
    } else {
        Write-Host "lua not found; skipping the PUC Lua run."
    }

    Write-Host "== Combined report =="
    & $lj benchmarks/unified/report.lua @labels
} finally {
    Pop-Location
}
