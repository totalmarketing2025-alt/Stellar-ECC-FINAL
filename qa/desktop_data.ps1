# Disposable hosted Windows runner only. No connection to real Stellar services.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run this offline storage probe in a clean GitHub-hosted Windows VM.'
}
$root = Split-Path -Parent $PSScriptRoot
$bundle = Join-Path $root 'build/windows/x64/runner/Debug'
$exe = Join-Path $bundle 'stellar_ecc.exe'
if (!(Test-Path $exe -PathType Leaf)) { throw 'Missing Windows debug storage client.' }
$temp = Join-Path $env:RUNNER_TEMP ("stellar-data-" + [guid]::NewGuid().ToString('N'))
[void](New-Item -Path $temp -ItemType Directory)
$out = Join-Path $root 'qa-results'
[void](New-Item -Path $out -ItemType Directory -Force)
$checks = [ordered]@{}
$completed = $false

function Invoke-StorageProbe([string]$Phase) {
    $status = Join-Path $temp "$Phase.json"
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $exe
    $start.WorkingDirectory = $bundle
    $start.UseShellExecute = $false
    $start.ArgumentList.Add('--startup')
    foreach ($key in 'GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN') {
        [void]$start.Environment.Remove($key)
    }
    $start.Environment['QA_LOCAL_ROOT'] = $temp
    $start.Environment['QA_PHASE'] = $Phase
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $client = [Diagnostics.Process]::Start($start)
    try {
        [void]$client.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        [void]$client.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $status -PathType Leaf)) {
            if ($client.WaitForExit(200)) { throw "$Phase client exited too early ($($client.ExitCode))." }
            if ($timer.Elapsed.TotalSeconds -ge 180) { throw "$Phase timed out." }
        }
        $packet = Get-Content -LiteralPath $status -Raw | ConvertFrom-Json -AsHashtable
        if ($packet.phase -ne $Phase) { throw 'Wrong phase returned.' }
        foreach ($entry in $packet.checks.GetEnumerator()) {
            if ($entry.Key -cnotmatch '^[a-z0-9_]{1,64}$' -or $entry.Value -isnot [bool] -or $checks.Contains($entry.Key)) {
                throw 'Invalid or duplicate test name or result.'
            }
            $checks[$entry.Key] = $entry.Value
        }
        if ($packet.error) { throw "Windows storage failure in $Phase at $($packet.error)" }
        if (!$packet.checks.Count) { throw "No $Phase checks." }
        Write-Host "$Phase completed $($packet.checks.Count) checks."
    } finally {
        # Force a real crash boundary, without the normal app shutdown callbacks.
        try {
            if (!$client.HasExited) { $client.Kill($true) }
            if (!$client.WaitForExit(10000)) { throw "Could not stop $Phase process." }
        } finally { $client.Dispose() }
    }
}

try {
    Invoke-StorageProbe 'seed'
    Start-Sleep -Seconds 13
    Invoke-StorageProbe 'verify'
    foreach ($key in 'pin_initial_0','file_roundtrip_after_restart','timed_cannot_reopen',
        'history_reply_relinked','offline_queue_retained','story_reopen','correct_pin_accepted',
        'persisted_group_members','search_after_restart','receipt_visible','relock') {
        if (!$checks.Contains($key)) { throw "Missing $key" }
    }
    $completed = $true
} finally {
    $failed = @($checks.Keys | Where-Object { !$checks[$_] })
    $result = [ordered]@{
        complete = $completed
        ok = ($completed -and $failed.Count -eq 0)
        total = $checks.Count
        passed = ($checks.Count - $failed.Count)
        failed = $failed
        checks = $checks
    }
    $result | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 (Join-Path $out 'desktop-data.json')
    Write-Host "Windows storage $($result.passed)/$($result.total) checks passed. Failures $($failed -join ', ')"
    Remove-Item -LiteralPath $temp -Recurse -Force
}
if (!$result.ok) { throw 'Offline storage assertions failed.' }
