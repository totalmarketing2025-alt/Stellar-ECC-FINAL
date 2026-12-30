# Run only the isolated QA target. One Windows desktop per hosted runner.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('wina', 'winb')][string]$Role)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'A disposable GitHub-hosted Windows runner is required.'
}

$root = Split-Path -Parent $PSScriptRoot
$ready = Join-Path $root 'qa-ready'
$bundle = Join-Path $root 'build/windows/x64/runner/Debug'
$exe = Join-Path $bundle 'stellar_ecc.exe'
if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Missing Windows QA build.' }
if (Test-Path -LiteralPath $ready) { throw 'Refusing to reuse an existing bridge marker.' }
$bridge = $null
$client = $null
try {
    $python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
    $bridge = Start-Process -FilePath $python -ArgumentList @('-u', 'qa/bridge.py', $Role) -NoNewWindow -WorkingDirectory $root -PassThru
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (!(Test-Path -LiteralPath $ready -PathType Leaf)) {
        if ($bridge.WaitForExit(250)) { throw "$Role bridge stopped before startup (exit $($bridge.ExitCode))." }
        if ($timer.Elapsed.TotalSeconds -ge 90) { throw "$Role bridge startup timed out." }
    }
    if ($bridge.HasExited) { throw "$Role bridge stopped before client launch." }

    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $exe
    $info.WorkingDirectory = $bundle
    $info.ArgumentList.Add('--startup')
    $info.UseShellExecute = $false
    # Never forward the artifact service credentials to the Flutter process.
    foreach ($key in 'GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN') {
        [void]$info.Environment.Remove($key)
    }
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $client = [Diagnostics.Process]::Start($info)
    # Drain both pipes concurrently without printing or persisting native logs.
    $stdoutDrain = $client.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
    $stderrDrain = $client.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    Write-Host "$Role QA client started."
    $timer.Restart()
    while (!$bridge.WaitForExit(250)) {
        if ($client.HasExited) { throw "$Role QA client exited early (exit $($client.ExitCode))." }
        if ($timer.Elapsed.TotalSeconds -ge 1000) { throw "$Role exchange exceeded 1000 seconds." }
    }
    if ($bridge.ExitCode -ne 0) { throw "$Role exchange failed (exit $($bridge.ExitCode))." }
    if ($client.HasExited -and $client.ExitCode -ne 0) { throw "$Role QA client failed (exit $($client.ExitCode))." }
    Write-Host "$Role bridge completed successfully."
} finally {
    $cleanupFailed = $false
    foreach ($child in @($client, $bridge)) {
        if ($null -eq $child) { continue }
        try {
            if (!$child.HasExited) {
                try { $child.Kill($true) } catch [InvalidOperationException] {
                    if (!$child.HasExited) { throw }
                }
                if (!$child.WaitForExit(5000)) { $cleanupFailed = $true }
            }
        } catch {
            $cleanupFailed = $true
        } finally {
            $child.Dispose()
        }
    }
    if (Test-Path -LiteralPath $ready -PathType Leaf) { Remove-Item -LiteralPath $ready -Force }
    if ($cleanupFailed) { throw "$Role cleanup failed." }
}
