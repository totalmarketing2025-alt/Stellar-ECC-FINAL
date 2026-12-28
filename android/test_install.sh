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
  if [[ "$?" -ne 0 ]]; then
    tail -40 "$RUNNER_TEMP/emu.log"
    timeout 6 adb -s emulator-5554 logcat -d -s AndroidRuntime:E | tail -45 || true
  fi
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
check_install() {
  local version=$1 info
  info="$(device shell dumpsys package "$pkg")"
  grep -Fq "versionCode=${version##*+} " <<< "$info"
  grep -Fq "versionName=${version%+*}" <<< "$info"
  device shell am start -W -n "$pkg/.MainActivity" | tee "$RUNNER_TEMP/launch.log"
  grep -Fq 'Status: ok' "$RUNNER_TEMP/launch.log"
  sleep 5
  device shell pidof "$pkg"
  device shell am force-stop "$pkg"
}
device install current.apk
check_install "$CANDIDATE"
echo "API $API · clean install and launch $CANDIDATE passed" | tee -a "$GITHUB_STEP_SUMMARY"
device uninstall "$pkg"
device install previous.apk
check_install "$PREVIOUS"
before="$(device shell pm list packages -U "$pkg")"
[[ "$before" == "package:$pkg uid:"* ]]
device install -r current.apk
check_install "$CANDIDATE"
[[ "$before" == "$(device shell pm list packages -U "$pkg")" ]]
echo "API $API · in-place update $PREVIOUS → $CANDIDATE and launch passed, UID unchanged" | tee -a "$GITHUB_STEP_SUMMARY"
