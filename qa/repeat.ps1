$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Disposable Windows only' }
$check = Get-Content windows/tests/background_smoke.ps1 -Raw
$match = "throw 'The tray Exit command did not terminate Stellar cleanly.'"
if (!$check.Contains($match)) { throw 'Missing native lifecycle assertion' }
$check = $check.Replace($match, @'
if (!$Owner.HasExited) { throw 'Exit timed out after 15s' }
throw ("Tray exit failed, process status 0x{0:X8}" -f $Owner.ExitCode)
'@)
$path = Join-Path $env:RUNNER_TEMP 'lifecycle.ps1'
Set-Content -Path $path -Value $check -Encoding utf8
$bad = 0
$start = Get-Date
for ($i = 1; $i -le 5; $i++) {
    Write-Host "Stellar cycle $i/5"
    pwsh -NoProfile -File $path -Exe 'build/windows/x64/runner/Release/stellar_ecc.exe'
    if ($LASTEXITCODE -ne 0) { $bad++ }
}
Write-Host "Failed cycles $bad/5"
if ($bad -gt 0) {
    Get-WinEvent -FilterHashtable @{LogName='Application'; Id=1000; StartTime=$start} -ErrorAction SilentlyContinue |
      Where-Object { $_.Properties[0].Value -eq 'stellar_ecc.exe' } | ForEach-Object {
        $module = $_.Properties[3].Value
        $code = $_.Properties[6].Value
        if ($module -match '^[\w.-]+$' -and $code -match '^[a-fA-F0-9]+$') {
            Write-Host "Fault in $module ($code)"
        }
      }
    throw "Unclean exit or activation failure in $bad of 5 cycles"
}
