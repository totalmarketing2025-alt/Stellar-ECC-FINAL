#!/usr/bin/env bash
# Only on GitHub-hosted, disposable KVM emulator. Never target a phone.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
: "${ANDROID_HOME:?}" "${RUNNER_TEMP:?}"
[[ -c /dev/kvm ]]
apk=build/app/outputs/flutter-apk/app-debug.apk
[[ -s $apk ]]
pkg=ecc.stellar.app
api=35
tmp=$(mktemp -d "$RUNNER_TEMP/stellar-local.XXXXXXXX")
out=qa-device-results
export ANDROID_USER_HOME="$tmp/android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
mkdir -p "$out" "$ANDROID_AVD_HOME"
port=5554
device() { timeout -k 3 85 adb -s "emulator-$port" "$@"; }
sudo chown "$(id -un)" /dev/kvm
image="system-images;android-$api;google_apis;x86_64"
timeout 330 sdkmanager "$image" emulator platform-tools > "$tmp/sdkmanager.log"
adb start-server
if adb devices | grep -q "^emulator-$port[[:space:]]"; then exit 1; fi
timeout 45 avdmanager create avd --name stellar_local_qa --device pixel_5 \
  --package "$image" <<< no > "$tmp/avd.log"
"$ANDROID_HOME/emulator/emulator" -avd stellar_local_qa -port "$port" \
  -no-window -noaudio -no-boot-anim -no-snapshot -no-metrics -accel on \
  -gpu swiftshader -cores 2 -memory 2560 > "$tmp/emu.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || :' EXIT
deadline=$((SECONDS+300))
until [[ $(timeout 5 adb -s "emulator-$port" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
  if (( SECONDS > deadline )) || ! kill -0 "$pid" 2>/dev/null; then exit 1; fi
  sleep 2
done
[[ $(device shell getprop ro.kernel.qemu) == 1 ]]
[[ $(device shell getprop ro.build.version.sdk) == "$api" ]]
device emu avd name | tr -d '\r' | grep -Fx stellar_local_qa
device shell wm dismiss-keyguard
device shell input keyevent 82
device shell settings put system screen_off_timeout 600000
device shell svc wifi disable
device shell svc data disable
timeout 150 adb -s "emulator-$port" install -t "$apk"
launch() {
  local label=$1
  device logcat -c
  device shell am start -W -n "$pkg/.MainActivity" | grep -F 'Status: ok'
  for n in {1..100}; do
    device logcat -d -v raw -s flutter:I > "$tmp/raw"
    # Do not export unrelated logs, file paths, keys or user data.
    grep -Eo 'STELLAR_(DEVICE (ERROR [[:alnum:]_ .:]+|SEEDED|FINISHED)|LOCAL \{.+\})' "$tmp/raw" > "$out/$label.log" || :
    if grep -q "STELLAR_DEVICE $label" "$out/$label.log"; then
      cat "$out/$label.log"
      return 0
    fi
    if grep -q 'STELLAR_DEVICE ERROR' "$out/$label.log"; then break; fi
    sleep 1
  done
  cat "$out/$label.log"
  echo "Incomplete Android probe: $label" >&2
  return 1
}
launch SEEDED
device shell am force-stop "$pkg"
if device shell pidof "$pkg" >/dev/null; then exit 1; fi
sleep 13
launch FINISHED
python3 - <<'PY'
from pathlib import Path
import json
folder=Path('qa-device-results')
checks=[json.loads(line.split(' ',1)[1]) for phase in ['SEEDED','FINISHED']
    for line in (folder/(phase+'.log')).read_text().splitlines() if line.startswith('STELLAR_LOCAL ')]
assert checks and len({r['id'] for r in checks})==len(checks)
assert {'stored_local','persisted_group_members','lasting_file_survived','receipt_visible'}<={r['id'] for r in checks}
assert any(r['id'].startswith('msg_') for r in checks)
assert all(type(r['ok']) is bool for r in checks)
failed=[r['id'] for r in checks if not r['ok']]
data={'api':35,'mode':'isolated offline debug','hard_stop':True,'total':len(checks),
      'passed':len(checks)-len(failed),'failed':failed,'checks':checks}
(folder/'device.json').write_text(json.dumps(data,indent=2,ensure_ascii=False)+'\n')
print('Completed',len(checks),'checks; findings:',failed)
# A diagnostic finding must not be misread as a green application test.
raise SystemExit(1 if failed else 0)
PY
