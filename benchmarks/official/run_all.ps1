# Run the official Lua 5.1 suite one module per process, with a timeout.
#
#   powershell -ExecutionPolicy Bypass -File benchmarks/official/run_all.ps1 `
#       -Suite C:\path\to\lua5.1-tests
#
# main.lua is skipped: it launches subprocesses through os.execute, which needs a
# standalone interpreter rather than a library-level VM.

param(
    [Parameter(Mandatory = $true)][string]$Suite,
    [int]$TimeoutSeconds = 60
)

$ErrorActionPreference = "Stop"
$runner = Join-Path $PSScriptRoot "run_official.lua"
$lj = (Get-Command luajit -ErrorAction SilentlyContinue).Source
if (-not $lj) {
    $candidate = Join-Path $env:LOCALAPPDATA "Programs\LuaJIT\bin\luajit.exe"
    if (Test-Path $candidate) { $lj = $candidate }
}
if (-not $lj) { throw "luajit not found" }

$files = @(
    "gc.lua", "db.lua", "calls.lua", "strings.lua", "literals.lua",
    "attrib.lua", "locals.lua", "constructs.lua", "code.lua", "nextvar.lua",
    "pm.lua", "api.lua", "events.lua", "vararg.lua", "closure.lua",
    "errors.lua", "math.lua", "sort.lua", "verybig.lua", "files.lua"
)

$tmp = Join-Path $env:TEMP ("gvm-official-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$stdin = Join-Path $tmp "empty.txt"
Set-Content -Path $stdin -Value "" -Encoding ascii

$env:LUA_TEST_DIR = "."
$env:MAX_INSTRUCTIONS = "50000000"

$passed = 0
$failed = 0
$timeouts = 0
Push-Location $Suite
try {
    foreach ($f in $files) {
        $env:ONLY_FILE = $f
        $out = Join-Path $tmp "out.txt"
        $err = Join-Path $tmp "err.txt"
        $p = Start-Process -FilePath $lj `
            -ArgumentList @("-joff", $runner) `
            -WorkingDirectory $Suite -PassThru -NoNewWindow `
            -RedirectStandardOutput $out -RedirectStandardError $err `
            -RedirectStandardInput $stdin
        if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
            try { $p.Kill() } catch { }
            "TIMEOUT  $f"
            $timeouts++
            continue
        }
        $lines = @()
        if (Test-Path $out) { $lines += Get-Content $out }
        if (Test-Path $err) { $lines += Get-Content $err }
        $verdict = $lines | Where-Object { $_ -match '^\[(PASS|FAIL|COMPILE|MISSING)\]' } | Select-Object -First 1
        if (-not $verdict) { $verdict = ($lines | Select-Object -Last 1) }
        if ($verdict -match '^\[PASS\]') { $passed++ } else { $failed++ }
        $verdict
    }
} finally {
    Pop-Location
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

""
"TOTAL: $passed passed, $failed failed, $timeouts timed out"
