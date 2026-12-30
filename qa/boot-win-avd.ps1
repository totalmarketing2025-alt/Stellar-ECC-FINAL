# Disposable Windows Server 2025 VM. All guest commands are scoped to a fresh
# AVD with the test-specific name. Start it only after enabling the sound fixture.
param([switch]$Prepare, [switch]$Probe, [switch]$Stop)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    [Environment]::OSVersion.Version.Build -ne 26100) { throw 'Disposable Server 2025 guest only.' }
$adb = Join-Path $env:ANDROID_HOME 'platform-tools/adb.exe'
$emulator = Join-Path $env:ANDROID_HOME 'emulator/emulator.exe'
$tools = Join-Path $env:ANDROID_HOME 'cmdline-tools/latest/bin'
$env:ANDROID_AVD_HOME = Join-Path $env:RUNNER_TEMP 'stellar-virtual-sound'
$log = Join-Path $env:ANDROID_AVD_HOME 'probe'
$name = 'stellar_mixed_api35'
$image = 'system-images;android-35;google_apis;x86_64'
function Invoke-Guest {
    & $adb -s emulator-5554 @args
    if ($LASTEXITCODE) { throw 'Android guest command failed.' }
}
if ($Stop) {
    if (Test-Path "$log.active") {
        $id = (Get-Content "$log.active" -Raw).Trim()
        if ($id -eq $name -and ((& $adb -s emulator-5554 emu avd name 2>$null) -contains $name)) {
            & $adb -s emulator-5554 emu kill
        }
    }
    return
}
if ($Prepare) {
    New-Item -Type Directory -Path $env:ANDROID_AVD_HOME | Out-Null
    & "$tools/sdkmanager.bat" $image 'emulator' 'platform-tools' | Out-Null
    if ($LASTEXITCODE) { throw 'Failed to install the guest image.' }
    & $emulator -accel-check
    if ($LASTEXITCODE) { throw 'WHPX hardware acceleration unavailable.' }
    'no' | & "$tools/avdmanager.bat" create avd --name $name --package $image --device pixel_5 | Out-Null
    if ($LASTEXITCODE) { throw 'Failed to create the guest.' }
    $ini = Join-Path $env:ANDROID_AVD_HOME "$name.avd/config.ini"
    $config = @(Get-Content $ini | Where-Object { $_ -notmatch '^hw\.audio(Input|Output)\s*=' })
    Set-Content -LiteralPath $ini -Encoding utf8 -Value ($config + @('hw.audioInput=yes','hw.audioOutput=yes'))
    return
}
& $adb start-server
if ((& $adb devices) -match '^emulator-5554\s') { throw 'Guest port is in use.' }
$flags = "-avd $name -port 5554 -no-boot-anim -no-snapshot -no-metrics -accel on -gpu swiftshader -cores 2 -memory 2560 -camera-front emulated -camera-back emulated"
if ($Probe) { $flags += ' -no-window' }
elseif ($env:STELLAR_AVD_PCM -eq '1') { $flags += ' -no-window -grpc 8554 -grpc-use-token' }
elseif ((& $emulator -help-all 2>&1 | Select-String -SimpleMatch '-allow-host-audio')) {
    $flags += ' -allow-host-audio'
}
$child = Start-Process $emulator -ArgumentList $flags -PassThru -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err"
$timer = [Diagnostics.Stopwatch]::StartNew()
try {
    while ((& $adb -s emulator-5554 shell getprop sys.boot_completed 2>$null) -ne '1') {
        if ($child.HasExited -or $timer.Elapsed.TotalSeconds -ge 350) { throw 'Unable to boot Windows-hosted Android with WHPX.' }
        Start-Sleep 3
    }
    if ((Invoke-Guest emu avd name) -notcontains $name -or (Invoke-Guest shell getprop ro.kernel.qemu) -ne '1' -or
        (Invoke-Guest shell getprop ro.build.version.sdk) -ne '35') { throw 'Unexpected Android client.' }
    Set-Content -LiteralPath "$log.active" -Value $name
    Write-Host "PASS Accelerated Android 15 emulator booted on Windows after $([int]$timer.Elapsed.TotalSeconds) seconds."
    Invoke-Guest shell wm dismiss-keyguard
    Invoke-Guest shell input keyevent 82
    Invoke-Guest shell settings put system screen_off_timeout 1800000
    if ($env:STELLAR_WHPX_CAMERA -eq '10') {
        Invoke-Guest shell wm size 360x720
        Invoke-Guest shell wm density 160
        Write-Host 'Nested display 360x720. Windows virtual webcam 320x240 at 10 fps.'
    } else {
        Invoke-Guest shell wm size 720x1440
        Invoke-Guest shell wm density 300
    }
    if (!$Probe) {
        Invoke-Guest install -t build/app/outputs/flutter-apk/app-debug.apk
        foreach ($permission in 'RECORD_AUDIO','CAMERA','POST_NOTIFICATIONS','BLUETOOTH_CONNECT') {
            Invoke-Guest shell pm grant ecc.stellar.app "android.permission.$permission"
        }
        Invoke-Guest logcat -c
    }
    if (!$Probe) {
        Invoke-Guest shell svc bluetooth disable
        & $adb -s emulator-5554 shell cmd media_session volume --stream 0 --set 5 | Out-Null
        & $adb -s emulator-5554 shell cmd media_session volume --stream 3 --set 12 | Out-Null
    }
    $action = if ($env:STELLAR_AVD_PCM -eq '1') { 'hostmicoff' } else { 'hostmicon' }
    $status = Invoke-Guest emu avd $action
    if ($status -match 'KO|unknown|error|unsupported') { throw 'Emulator did not enable the virtual input.' }
    Write-Host 'PASS AVD host input command.'
} catch {
    Get-Content "$log.err","$log.out" -ErrorAction SilentlyContinue |
        Select-String -Pattern 'WHPX|hypervisor|acceleration|FATAL|ERROR|audio|PANIC' | Select-Object -Last 12 |
        ForEach-Object { Write-Host ($_.Line -replace '[^ ]*[\\/:][^ ]*', '[value]') }
    throw
} finally {
    if ($Probe -and !$child.HasExited) {
        if (Test-Path "$log.active") { & $adb -s emulator-5554 emu kill }
        elseif (!$child.HasExited) { $child.Kill($true) }
    }
}
