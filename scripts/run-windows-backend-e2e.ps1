# End-to-end suite for the Windows Rust backend (windows/src-tauri/src/e2e.rs)
# against two local fake S3 servers. PowerShell twin of
# run-windows-backend-e2e.sh, used by CI. Extra arguments go to the test
# binary, e.g. a test name filter.
Set-Location (Split-Path -Parent $PSScriptRoot)

$python = if ($env:PYTHON) { $env:PYTHON }
    elseif (Get-Command python -ErrorAction SilentlyContinue) { 'python' }
    else { 'python3' }
$logDir = Join-Path ([IO.Path]::GetTempPath()) ("bm-win-e2e-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $logDir | Out-Null
$testLog = Join-Path $logDir 'cargo-test.log'

# A short part delay turns on the fake's large-cancel/ timing (part 1 fast,
# later parts held for seconds), which the cancel and pause tests rely on.
$env:FAKE_MULTIPART_DELAY = '0.01'
$env:PYTHONUNBUFFERED = '1'
$servers = foreach ($n in 1, 2) {
    Start-Process -FilePath $python -ArgumentList 'scripts/fake_s3.py', '0' -NoNewWindow -PassThru `
        -RedirectStandardOutput (Join-Path $logDir "server-$n.log") `
        -RedirectStandardError (Join-Path $logDir "server-$n.err")
}
# Hold the handles so ExitCode is still readable after a server exits.
foreach ($server in $servers) { $null = $server.Handle }

function Get-Port([int] $n) {
    $match = Get-Content (Join-Path $logDir "server-$n.log") -ErrorAction SilentlyContinue |
        Select-String 'LISTENING (\d+)' | Select-Object -Last 1
    if ($match) { $match.Matches[0].Groups[1].Value }
}

function Show-ServerLogs {
    foreach ($n in 1, 2) {
        Write-Host "--- fake S3 server $n log ---"
        Get-Content (Join-Path $logDir "server-$n.log"), (Join-Path $logDir "server-$n.err") -ErrorAction SilentlyContinue
    }
}

$status = 1
try {
    $port1 = $null
    $port2 = $null
    for ($i = 0; $i -lt 300 -and -not ($port1 -and $port2); $i++) {
        $port1 = Get-Port 1
        $port2 = Get-Port 2
        if (-not ($port1 -and $port2)) { Start-Sleep -Milliseconds 100 }
    }
    if (-not ($port1 -and $port2)) {
        Write-Host 'Fake S3 servers did not start.'
        Show-ServerLogs
        exit 1
    }

    $env:BM_E2E_ENDPOINT = "http://127.0.0.1:$port1"
    $env:BM_E2E_ENDPOINT2 = "http://127.0.0.1:$port2"
    $env:NO_PROXY = '127.0.0.1,localhost'
    Write-Host "Fake S3 servers on ports $port1 and $port2"

    $started = Get-Date
    # Test results go to stdout (kept for the summary); build output and
    # failure details stay on stderr, straight to the console.
    cargo test --manifest-path windows/src-tauri/Cargo.toml --lib e2e:: -- --ignored --test-threads=1 @args |
        Tee-Object -FilePath $testLog
    $status = $LASTEXITCODE
    $elapsed = [int]((Get-Date) - $started).TotalSeconds
    foreach ($server in $servers) {
        if ($server.HasExited) {
            Write-Host "Fake S3 server (pid $($server.Id)) stopped during the tests, exit status $($server.ExitCode)."
            $status = 1
        }
    }

    Write-Host ''
    Write-Host '=== Windows backend E2E summary ==='
    Get-Content $testLog | Select-String '^test e2e::.* \.\.\. ' | ForEach-Object { '  ' + ($_.Line -replace '^test e2e::', '') }
    Get-Content $testLog | Select-String '^test result:' | Where-Object { $_.Line -notmatch ' 0 passed; 0 failed' } | ForEach-Object { $_.Line }
    Write-Host "  exit status $status after ${elapsed}s"
    if ($status -ne 0) { Show-ServerLogs }
}
finally {
    $servers | Stop-Process -Force -ErrorAction SilentlyContinue
    $servers | Wait-Process -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $logDir -ErrorAction SilentlyContinue
}
exit $status
