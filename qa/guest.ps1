# Launch an ephemeral AVD while the matching Windows and Android test targets build.
param([switch]$Boot)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Disposable Windows only' }
$adb = "$env:ANDROID_HOME\platform-tools\adb.exe"
$env:ANDROID_AVD_HOME = "$env:RUNNER_TEMP\stellar-android"
$state = "$env:RUNNER_TEMP\guest-pid"
if ($Boot) {
    New-Item -Type Directory -Path $env:ANDROID_AVD_HOME | Out-Null
    $tools = "$env:ANDROID_HOME\cmdline-tools\latest\bin"
    $image = 'system-images;android-27;default;x86_64'
    & "$tools\sdkmanager.bat" $image 'emulator' 'platform-tools' | Out-Null
    if ($LASTEXITCODE) { throw 'SDK image unavailable' }
    'no' | & "$tools\avdmanager.bat" create avd --name stellarwin --package $image --device 'pixel_2'
    if ($LASTEXITCODE) { throw 'Failed to prepare AVD' }
    & $adb start-server
    $env:ANDROID_I_WANT_MY_TCG = 'yes'
    $log = "$env:RUNNER_TEMP\guest"
    $emulator = "$env:ANDROID_HOME\emulator\emulator.exe"
    $argsList = '-avd stellarwin -port 5554 -no-window -noaudio -no-boot-anim -no-snapshot -no-metrics -gpu swiftshader -cores 1 -memory 2048 -skin 320x480 -accel off -camera-front emulated -camera-back emulated'
    $avd = Start-Process $emulator -ArgumentList $argsList -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err" -PassThru
    Set-Content $state $avd.Id
    exit 0
}
function Invoke-StellarAdb {
    & $adb -s emulator-5554 @args
    if ($LASTEXITCODE -ne 0) { throw 'Android guest command failed' }
}
$turn = $null
$verified = $false
try {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ((& $adb -s emulator-5554 shell getprop sys.boot_completed 2>$null) -ne '1') {
        if ($timer.Elapsed.TotalSeconds -gt 760) { throw 'Guest boot timeout' }
        Start-Sleep 5
    }
    if ((Invoke-StellarAdb shell getprop ro.kernel.qemu) -ne '1' -or
        (Invoke-StellarAdb shell getprop ro.build.version.sdk) -ne '27' -or
        (Invoke-StellarAdb emu avd name)[0] -ne 'stellarwin') { throw 'Incorrect emulator' }
    $verified = $true
    Invoke-StellarAdb shell wm dismiss-keyguard
    Invoke-StellarAdb shell input keyevent 82
    Invoke-StellarAdb shell settings put system screen_off_timeout 1200000
    Invoke-StellarAdb install -t build/app/outputs/flutter-apk/app-debug.apk
    foreach ($perm in 'RECORD_AUDIO','CAMERA') {
        Invoke-StellarAdb shell pm grant ecc.stellar.app "android.permission.$perm"
    }
    $turn = Start-Process "$env:RUNNER_TEMP\turn.exe" -PassThru -WorkingDirectory $PWD
    for ($i = 0; $i -lt 60 -and !(Test-Path 'ice.json'); $i++) {
        if ($turn.HasExited) { throw "TURN startup error $($turn.ExitCode)" }
        Start-Sleep -Milliseconds 150
    }
    ./qa/media.ps1 -Android
} finally {
    if ($null -ne $turn -and !$turn.HasExited) { $turn.Kill() }
    if (Test-Path 'ice.json') { Remove-Item -LiteralPath 'ice.json' }
    if ($verified) { & $adb -s emulator-5554 emu kill }
}
