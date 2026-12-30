#!/usr/bin/env bash
# One synthetic Android peer for the mixed call lab on an ephemeral hosted VM.
# The caller owns PulseAudio, the Windows peer, the broker and loopback TURN.
#   bash qa/avd-media.sh boot [apk]
#   bash qa/avd-media.sh launch   # after alice-ready
#   bash qa/avd-media.sh stop     # in caller's EXIT trap
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && -c /dev/kvm ]]
: "${ANDROID_HOME:?}" "${RUNNER_TEMP:?}"
export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
state="$RUNNER_TEMP/stellar-avd-media"
export ANDROID_USER_HOME="$state/android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
export LC_ALL=C
serial=emulator-5554
name=stellar_mixed_35
pkg=ecc.stellar.app
mic=stellar_android_mic
out=stellar_android_out
stage=setup

device() { timeout -k 3 25 adb -s "$serial" "$@"; }
owned_process() {
  local id
  id=$(cat "$state/pid") || return 1
  [[ $id =~ ^[0-9]+$ && -r /proc/$id/stat && -s $state/birth ]] &&
    [[ $(awk '{print $22}' "/proc/$id/stat") == "$(cat "$state/birth")" ]]
}
verify_guest() {
  owned_process &&
  [[ $(device shell getprop ro.kernel.qemu | tr -d '\r') == 1 ]] &&
  [[ $(device shell getprop ro.build.version.sdk | tr -d '\r') == 35 ]] &&
  [[ $(device shell getprop ro.product.cpu.abi | tr -d '\r') == x86_64 ]] &&
  device emu avd name | tr -d '\r' | grep -Fx "$name" >/dev/null
}
diagnostics() {
  local stats
  # Count known failures locally. No raw logcat, ICE data, credentials or audio.
  stats=$(timeout 8 adb -s "$serial" logcat -d -v raw 2>/dev/null | awk '
    /FATAL EXCEPTION/ {crashes++}
    /AudioRecord.*(error|fail)|AudioTrack.*(error|fail)/ {audio++}
    /CAMERA_(DISCONNECTED|IN_USE|ERROR)|CameraAccessException/ {camera++}
    /STELLAR_QA/ {events++}
    END {printf "qaEvents=%d crashes=%d audioWarnings=%d cameraWarnings=%d",events,crashes,audio,camera}')
  echo "Android diagnostic counts $stats"
}
cleanup() {
  [[ -d $state && ! -L $state && -O $state ]] || return 0
  set +e
  if [[ -e $state/verified ]] && verify_guest; then
    diagnostics
    device shell am force-stop "$pkg" >/dev/null 2>&1
    device reverse --remove tcp:18782 >/dev/null 2>&1
    device emu avd hostmicoff >/dev/null 2>&1
    timeout 8 adb -s "$serial" emu kill >/dev/null 2>&1
  fi
  if [[ -s $state/pid ]] && owned_process; then
    kill "$(cat "$state/pid")" 2>/dev/null
    for _ in {1..30}; do owned_process || break; sleep 0.2; done
    if owned_process; then kill -KILL "$(cat "$state/pid")" 2>/dev/null; fi
  fi
  if [[ -s $state/modules ]]; then
    while read -r module; do
      [[ $module =~ ^[0-9]+$ ]] && timeout 5 pactl unload-module "$module" >/dev/null 2>&1
    done < <(tac "$state/modules")
  fi
  rm -rf -- "$state"
}
on_exit() {
  local code=$?
  trap - EXIT
  if (( code != 0 )); then
    echo "::error::Android mixed-media probe failed at $stage (exit $code)"
    cleanup
  fi
  exit "$code"
}
load_module() {
  local id
  id=$(timeout 8 pactl load-module "$@")
  [[ $id =~ ^[0-9]+$ ]]
  echo "$id" >> "$state/modules"
}
virtual_audio() {
  stage=virtual_audio
  timeout 8 pactl info >/dev/null
  for sink in "$mic" "$out"; do
    if pactl list short sinks | awk -v n="$sink" '$2==n {busy=1} END{exit !busy}'; then
      echo 'Refusing already active Android audio sink.' >&2
      return 1
    fi
    load_module module-null-sink "sink_name=$sink" rate=48000 channels=2
    pactl set-sink-mute "$sink" 0
    pactl set-sink-volume "$sink" 100%
    pactl set-source-mute "$sink.monitor" 0
  done
  load_module module-sine "sink=$mic" rate=48000 frequency=700
  pactl set-source-volume "$mic.monitor" 35%
  load_module module-remap-source "master=$mic.monitor" source_name=stellar_android_input
  pactl set-source-mute stellar_android_input 0
  stage=tone_verification
  # Confirm the virtual input before testing the guest. This alone is not
  # proof that either WebRTC client received the other participant's media.
  timeout 12 python3 - stellar_android_input <<'PY'
import array, math, subprocess, sys
cmd = ['parec', '--device='+sys.argv[1], '--raw', '--format=s16le',
       '--channels=1', '--rate=48000', '--latency-msec=60']
# Allow for PulseAudio startup latency and integer cycle rounding.
bins = []
for hz in range(690, 711, 5):
    phase = 2 * math.pi * hz / 48000
    bins.append(([math.sin(i*phase) for i in range(4800)],
                 [math.cos(i*phase) for i in range(4800)]))
hits = 0
with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as rec:
    try:
        for _ in range(50):
            samples = array.array('h', rec.stdout.read(9600))
            if len(samples) != 4800:
                break
            energy = sum(x*x for x in samples)
            if energy / len(samples) < 10000:
                continue
            for sine, cosine in bins:
                a = sum(x*y for x,y in zip(samples,sine))
                b = sum(x*y for x,y in zip(samples,cosine))
                if 2*(a*a + b*b) > 0.5*len(samples)*energy:
                    hits += 1
                    break
            if hits >= 2:
                break
    finally:
        rec.terminate()
if hits < 2:
    raise SystemExit('Android virtual microphone test failed')
print('Android 700 Hz virtual microphone verified')
PY
}
boot() {
  local apk=${1:-build/app/outputs/flutter-apk/app-debug.apk}
  [[ -s $apk ]]
  local image='system-images;android-35;google_apis;x86_64'
  mkdir -p "$ANDROID_AVD_HOME"
  stage=sdk
  sudo chown "$(id -un)" /dev/kvm
  timeout -k 10 330 sdkmanager "$image" emulator platform-tools > "$state/sdk.log"
  adb start-server
  local devices
  devices=$(adb devices)
  if grep -q "^$serial[[:space:]]" <<< "$devices"; then
    echo 'Refusing occupied emulator port.' >&2
    return 1
  fi
  timeout 45 avdmanager create avd --name "$name" --device pixel_5 \
    --package "$image" <<< no > "$state/build-avd.log"
  local config="$ANDROID_AVD_HOME/$name.avd/config.ini"
  sed -i -E '/^hw\.audio(Input|Output)[[:space:]]*=/d' "$config"
  printf '\nhw.audioInput=yes\nhw.audioOutput=yes\n' >> "$config"
  virtual_audio
  stage=boot
  # Route only this emulator to its virtual devices. Do not alter the
  # Windows peer's audio defaults or open the machine's physical microphone.
  PULSE_SINK="$out" PULSE_SOURCE=stellar_android_input QEMU_AUDIO_DRV=pa \
    QEMU_PA_SINK="$out" QEMU_PA_SOURCE=stellar_android_input SDL_AUDIODRIVER=pulseaudio \
    "$ANDROID_HOME/emulator/emulator" -avd "$name" -port 5554 -no-window \
    -no-boot-anim -no-snapshot -no-metrics -accel on -gpu swiftshader \
    -cores 2 -memory 2304 -camera-front emulated -camera-back emulated \
    </dev/null > "$state/emulator.log" 2>&1 &
  local pid=$!
  echo "$pid" > "$state/pid"
  awk '{print $22}' "/proc/$pid/stat" > "$state/birth"
  local deadline=$((SECONDS+300))
  until [[ $(timeout 5 adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
    if (( SECONDS >= deadline )) || ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 2
  done
  stage=verify
  verify_guest
  touch "$state/verified"
  device shell wm dismiss-keyguard
  device shell input keyevent 82
  device shell settings put system screen_off_timeout 1200000
  device shell wm size 720x1440
  device shell wm density 300
  stage=install
  timeout 150 adb -s "$serial" install -t "$apk"
  for perm in RECORD_AUDIO CAMERA POST_NOTIFICATIONS BLUETOOTH_CONNECT; do
    device shell pm grant "$pkg" "android.permission.$perm"
  done
  device reverse --no-rebind tcp:18782 tcp:18782
  stage=host_microphone
  device emu avd hostmicon > "$state/mic.log" 2>&1
  if grep -Eiq '(^KO|unknown|error|unsupported)' "$state/mic.log"; then return 1; fi
  device logcat -c
  echo 'Android 15 guest ready with virtual audio and cameras.'
}
launch() {
  stage=launch
  [[ -f $state/verified ]]
  verify_guest
  device shell am start -n "$pkg/.MainActivity" > "$state/launch.log" 2>&1
  for _ in {1..30}; do
    if device shell pidof "$pkg" | grep -Eq '[0-9]'; then
      echo 'Android peer started. Waiting for application-level measurements.'
      return 0
    fi
    sleep 1
  done
  return 1
}
case ${1:-} in
  boot)
    umask 077
    mkdir "$state"
    trap on_exit EXIT
    trap 'exit 130' INT TERM
    boot "${2:-}"
    ;;
  launch)
    trap on_exit EXIT
    trap 'exit 130' INT TERM
    launch
    ;;
  stop) cleanup ;;
  *) echo 'Expected boot [apk], launch or stop' >&2; exit 2 ;;
esac
