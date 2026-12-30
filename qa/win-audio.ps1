# Disposable hosted runner only. Never alter driver-signing rules, certificate
# stores, device defaults or managed policy. Standard mic consent exists only
# for the test and only with the synthetic source as the sole active input.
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

function Assert-MicrophonePolicy {
    foreach ($path in 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy',
            'HKCU:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy',
            'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Privacy') {
        if (!(Test-Path -LiteralPath $path)) { continue }
        $registry = Get-Item -LiteralPath $path
        foreach ($name in $registry.GetValueNames()) {
            if ($name -notmatch 'Microphone') { continue }
            $setting = $registry.GetValue($name)
            if ($name -eq 'LetAppsAccessMicrophone' -and $setting -in 0, 1) { continue }
            if ($name -match 'ForceDenyUnsigned$' -and $setting -eq 0) { continue }
            throw 'Managed microphone setting detected. Test cannot change it.'
        }
    }
    Write-Host 'PASS No restrictive microphone policy detected.'
}

function Enable-TestInput {
    Assert-MicrophonePolicy
    $base = 'SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
    $paths = [ordered]@{
        Device = "HKLM:\$base"
        User = "HKCU:\$base"
        Desktop = "HKCU:\$base\NonPackaged"
    }
    foreach ($scope in $paths.Keys) {
        $path = $paths[$scope]
        $exists = Test-Path -LiteralPath $path
        $value = $null
        if ($exists) {
            $key = Get-Item -LiteralPath $path
            $value = $key.GetValue('Value')
            if ($null -ne $value -and ($key.GetValueKind('Value') -ne 'String' -or
                    $value -notin 'Allow', 'Deny', 'Prompt')) { throw 'Unknown microphone setting.' }
        }
        $previous = if ($null -eq $value) { 'unspecified' } else { $value }
        Write-Host "Virtual input consent $scope = $previous."
        if ($value -eq 'Allow') { continue }
        $saved.Add([pscustomobject]@{ Path=$path; Scope=$scope; Existed=$exists; Value=$value })
        if (!$exists) { [void](New-Item -Path $path -Force) }
        [void](New-ItemProperty -LiteralPath $path -Name Value -PropertyType String -Value Allow -Force)
        if ((Get-ItemPropertyValue -LiteralPath $path -Name Value) -ne 'Allow') {
            throw 'Virtual input consent was not applied.'
        }
        Write-Host "Temporary virtual microphone opt-in for $scope."
    }
}

function Restore-TestInput {
    $failed = $false
    for ($index = $saved.Count - 1; $index -ge 0; $index--) {
        $old = $saved[$index]
        try {
            if ($null -ne $old.Value) {
                [void](New-ItemProperty -LiteralPath $old.Path -Name Value -PropertyType String -Value $old.Value -Force)
            } elseif (Test-Path -LiteralPath $old.Path) {
                $key = Get-Item -LiteralPath $old.Path
                if ($key.GetValueNames() -contains 'Value') {
                    Remove-ItemProperty -LiteralPath $old.Path -Name Value
                }
                # Preserve any usage metadata Windows created during the test.
                if (!$old.Existed -and !$key.SubKeyCount -and !$key.ValueCount) {
                    Remove-Item -LiteralPath $old.Path
                }
            }
            if ((Test-Path -LiteralPath $old.Path) -and
                    (Get-Item -LiteralPath $old.Path).GetValue('Value') -ne $old.Value) {
                throw 'Consent state mismatch.'
            }
            Write-Host "Restored microphone setting for $($old.Scope)."
        } catch {
            $failed = $true
            Write-Warning "Failed restoring $($old.Scope) microphone setting."
        }
    }
    if ($failed) { throw 'Virtual microphone consent cleanup failed.' }
}

function Invoke-StellarAudioProbe {
    $saved = [Collections.Generic.List[object]]::new()
    $endpoints = Join-Path $root 'win-audio-endpoints'
    $consent = Join-Path $root 'win-audio-consent'
    $ready = Join-Path $root 'win-audio-ready'
    $stop = Join-Path $root 'win-audio-stop'
    foreach ($marker in $ready, $stop, $endpoints, $consent) {
        if (Test-Path -LiteralPath $marker) { throw 'Stale Windows audio markers.' }
    }
    $python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
    $probe = Join-Path $PSScriptRoot 'win-audio.py'
    & $python $probe --assert-empty
    if ($LASTEXITCODE) { throw 'Expected an isolated VM without microphones.' }
    $options = @('-u', 'qa/win-audio.py')
    if ($Media) { $options += '--media' }
    $child = Start-Process -FilePath $python -ArgumentList $options -WorkingDirectory $root -NoNewWindow -PassThru
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $ready -PathType Leaf)) {
            if ($child.WaitForExit(200)) { throw "Windows audio probe stopped (exit $($child.ExitCode))." }
            if ((Test-Path -LiteralPath $endpoints) -and !(Test-Path -LiteralPath $consent)) {
                & $python $probe --assert-input
                if ($LASTEXITCODE -or $child.HasExited) { throw 'Unverified virtual input.' }
                Enable-TestInput
                [IO.File]::WriteAllText($consent, 'checked')
            }
            if ($timer.Elapsed.TotalSeconds -gt 90) { throw 'Windows audio probe readiness timed out.' }
        }
        if ($Android) {
            & (Join-Path $PSScriptRoot 'boot-win-avd.ps1')
            & $python $probe --assert-input
            if ($LASTEXITCODE) { throw 'Unexpected input device after guest startup.' }
            if ($child.HasExited) { throw "Windows audio stopped during Android boot (exit $($child.ExitCode))." }
        }
        $pipe = $null
        $stopAvdPcm = Join-Path $root 'avd-pcm-stop'
        $readyAvdPcm = Join-Path $root 'avd-pcm-ready'
        try {
            if ($Android -and $env:STELLAR_AVD_PCM -eq '1') {
                if ((Test-Path $stopAvdPcm) -or (Test-Path $readyAvdPcm)) { throw 'Stale AVD markers.' }
                $pipe = Start-Process $python -ArgumentList @('-u','qa/android_pcm.py') -NoNewWindow -PassThru -WorkingDirectory $root
                $wait = [Diagnostics.Stopwatch]::StartNew()
                while (!(Test-Path $readyAvdPcm)) {
                    if ($pipe.WaitForExit(200) -or $wait.Elapsed.TotalSeconds -gt 30) {
                        throw 'Emulator input did not start.'
                    }
                }
            }
            if ($Media) { & (Join-Path $PSScriptRoot 'media.ps1') -Android:$Android }
        } finally {
            if ($null -ne $pipe) {
                [IO.File]::WriteAllText($stopAvdPcm, 'stop')
                if (!$pipe.WaitForExit(10000)) { $pipe.Kill($true); throw 'Emulator audio shutdown timed out.' }
                $pipeResult = $pipe.ExitCode
                $pipe.Dispose()
                Remove-Item $stopAvdPcm,$readyAvdPcm -ErrorAction SilentlyContinue
                if ($pipeResult) { throw 'Emulated microphone or speaker failed.' }
            }
        }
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
            Restore-TestInput
            foreach ($path in $ready, $stop, $endpoints, $consent) {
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
