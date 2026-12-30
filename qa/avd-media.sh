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
api=${STELLAR_API:-35}
[[ $api =~ ^(30|31|33|34|35|36)$ ]]
name=stellar_mixed_$api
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
  [[ $(device shell getprop ro.build.version.sdk | tr -d '\r') == "$api" ]] &&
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
audio_diagnostics() {
  # Keep emulator logs, addresses, PCM and Pulse client details off CI logs.
  if [[ -f $state/emulator.log ]]; then
    awk '{line=tolower($0)}
      line ~ /pulseaudio|pulse audio|pa_context|pa_stream/ {pa++}
      line ~ /alsa/ {alsa++}
      line ~ /audio|alsa|pulse/ && line ~ /fail|error|unavailable|not found|invalid/ {errors++}
      line ~ /no.audio|dummy audio|audio.*disabled|timer based audio/ {none++}
      line ~ /qt.*(error|failed|plugin.*load)|unknown option/ {frontend++}
      END {printf "AVD audio backend events pulse=%d alsa=%d errors=%d disabled=%d frontendErrors=%d\n",pa,alsa,errors,none,frontend}' "$state/emulator.log"
  fi
  if [[ -s $state/qt-deps ]]; then grep 'not found' "$state/qt-deps" | cut -d' ' -f1 | head -12; fi
  if [[ -s $state/routes ]]; then sort "$state/routes" | uniq -c | head -40; fi
  if [[ -s $state/emulator.log ]]; then
    grep -Ei '(^| )((warning|error).*([ap]udio|pulse|alsa)|ALSA |audio:|pa_context)' "$state/emulator.log" | grep -Eiv 'jwt|token|secret|key|https?://' | head -5 | cut -c1-140
  fi
  if [[ -s $state/streams ]]; then
    awk '{mic+=$1;out+=$2} END{printf "AVD Pulse one-second polls=%d captureActive=%d playbackActive=%d\n",NR,mic,out}' "$state/streams"
  fi
}
watch_audio() {
  local input output capture playback
  input=$(pactl list short sources | awk '$2=="stellar_android_input"{print $1}')
  output=$(pactl list short sinks | awk -v n="$out" '$2==n{print $1}')
  [[ $input =~ ^[0-9]+$ && $output =~ ^[0-9]+$ ]] || return 1
  while owned_process; do
    capture=$(timeout 3 pactl list short source-outputs | awk -v d="$input" '$2==d{n++} END{print (n>0?1:0)}')
    playback=$(timeout 3 pactl list short sink-inputs | awk -v d="$output" '$2==d{n++} END{print (n>0?1:0)}')
    echo "$capture $playback" >> "$state/streams"
    if [[ -f alice-ready && $((SECONDS%6)) -eq 0 ]]; then
      device shell dumpsys audio | grep -Eo 'AUDIO_DEVICE_(IN|OUT)_[A-Z_]+|VOICE_COMMUNICATION|MODE_IN_COMMUNICATION|mMicMute[^= ]*=(true|false)|silenced:(true|false)' | sort -u >> "$state/routes" || :
      device shell cat /proc/asound/pcm | grep -Ei 'capture|playback' | head -5 >> "$state/routes" || :
    fi
    sleep 1
  done
}
cleanup() {
  [[ -d $state && ! -L $state && -O $state ]] || return 0
  set +e
  audio_diagnostics
  if [[ -s $state/tone-pid ]]; then
    local tone
    tone=$(cat "$state/tone-pid")
    if [[ $tone =~ ^[0-9]+$ && -r /proc/$tone/cmdline ]] &&
       tr '\0' '\n' < "/proc/$tone/cmdline" | grep -Fx -- "--device=$mic" >/dev/null; then
      kill "$tone" 2>/dev/null
    fi
  fi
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
  # A modulated input is less likely to be classified as background noise.
  load_module module-remap-source "master=$mic.monitor" source_name=stellar_android_input rate=48000 channels=1
  python3 qa/virtual_tone.py 700 --android | pacat --raw --rate=48000 --channels=1 \
    --format=s16le --latency-msec=60 --device="$mic" > "$state/tone.log" 2>&1 &
  echo "$!" > "$state/tone-pid"
  pactl set-source-volume stellar_android_input 65%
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
prepare_backend() {
  stage=audio_backend
  local emu="$ANDROID_HOME/emulator" qt="$ANDROID_HOME/emulator/lib64/qt"
  # No ALSA hardware devices are exposed in this configuration. The start
  # script owns a private Pulse server containing only virtual test devices.
  [[ -S ${XDG_RUNTIME_DIR:?}/pulse/native ]]
  export PULSE_SERVER="unix:$XDG_RUNTIME_DIR/pulse/native"
  export PULSE_SINK="$out" PULSE_SOURCE=stellar_android_input
  export ALSA_CONFIG_PATH="$state/alsa.conf"
  cat > "$ALSA_CONFIG_PATH" <<EOF
pcm.stellar_playback { type pulse device "$out" }
pcm.stellar_capture { type pulse device "stellar_android_input" }
pcm.!default {
  type asym
  playback.pcm "stellar_playback"
  capture.pcm "stellar_capture"
}
ctl.!default { type pulse }
EOF
  # Probe the actual desktop frontend before choosing it over the headless
  # build. The CI display is virtual and has no physical audio devices.
  local gui=no
  window_args=(-no-window)
  if [[ -n ${DISPLAY:-} && -f $qt/plugins/platforms/libqxcb.so ]] &&
     LD_LIBRARY_PATH="$qt/lib:$emu/lib64" ldd "$qt/plugins/platforms/libqxcb.so" > "$state/qt-deps" 2>&1 &&
     ! grep -q 'not found' "$state/qt-deps"; then
    gui=yes
    window_args=()
  fi
  timeout 15 "$emu/emulator" "${window_args[@]}" -qemu -audio-help > "$state/drivers" 2>&1 || :
  local pa=no alsa=no
  if grep -Eiq 'pulse.?audio|QEMU_PA_|^[[:space:]]*pa[ :]' "$state/drivers"; then pa=yes; fi
  if grep -Eiq 'alsa' "$state/drivers"; then alsa=yes; fi
  backend=alsa
  if [[ $alsa == no && $pa == yes ]]; then backend=pa; fi
  export QEMU_AUDIO_DRV="$backend" QEMU_AUDIO_IN_DRV="$backend" QEMU_AUDIO_OUT_DRV="$backend"
  export QEMU_PA_SERVER="$PULSE_SERVER" QEMU_PA_SINK="$out" QEMU_PA_SOURCE=stellar_android_input
  export QEMU_ALSA_DAC_DEV=default QEMU_ALSA_ADC_DEV=default
  echo "AVD audio frontendXvfb=$gui driverHelpPulse=$pa driverHelpAlsa=$alsa selected=$backend"
}
boot() {
  local apk=${1:-build/app/outputs/flutter-apk/app-debug.apk}
  [[ -s $apk ]]
  local image="system-images;android-$api;google_apis;x86_64"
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
  if [[ ${STELLAR_AVD_PCM:-0} == 1 ]]; then
    window_args=(-no-window)
    audio_args=(-grpc 8554 -grpc-use-token)
  else
    prepare_backend
    window_args=()
    export QT_QPA_PLATFORM=xcb
    if [[ ${STELLAR_DRIVER:-} == pa ]]; then
      backend=pa
      export QEMU_AUDIO_DRV=pa QEMU_AUDIO_IN_DRV=pa QEMU_AUDIO_OUT_DRV=pa
    fi
    echo "Using the desktop emulator on the private display with $backend."
    audio_args=(-audio "$backend")
    "$ANDROID_HOME/emulator/emulator" -help-all > "$state/options" 2>&1 || :
    if grep -q -- '-allow-host-audio' "$state/options"; then audio_args+=(-allow-host-audio); fi
  fi
  stage=boot
  # Route only this emulator to its virtual devices. Do not alter the
  # Windows peer's audio defaults or open the machine's physical microphone.
  "$ANDROID_HOME/emulator/emulator" -avd "$name" -port 5554 "${window_args[@]}" \
    "${audio_args[@]}" -verbose \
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
  device shell svc bluetooth disable || :
  device shell cmd media_session volume --stream 0 --set 5 >/dev/null 2>&1 || :
  device shell cmd media_session volume --stream 3 --set 12 >/dev/null 2>&1 || :
  stage=install
  timeout 150 adb -s "$serial" install -t "$apk"
  local perms=(RECORD_AUDIO CAMERA)
  if (( api >= 31 )); then perms+=(BLUETOOTH_CONNECT); fi
  if (( api >= 33 )); then perms+=(POST_NOTIFICATIONS); fi
  for perm in "${perms[@]}"; do
    device shell pm grant "$pkg" "android.permission.$perm"
  done
  device reverse --no-rebind tcp:18782 tcp:18782
  stage=host_microphone
  local mode=hostmicon
  if [[ ${STELLAR_AVD_PCM:-0} != 1 ]]; then
    device emu avd "$mode" > "$state/mic.log" 2>&1
    if grep -Eiq '(^KO|unknown|error|unsupported)' "$state/mic.log"; then return 1; fi
  fi
  device logcat -c
  watch_audio </dev/null > "$state/watch.log" 2>&1 &
  echo "Android API $api guest ready with virtual audio and cameras."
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
