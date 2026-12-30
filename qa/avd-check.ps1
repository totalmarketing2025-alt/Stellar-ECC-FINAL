# Diagnostic only. The standard Android peer uses its own Linux KVM host.
$ErrorActionPreference = "Stop"
if (!$IsWindows -or $env:RUNNER_ENVIRONMENT -ne "github-hosted") { throw 'Hosted VM required' }
$sdk = $env:ANDROID_HOME
$tools = "$sdk\cmdline-tools\latest\bin"
$env:ANDROID_AVD_HOME = "$env:RUNNER_TEMP\stellar-android"
New-Item -Type Directory -Path $env:ANDROID_AVD_HOME | Out-Null
$image = 'system-images;android-30;default;x86_64'
& "$tools\sdkmanager.bat" $image 'emulator' 'platform-tools' | Out-Null
if ($LASTEXITCODE) { throw 'SDK image unavailable' }
'no' | & "$tools\avdmanager.bat" create avd --name stellarwin --package $image --device 'pixel_2'
if ($LASTEXITCODE) { throw 'Failed to prepare AVD' }
$adb = "$sdk\platform-tools\adb.exe"
$exe = "$sdk\emulator\emulator.exe"
& $adb start-server
& $exe -accel-check
$env:ANDROID_I_WANT_MY_TCG = "yes"
$mode = 'off'
Write-Host "Testing Android host with acceleration $mode"
$log = "$env:RUNNER_TEMP\guest"
$avd = Start-Process $exe -ArgumentList "-avd stellarwin -port 5554 -no-window -noaudio -no-boot-anim -no-snapshot -no-metrics -gpu swiftshader -cores 1 -memory 2048 -skin 480x800 -accel $mode -camera-front emulated" -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err" -PassThru
$watch = [Diagnostics.Stopwatch]::StartNew()
try {
    while (!$avd.HasExited -and $watch.Elapsed.TotalSeconds -lt 780) {
        Start-Sleep 5
        $boot = & $adb -s emulator-5554 shell getprop sys.boot_completed 2>$null
        if ($boot -eq '1') {
            Write-Host "PASS booted disposable Android on Windows in $($watch.Elapsed.TotalSeconds)s"
            exit 0
        }
    }
    Get-Content "$log.out","$log.err" | Select-String 'accel|emulation|HAXM|ERROR|PANIC|WHPX|Hypervisor' | Select-Object -Last 12
    throw "No local Android guest on this Windows host. Use the independent Android runner."
} finally {
    if (!$avd.HasExited) { & $adb -s emulator-5554 emu kill 2>$null; if (!$avd.WaitForExit(6000)) { $avd.Kill() } }
}
