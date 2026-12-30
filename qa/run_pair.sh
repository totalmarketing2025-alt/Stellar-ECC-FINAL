#!/usr/bin/env bash
# Disposable, synthetic media only. Never install on a developer's phone.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
: "${ANDROID_HOME:?}" "${RUNNER_TEMP:?}"
[[ -c /dev/kvm ]]
apk=build/app/outputs/flutter-apk/app-debug.apk
[[ -s $apk && -s qa/pair.py ]]
pkg=ecc.stellar.app
api=35
image="system-images;android-$api;google_apis;x86_64"
tmp=$(mktemp -d "$RUNNER_TEMP/stellar-pair.XXXXXXXX")
out=qa-results
export ANDROID_USER_HOME="$tmp/android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
mkdir -p "$out" "$ANDROID_AVD_HOME"
ports=(5554 5556)
declare -A pids ready
server=
watcher=
event() {
  printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$out/emulator-events.log"
}
device() {
  local port=$1
  shift
  timeout -k 3 60 adb -s "emulator-$port" "$@"
}
# Only synthetic QA diagnostics are exported. No unfiltered logcat, SDP or ICE.
diagnostics() {
  local port=$1
  grep -Ei 'boot completed|PANIC|not enough (space|memory)|could not launch|acceleration is required' \
    "$tmp/emu-$port.log" | tail -12 > "$out/boot-$port.log" || :
  [[ ${ready[$port]:-} == yes ]] || return 0
  timeout 8 adb -s "emulator-$port" logcat -d -v threadtime > "$tmp/logcat-$port" || :
  python3 - "$tmp/logcat-$port" "$out/app-$port.log" <<'PY'
import re, sys
keep = re.compile(r'STELLAR_QA|FATAL EXCEPTION|AndroidRuntime: Process: ecc[.]stellar[.]app|Unhandled Exception|CAMERA_(DISCONNECTED|ERROR|IN_USE)|CameraAccessException|AudioRecord.*(failed|error)', re.I)
with open(sys.argv[1], errors="replace") as src, open(sys.argv[2], "w") as dst:
    for line in src:
        if not keep.search(line):
            continue
        if re.search(r'candidate:|a=ice-|a=fingerprint|v=0|authorization:|password|token[=:]|sdp[":= ]', line, re.I):
            continue
        line = re.sub(r'(?:https?|wss?)://\S+|\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b|[A-Za-z0-9+/=_-]{48,}', '[redacted]', line)
        dst.write(line.strip()[:380] + '\n')
PY
  tail -25 "$out/app-$port.log"
}
cleanup() {
  local rc=$? port
  trap - EXIT
  set +e
  for pid in "$watcher" "$server"; do
    [[ -n $pid ]] && kill "$pid" 2>/dev/null
  done
  for port in "${ports[@]}"; do
    [[ -n ${pids[$port]:-} ]] || continue
    diagnostics "$port"
    if [[ ${ready[$port]:-} == yes ]]; then
      timeout 4 adb -s "emulator-$port" emu kill >/dev/null 2>&1
    fi
    kill "${pids[$port]}" 2>/dev/null
  done
  event "Pair finished, exit=$rc"
  exit "$rc"
}
trap cleanup EXIT
if ! command -v turnserver >/dev/null; then
  event 'Installing coturn for private loopback media tests'
  # Prevent package post-installation from starting a system-wide listener.
  sudo systemctl mask --runtime coturn.service
  timeout 120 sudo apt-get -o Acquire::Retries=2 -qq update
  timeout 120 sudo env DEBIAN_FRONTEND=noninteractive apt-get -qy install --no-install-recommends coturn
fi
sudo chown "$(id -un)" /dev/kvm
event "Preparing Android API $api x86_64 on $(nproc) CPUs"
timeout 330 sdkmanager "$image" emulator platform-tools > "$tmp/sdkmanager.log"
adb start-server
for port in "${ports[@]}"; do
  if adb devices | grep -q "^emulator-$port[[:space:]]"; then
    echo "Refusing occupied emulator port $port" >&2
    exit 1
  fi
  timeout 45 avdmanager create avd --name "stellar_qa_$port" --device pixel_5 \
    --package "$image" <<< no > "$tmp/avd-$port.log"
done
for port in "${ports[@]}"; do
  "$ANDROID_HOME/emulator/emulator" -avd "stellar_qa_$port" -port "$port" \
    -no-window -noaudio -no-boot-anim -no-snapshot -no-metrics -accel on \
    -gpu swiftshader -cores 2 -memory 2304 -camera-front emulated -camera-back emulated \
    > "$tmp/emu-$port.log" 2>&1 &
  pids[$port]=$!
done

# Establish provenance before issuing any mutating adb command.
deadline=$((SECONDS+300))
for port in "${ports[@]}"; do
  until [[ $(timeout 5 adb -s "emulator-$port" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
    if (( SECONDS > deadline )) || ! kill -0 "${pids[$port]}" 2>/dev/null; then
      event "Emulator $port failed to boot"
      exit 1
    fi
    sleep 2
  done
  [[ $(device "$port" shell getprop ro.kernel.qemu) == 1 ]]
  [[ $(device "$port" shell getprop ro.build.version.sdk) == "$api" ]]
  device "$port" emu avd name | tr -d '\r' | grep -Fx "stellar_qa_$port"
  ready[$port]=yes
  device "$port" shell wm dismiss-keyguard
  device "$port" shell input keyevent 82
  device "$port" shell settings put system screen_off_timeout 600000
  device "$port" shell wm size 720x1440
  device "$port" shell wm density 300
  timeout 150 adb -s "emulator-$port" install -t "$apk"
  for perm in RECORD_AUDIO CAMERA POST_NOTIFICATIONS BLUETOOTH_CONNECT; do
    device "$port" shell pm grant "$pkg" "android.permission.$perm"
  done
  device "$port" reverse tcp:18782 tcp:18782
  device "$port" logcat -c
  event "Emulator $port ready, debug APK installed, synthetic cameras and host relay configured"
done

# Wait for LISTEN without consuming either peer's connection slot.
timeout -k 5 240 python3 -u qa/pair.py &
server=$!
python3 - <<'PY'
import pathlib, time
for _ in range(200):
    for path in ('/proc/net/tcp', '/proc/net/tcp6'):
        for line in pathlib.Path(path).read_text().splitlines()[1:]:
            fields=line.split()
            if int(fields[1].split(':')[1], 16)==18782 and fields[3]=='0A':
                raise SystemExit(0)
    time.sleep(0.1)
raise SystemExit("QA signaling server did not start on port 18782")
PY
kill -0 "$server"
for port in "${ports[@]}"; do
  device "$port" shell am start -n "$pkg/.MainActivity"
  event "Started Stellar QA on emulator $port"
  sleep 1
done

# FLAG_SECURE is never disabled. A protected surface can yield a blank image.
(
  for n in {1..10}; do
    sleep 4
    for port in "${ports[@]}"; do
      snap="$tmp/$port-$n.png"
      if timeout 5 adb -s "emulator-$port" exec-out screencap -p > "$snap" && [[ -s $snap ]]; then
        mv "$snap" "$out/screen-$port-$n.png"
      fi
    done
  done
) &
watcher=$!
status=0
wait "$server" || status=$?
server=
if (( status != 0 )); then
  event "QA signaling process returned $status"
  exit "$status"
fi
[[ -s $out/pair.json ]]
python3 -m json.tool "$out/pair.json" >/dev/null
event 'Server reported success and produced a valid pair.json'
