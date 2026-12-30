#!/usr/bin/env bash
# Call two actual Windows executables or the executable and one Android AVD.
set -euo pipefail
umask 077
[[ $RUNNER_ENVIRONMENT == github-hosted && $RUNNER_OS == Linux && $GITHUB_ACTIONS == true ]]
[[ $1 == desktop || $1 == mixed ]]
mode=$1
server=
turn=
pcm=
root=$(mktemp -d "$RUNNER_TEMP/pulse-lab-XXXXXXXX")
export XDG_RUNTIME_DIR="$root"
unset PULSE_SERVER PULSE_SINK PULSE_SOURCE
cleanup() {
  local rc=$?
  trap - EXIT
  set +e
  if [[ $rc != 0 ]]; then
    for k in sinks sources sink-inputs source-outputs; do
      echo "Pulse $k (ID, device, client, driver)"
      pactl list short "$k" | cut -f1-4 | head -25
    done
  fi
  if [[ -n $server ]]; then kill "$server" 2>/dev/null || true; fi
  if [[ -n $pcm ]]; then touch avd-pcm-stop; wait "$pcm" || rc=1; fi
  if [[ -n $turn ]]; then kill -CONT "$turn" 2>/dev/null || true; kill "$turn" 2>/dev/null || true; fi
  if [[ $mode == mixed ]]; then bash qa/avd-media.sh stop; fi
  bash qa/wine-media.sh stop || rc=1
  pulseaudio --kill || true
  rm -f avd-pcm-ready avd-pcm-stop ice.json ice.tmp media-ready alice-ready
  rm -rf -- "$root"
  exit "$rc"
}
trap cleanup EXIT
pulseaudio -n --start --exit-idle-time=-1 --load=module-native-protocol-unix
pactl info | grep 'Server Name'
args=(--timeout 540)
if [[ $mode == mixed ]]; then
  bash qa/wine-media.sh init 1
  bash qa/avd-media.sh boot
  if [[ ${STELLAR_AVD_PCM:-0} == 1 ]]; then
    python3 -u qa/android_pcm.py &
    pcm=$!
    for _ in {1..100}; do
      [[ -e avd-pcm-ready ]] && break
      kill -0 "$pcm"; sleep 0.25
    done
    [[ -e avd-pcm-ready ]]
  fi
  "$RUNNER_TEMP/local-turn" &
  turn=$!
  for _ in {1..100}; do
    [[ -s ice.json ]] && break
    kill -0 "$turn"; sleep 0.1
  done
  [[ -s ice.json ]]
  args+=(--ice ice.json)
  export STELLAR_QA_TURN_PID="$turn"
else
  bash qa/wine-media.sh init 2
fi
wait_marker() {
  local limit=$((SECONDS+90))
  while ! [[ -e $1 ]]; do
    if (( SECONDS >= limit )); then echo "Timeout at $1"; exit 1; fi
    if ! kill -0 "$server" 2>/dev/null; then wait "$server"; exit 1; fi
    if [[ $1 == alice-ready ]]; then bash qa/wine-media.sh status; fi
    sleep 1
  done
}
python3 -u qa/virtual_server.py "${args[@]}" &
server=$!
wait_marker media-ready
bash qa/wine-media.sh start alice qa-clients/win64
wait_marker alice-ready
if [[ $mode == mixed ]]; then
  bash qa/avd-media.sh launch
else
  bash qa/wine-media.sh start bob qa-clients/win64
fi
wait "$server"
server=
