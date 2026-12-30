#!/usr/bin/env bash
# Disposable GitHub-hosted Android 15 guest. Never select a physical device.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && -c /dev/kvm ]]
: "${ANDROID_HOME:?}" "${RUNNER_TEMP:?}"
mode=${1:-bridge}
apk=build/app/outputs/flutter-apk/app-debug.apk
pkg=ecc.stellar.app
[[ -s $apk ]]
case "$mode" in
  bridge) [[ -s qa/bridge.py && ! -e qa-ready ]] ;;
  notification)
    mapfile -t tests < <(find build/app/outputs/apk/androidTest -name '*.apk')
    [[ ${#tests[@]} == 1 && -s ${tests[0]} ]] ;;
  *) exit 2 ;;
esac

tmp=$(mktemp -d "$RUNNER_TEMP/stellar-avd.XXXXXXXX")
export ANDROID_USER_HOME="$tmp/android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
mkdir -p "$ANDROID_AVD_HOME"
image='system-images;android-35;google_apis;x86_64'
name=stellar_qa_35
serial=emulator-5554
emulator_pid=
bridge_pid=
verified=false
stage=setup
device() { timeout -k 3 30 adb -s "$serial" "$@"; }
cleanup() {
  local rc=$?
  trap - EXIT
  set +e
  if (( rc != 0 )); then
    echo "::error::Android QA failed at $stage (status $rc)"
    if [[ $verified == true ]]; then
      # Export a count only, never raw logcat, peer payloads or stack traces.
      crashes=$(timeout 8 adb -s "$serial" logcat -d -v raw -s AndroidRuntime:E 2>/dev/null | grep -Fc 'FATAL EXCEPTION')
      echo "Android fatal exceptions since launch: ${crashes:-0}"
    fi
  fi
  if [[ -n $bridge_pid ]]; then kill "$bridge_pid" 2>/dev/null; fi
  if [[ $verified == true ]]; then
    timeout 8 adb -s "$serial" emu kill >/dev/null 2>&1
  fi
  if [[ -n $emulator_pid ]]; then kill "$emulator_pid" 2>/dev/null; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
sudo chown "$(id -un)" /dev/kvm
echo "Preparing Android 15 x86_64 for $mode"
timeout -k 10 330 sdkmanager "$image" emulator platform-tools > "$tmp/sdk.log"
adb start-server
devices=$(adb devices)
if grep -q "^$serial[[:space:]]" <<< "$devices"; then
  echo 'Refusing occupied emulator port' >&2
  exit 1
fi
timeout 45 avdmanager create avd --name "$name" --device pixel_5 \
  --package "$image" <<< no > "$tmp/avd.log"
stage=boot
"$ANDROID_HOME/emulator/emulator" -avd "$name" -port 5554 -no-window \
  -noaudio -no-boot-anim -no-snapshot -no-metrics -accel on -gpu swiftshader \
  -cores 2 -memory 2560 -camera-front emulated -camera-back emulated > "$tmp/emu.log" 2>&1 &
emulator_pid=$!
deadline=$((SECONDS+300))
until [[ $(timeout 5 adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$emulator_pid" 2>/dev/null; then exit 1; fi
  sleep 2
done
stage=verify
[[ $(device shell getprop ro.kernel.qemu | tr -d '\r') == 1 ]]
[[ $(device shell getprop ro.build.version.sdk | tr -d '\r') == 35 ]]
[[ $(device shell getprop ro.product.cpu.abi | tr -d '\r') == x86_64 ]]
device emu avd name | tr -d '\r' | grep -Fx "$name" >/dev/null
verified=true
stage=isolation
device shell wm dismiss-keyguard
device shell input keyevent 82
device shell settings put system screen_off_timeout 1800000
device shell cmd connectivity airplane-mode enable
device shell svc wifi disable
device shell svc data disable
[[ $(device shell settings get global airplane_mode_on | tr -d '\r') == 1 ]]
echo 'Verified isolated Android 15 emulator'
stage=install
timeout 150 adb -s "$serial" install -t "$apk"
device shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS
device logcat -c
if [[ $mode == notification ]]; then
  stage=notifications
  timeout 90 adb -s "$serial" install -t "${tests[0]}"
  timeout 180 adb -s "$serial" shell am instrument -w -e class "$pkg.IncomingNotificationTest" \
    "$pkg.test/androidx.test.runner.AndroidJUnitRunner" > "$tmp/calls.log" 2>&1
  tr -d '\r' < "$tmp/calls.log" | grep -Fx 'OK (6 tests)'
  exit 0
fi

stage=bridge
for permission in RECORD_AUDIO CAMERA BLUETOOTH_CONNECT; do
  device shell pm grant "$pkg" "android.permission.$permission"
done
device reverse tcp:18782 tcp:18782
timeout -k 5 1000 python3 -u qa/bridge.py android &
bridge_pid=$!
deadline=$((SECONDS+60))
until [[ -f qa-ready ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$bridge_pid" 2>/dev/null; then exit 1; fi
  sleep 1
done
stage=launch
device shell am start -n "$pkg/.MainActivity"
for retry in {1..40}; do
  if device shell pidof "$pkg" | grep -Eq '[0-9]'; then break; fi
  sleep 1
done
device shell pidof "$pkg" | grep -Eq '[0-9]'
echo 'Android peer running, waiting for native handshake' 
stage=exchange
rc=0
wait "$bridge_pid" || rc=$?
bridge_pid=
exit "$rc"
