#!/usr/bin/env bash
# Runs only on a newly created, isolated Actions emulator. Never target a connected device.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
[[ "$API" =~ ^(29|30|31|33|34|35|36)$ ]]
export ANDROID_USER_HOME="$RUNNER_TEMP/stellar-android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
mkdir -p "$ANDROID_AVD_HOME"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
image="system-images;android-$API;google_apis;x86_64"
sudo chown "$(id -un)" /dev/kvm
timeout 320 sdkmanager "$image" emulator platform-tools > "$RUNNER_TEMP/sdkmanager.log"
avdmanager create avd --name stellar --package "$image" --device pixel_5 --force <<< no
adb start-server
"$ANDROID_HOME/emulator/emulator" -avd stellar -port 5554 -no-window -gpu swiftshader \
  -noaudio -no-boot-anim -no-snapshot -no-metrics -cores 2 -memory 2560 > "$RUNNER_TEMP/emu.log" 2>&1 &
pid=$!
device() { timeout 100 adb -s emulator-5554 "$@"; }
cleanup() {
  kill "$pid" 2>/dev/null || true
}
trap cleanup EXIT
for n in {1..120}; do
  kill -0 "$pid"
  if timeout 4 adb -s emulator-5554 shell getprop sys.boot_completed 2>/dev/null | grep -q 1; then break; fi
  sleep 2
done
[[ "$(device shell getprop sys.boot_completed)" == 1 ]]
[[ "$(device shell getprop ro.kernel.qemu)" == 1 ]]
[[ "$(device shell getprop ro.build.version.sdk)" == "$API" ]]
device shell wm dismiss-keyguard
device shell input keyevent 82
pkg=ecc.stellar.app
device shell svc wifi disable
device shell svc data disable
device shell cmd connectivity airplane-mode enable || true
device install signed/app-release.apk
device shell dumpsys package "$pkg" |grep -F 'versionCode=59 '
device shell dumpsys package "$pkg" |grep -F 'versionName=0.2.2'
device logcat -c
python3 -u qa/release/smoke.py
