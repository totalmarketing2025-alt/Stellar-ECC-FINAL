# Both Windows QA clients use the isolated test build. The caller owns the AVD.
[CmdletBinding()]
param([switch]$Android)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'A disposable GitHub-hosted Windows runner is required.'
}

$root = Split-Path -Parent $PSScriptRoot
$bundle = Join-Path $root 'build/windows/x64/runner/Debug'
$exe = Join-Path $bundle 'stellar_ecc.exe'
$ready = Join-Path $root 'media-ready'
$joined = Join-Path $root 'alice-ready'
$report = Join-Path $root 'qa-results/media.json'
$python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
$serverArgs = @('-u', 'qa/media_server.py', '--require', 'voice_initial',
    '--require', 'video_initial', '--require', 'decline_cleanup')
if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Missing Windows media QA build.' }
foreach ($marker in $ready, $joined) {
    if (Test-Path -LiteralPath $marker) { throw 'Stale media startup marker.' }
}
if ($Android) {
    $adb = Join-Path $env:ANDROID_HOME 'platform-tools/adb.exe'
    if (!(Test-Path -LiteralPath $adb -PathType Leaf)) { throw 'Missing Android platform tools.' }
    if (!(Test-Path -LiteralPath (Join-Path $root 'ice.json') -PathType Leaf)) { throw 'Missing Android ICE configuration.' }
    $serverArgs += @('--ice', 'ice.json')
}

$timer = [Diagnostics.Stopwatch]::StartNew()
$server = $null
$clients = [Collections.Generic.List[Diagnostics.Process]]::new()
$reverse = $false
$launched = $false

function New-MediaProcessInfo([string]$File, [string]$Directory, [string[]]$Arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $File
    $info.WorkingDirectory = $Directory
    $info.UseShellExecute = $false
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    foreach ($key in 'GH_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN') {
        [void]$info.Environment.Remove($key)
    }
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    return $info
}

function Start-WindowsMediaClient {
    $info = New-MediaProcessInfo $exe $bundle @('--startup')
    $client = [Diagnostics.Process]::Start($info)
    $clients.Add($client)
    # Native WebRTC diagnostics may contain SDP and local addresses.
    [void]$client.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
    [void]$client.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    Write-Host "Windows media client $($clients.Count) started."
}

function Assert-MediaClients([switch]$Completing) {
    if ($timer.Elapsed.TotalSeconds -ge 420) { throw 'Media test exceeded 420 seconds.' }
    foreach ($client in $clients) {
        if ($client.HasExited -and (!$Completing -or $client.ExitCode -ne 0)) {
            throw "Windows media client exited early (exit $($client.ExitCode))."
        }
    }
}

function Wait-MediaMarker([string]$Path, [string]$Stage) {
    while (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        Assert-MediaClients
        if ($server.WaitForExit(250)) { throw "Media server stopped during $Stage (exit $($server.ExitCode))." }
    }
    Assert-MediaClients
    if ($server.HasExited) { throw "Media server exited during $Stage (exit $($server.ExitCode))." }
}

function Invoke-MediaDevice([string[]]$Command, [switch]$Cleanup) {
    $limit = if ($Cleanup) { 5000 } else { [Math]::Min(60000L, 420000L - $timer.ElapsedMilliseconds) }
    if ($limit -le 0) { throw 'Media deadline exceeded.' }
    $info = New-MediaProcessInfo $adb $root (@('-s', 'emulator-5554') + $Command)
    $proc = [Diagnostics.Process]::Start($info)
    try {
        $output = $proc.StandardOutput.ReadToEndAsync()
        [void]$proc.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (!$proc.WaitForExit([int]$limit)) { throw 'ADB operation timed out.' }
        if ($proc.ExitCode -ne 0) { throw "ADB operation failed (exit $($proc.ExitCode))." }
        if (!$output.Wait(2000)) { throw 'ADB response timed out.' }
        return $output.GetAwaiter().GetResult().Trim()
    } finally {
        if (!$proc.HasExited) { $proc.Kill($true) }
        $proc.Dispose()
    }
}

try {
    # media_server.py emits only test progress and sanitized results.
    $server = Start-Process -FilePath $python -ArgumentList $serverArgs -NoNewWindow -WorkingDirectory $root -PassThru
    Wait-MediaMarker $ready 'server startup'
    Start-WindowsMediaClient
    Wait-MediaMarker $joined 'first client registration'
    if ($Android) {
        if ((Invoke-MediaDevice @('shell', 'getprop', 'ro.kernel.qemu')) -ne '1') { throw 'Expected a local emulator.' }
        [void](Invoke-MediaDevice @('reverse', '--no-rebind', 'tcp:18782', 'tcp:18782'))
        $reverse = $true
        $launched = $true
        # Android's am start -W may report a cold-start timeout while the
        # debug Flutter engine is loading under WHPX. The call broker still
        # requires the client's registration, platform and all measurements.
        $launch = Invoke-MediaDevice @('shell', 'am', 'start', '-n', 'ecc.stellar.app/.MainActivity')
        if ($launch -match '(?im)^Error|Exception') { throw 'Android rejected the activity.' }
        $seen = $false
        for ($i = 0; $i -lt 30; $i++) {
            Assert-MediaClients
            $running = Invoke-MediaDevice @('shell', 'ps', '-A', '-o', 'NAME')
            if ($running -match '(?m)^\s*ecc\.stellar\.app\s*
    } else {
        Start-WindowsMediaClient
    }
    # A client may exit successfully just before the server finishes closing its tracks.
    while (!$server.WaitForExit(250)) { Assert-MediaClients -Completing }
    if ($server.ExitCode -ne 0) { throw "Media verification failed (exit $($server.ExitCode))." }
    Assert-MediaClients -Completing
    if (!(Test-Path -LiteralPath $report -PathType Leaf) -or (Get-Item -LiteralPath $report).Length -lt 2) {
        throw 'Missing media test results.'
    }
    $result = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json
    if ($result.ok -ne $true -or $result.done.Count -ne 2) { throw 'Incomplete media test results.' }
    Write-Host 'Required media scenarios completed.'
} finally {
    $cleanupFailed = $false
    if ($launched) {
        try { [void](Invoke-MediaDevice @('shell', 'am', 'force-stop', 'ecc.stellar.app') -Cleanup) }
        catch { $cleanupFailed = $true }
    }
    if ($reverse) {
        try { [void](Invoke-MediaDevice @('reverse', '--remove', 'tcp:18782') -Cleanup) }
        catch { $cleanupFailed = $true }
    }
    foreach ($child in ($clients.ToArray() + @($server))) {
        if ($null -eq $child) { continue }
        try {
            if (!$child.HasExited) {
                try { $child.Kill($true) } catch [InvalidOperationException] { if (!$child.HasExited) { throw } }
                if (!$child.WaitForExit(5000)) { $cleanupFailed = $true }
            }
        } catch {
            $cleanupFailed = $true
        } finally {
            $child.Dispose()
        }
    }
    foreach ($marker in $ready, $joined) {
        if (Test-Path -LiteralPath $marker -PathType Leaf) { Remove-Item -LiteralPath $marker -Force }
    }
    if ($cleanupFailed) { throw 'Media process cleanup failed.' }
}
) { $seen = $true; break }
            Start-Sleep -Seconds 1
        }
        if (!$seen) { throw 'Application process not found.' }
        Write-Host 'Android process started. Awaiting registration.'
    } else {
        Start-WindowsMediaClient
    }
    # A client may exit successfully just before the server finishes closing its tracks.
    while (!$server.WaitForExit(250)) { Assert-MediaClients -Completing }
    if ($server.ExitCode -ne 0) { throw "Media verification failed (exit $($server.ExitCode))." }
    Assert-MediaClients -Completing
    if (!(Test-Path -LiteralPath $report -PathType Leaf) -or (Get-Item -LiteralPath $report).Length -lt 2) {
        throw 'Missing media test results.'
    }
    $result = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json
    if ($result.ok -ne $true -or $result.done.Count -ne 2) { throw 'Incomplete media test results.' }
    Write-Host 'Required media scenarios completed.'
} finally {
    $cleanupFailed = $false
    if ($launched) {
        try { [void](Invoke-MediaDevice @('shell', 'am', 'force-stop', 'ecc.stellar.app') -Cleanup) }
        catch { $cleanupFailed = $true }
    }
    if ($reverse) {
        try { [void](Invoke-MediaDevice @('reverse', '--remove', 'tcp:18782') -Cleanup) }
        catch { $cleanupFailed = $true }
    }
    foreach ($child in ($clients.ToArray() + @($server))) {
        if ($null -eq $child) { continue }
        try {
            if (!$child.HasExited) {
                try { $child.Kill($true) } catch [InvalidOperationException] { if (!$child.HasExited) { throw } }
                if (!$child.WaitForExit(5000)) { $cleanupFailed = $true }
            }
        } catch {
            $cleanupFailed = $true
        } finally {
            $child.Dispose()
        }
    }
    foreach ($marker in $ready, $joined) {
        if (Test-Path -LiteralPath $marker -PathType Leaf) { Remove-Item -LiteralPath $marker -Force }
    }
    if ($cleanupFailed) { throw 'Media process cleanup failed.' }
}
