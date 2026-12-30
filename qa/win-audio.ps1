# Disposable hosted runner only. Never alter driver-signing rules, certificate
# stores, device defaults, or microphone privacy settings. No driver in Stellar.
[CmdletBinding()]
param([switch]$DriverOnly, [switch]$Media, [switch]$Android)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or [Environment]::OSVersion.Version.Build -notin 20348, 26100) {
    throw 'Only for disposable Windows Server 2022/2025 x64 GitHub-hosted runners.'
}
if (($DriverOnly -and $Media) -or ($Android -and !$Media)) { throw 'Invalid test options.' }
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Hosted administrator required.' }
$root = Split-Path -Parent $PSScriptRoot
$work = Join-Path $env:RUNNER_TEMP ('stellar-sound-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$msi = Join-Path $work 'sar.msi'
$url = 'https://github.com/eiz/SynchronousAudioRouter/releases/download/v0.14.0/SynchronousAudioRouter-0.14.0.433-x64.msi'
$sha = 'cc3a22c972927ce7c0773118d79ef2e0369b700d12607aebc77959c552255de6'
$driver = Join-Path $env:WINDIR 'System32\drivers\SynchronousAudioRouter.sys'
if ((Test-Path -LiteralPath $driver) -or (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\SynchronousAudioRouter')) {
    throw 'Refusing an existing driver installation.'
}

function Invoke-RouterMsi([string]$Operation) {
    $params = @($Operation, ('"' + $msi + '"'), '/qn', '/norestart', 'REQUIREADMINUSER=Admin',
        '/L*v', ('"' + (Join-Path $work 'installer.log') + '"'))
    $child = Start-Process -FilePath "$env:WINDIR\System32\msiexec.exe" -ArgumentList $params -PassThru
    try {
        if (!$child.WaitForExit(135000)) {
            if (!$child.HasExited) { $child.Kill($true) }
            throw 'Audio MSI operation timed out.'
        }
        if ($child.ExitCode -ne 0) { throw "Audio MSI $Operation failed with code $($child.ExitCode)." }
    } finally { $child.Dispose() }
}

function Invoke-StellarAudioProbe {
    $ready = Join-Path $root 'win-audio-ready'
    $stop = Join-Path $root 'win-audio-stop'
    if ((Test-Path -LiteralPath $ready) -or (Test-Path -LiteralPath $stop)) {
        throw 'Stale Windows audio markers.'
    }
    $python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
    $options = @('-u', 'qa/win-audio.py')
    if ($Media) { $options += '--media' }
    $child = Start-Process -FilePath $python -ArgumentList $options -WorkingDirectory $root -NoNewWindow -PassThru
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $ready -PathType Leaf)) {
            if ($child.WaitForExit(200)) { throw "Windows audio probe stopped (exit $($child.ExitCode))." }
            if ($timer.Elapsed.TotalSeconds -gt 90) { throw 'Windows audio probe readiness timed out.' }
        }
        if ($Android) {
            & (Join-Path $PSScriptRoot 'boot-win-avd.ps1')
            if ($child.HasExited) { throw "Windows audio stopped during Android boot (exit $($child.ExitCode))." }
        }
        if ($Media) { & (Join-Path $PSScriptRoot 'media.ps1') -Android:$Android }
    } finally {
        try {
            if (!$child.HasExited) { [IO.File]::WriteAllText($stop, 'stop') }
            if (!$child.WaitForExit(12000)) {
                if (!$child.HasExited) { $child.Kill($true) }
                throw 'Windows audio probe shutdown timed out.'
            }
            $status = $child.ExitCode
        } finally {
            $child.Dispose()
            foreach ($path in $ready, $stop) {
                if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -Force -LiteralPath $path }
            }
        }
    }
    if ($status -ne 0) { throw "Windows audio verification failed (exit $status)." }
}

$installed = $false
try {
    Invoke-WebRequest -Uri $url -OutFile $msi -TimeoutSec 60 -MaximumRetryCount 2
    if ((Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash -ne $sha) { throw 'Audio MSI digest mismatch.' }
    $sig = Get-AuthenticodeSignature -LiteralPath $msi
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Itty Bitty Binaries') {
        throw "Unverified audio MSI or publisher ($($sig.Status))."
    }
    Write-Host 'PASS SAR 0.14.0 MSI hash and publisher signature.'
    foreach ($name in 'AudioEndpointBuilder', 'Audiosrv') {
        $svc = Get-Service -Name $name
        if ($svc.StartType -eq 'Disabled') { Set-Service -Name $name -StartupType Manual }
        Start-Service -Name $name
    }
    Invoke-RouterMsi '/i'
    $installed = $true
    $started = $false
    for ($i = 0; $i -lt 20; $i++) {
        $service = Get-CimInstance Win32_SystemDriver -Filter "Name='SynchronousAudioRouter'"
        if ($service -and $service.State -eq 'Running') { $started = $true; break }
        Start-Sleep -Seconds 1
    }
    if (!$started) { throw 'SAR driver did not start under normal Windows signing policy.' }
    $signature = Get-AuthenticodeSignature -LiteralPath $driver
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft Windows (Hardware Compatibility Publisher|Third Party Component CA|Publisher)|CN=Microsoft Windows,') {
        throw "Missing valid Microsoft driver signature ($($signature.Status))."
    }
    Write-Host 'PASS Signed SAR kernel driver active without restart.'
    if (!$DriverOnly) {
        Invoke-StellarAudioProbe
    }
} finally {
    if ($installed) { Invoke-RouterMsi '/x' }
}
