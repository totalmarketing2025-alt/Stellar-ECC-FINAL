#!/usr/bin/env bash
# Disposable Ubuntu runner only. Caller owns Xvfb, PulseAudio, broker and AVD.
# init 1|2 -> start alice BUNDLE -> (start bob BUNDLE | start AVD) -> stop
# BUNDLE is the unpacked Windows QA directory. No APK, installer or driver here.
set -euo pipefail
umask 077

fail() { printf 'STELLAR_QA %s\n' "$1" >&2; exit 1; }
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${RUNNER_OS:-} == Linux && ${RUNNER_TEMP:-} == /* && -d ${RUNNER_TEMP:-} ]] ||
    fail 'Expected a disposable hosted Linux runner'
root="$RUNNER_TEMP/stellar-wine-media"
[[ ! -L $root ]] || fail 'Unexpected Wine state path'
export LC_ALL=C
unset PULSE_SOURCE PULSE_SINK WINEPREFIX WINEARCH

# Keep the loader and server from the same distribution. Ubuntu wine64 can
# lack /usr/bin/wine, while recent WineHQ builds have a unified launcher.
wine=''
server=''
for bin in /opt/wine-stable/bin /usr/lib/wine; do
    [[ -x $bin/wine64 || -x $bin/wine ]] || continue
    [[ -x $bin/wineserver64 || -x $bin/wineserver ]] || continue
    wine="$bin/wine64"
    server="$bin/wineserver64"
    [[ -x $wine ]] || wine="$bin/wine"
    [[ -x $server ]] || server="$bin/wineserver"
    break
done
[[ -x $wine ]] || wine=$(command -v wine64 || command -v wine || true)
[[ -x $server ]] || server=$(command -v wineserver64 || command -v wineserver || true)
[[ -x $wine && -x $server ]] || fail 'Missing Wine x64 or Wine server'

# Never pass runner credentials or app log contents to the test output.
as_client() {
    local peer=$1
    shift
    env -i PATH="$PATH" HOME="$HOME" USER="${USER:-runner}" LANG=C.UTF-8 \
        RUNNER_ENVIRONMENT=github-hosted RUNNER_TRACKING_ID="${RUNNER_TRACKING_ID:-}" \
        DISPLAY="${DISPLAY:?}" XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}" \
        XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}" \
        ${PULSE_SERVER:+PULSE_SERVER="$PULSE_SERVER"} \
        ${PULSE_COOKIE:+PULSE_COOKIE="$PULSE_COOKIE"} \
        ${PULSE_RUNTIME_PATH:+PULSE_RUNTIME_PATH="$PULSE_RUNTIME_PATH"} \
        PULSE_SOURCE="stellar_${peer}_mic" PULSE_SINK="stellar_${peer}_speaker" \
        WINEARCH=win64 WINEPREFIX="$root/$peer/prefix" WINESERVER="$server" \
        WINEDEBUG='-all,err+all' LIBGL_ALWAYS_SOFTWARE=1 "$@"
}

# Limit diagnostics to predefined categories. Never cat a Wine/Flutter log.
diagnose() {
    local log="$root/$1/client.log"
    [[ -f $log ]] || return 0
    if grep -Eqi 'err:module:import_dll|status c0000135' "$log"; then
        echo 'STELLAR_QA Windows dependency load failed'
        grep -Eio '(msvcp140[d]?|vcruntime140(_1)?d?|ucrtbased|flutter_windows|libwebrtc|d3dcompiler_47)\.dll' "$log" |
            sort -u || true
    fi
    if grep -Eqi 'err:(d3d|wgl|opengl)|failed to create (EGL|ANGLE|Flutter)' "$log"; then
        echo 'STELLAR_QA Windows rendering initialization error'
    fi
    if grep -Eqi 'err:(pulse|mmdevapi)|failed to initialize (playout|recording)' "$log"; then
        echo 'STELLAR_QA Windows audio initialization error'
    fi
    if grep -Eqi 'unhandled (exception|page fault)' "$log"; then
        echo 'STELLAR_QA Windows unhandled exception'
    fi
}

pulse() { timeout 8s pactl "$@" 2>/dev/null; }

load_module() {
    local id
    id=$(pulse load-module "$@") || fail "Could not load $1"
    [[ $id =~ ^[0-9]+$ ]] || fail 'Invalid PulseAudio module id'
    printf '%s\n' "$id" >> "$root/modules"
}

# Read only the generated source, never the system microphone. Check 100 ms
# windows for both non-silence and the expected number of positive crossings.
verify_mic() {
    timeout 10s python3 - "$1" "$2" <<'PY'
import array
import subprocess
import sys
source, hz = sys.argv[1:]
cmd = ['parec', '--raw', '--format=s16le', '--rate=48000', '--channels=1',
       '--latency-msec=30', '--device=' + source]
p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
try:
    for _ in range(50):
        block = p.stdout.read(9600)
        if len(block) != 9600:
            break
        values = array.array('h', block)
        crossings = sum(x <= 0 < y for x, y in zip(values, values[1:]))
        if max(values) > 256 and min(values) < -256 and abs(10*crossings - int(hz)) <= 20:
            sys.exit(0)
    sys.exit(1)
finally:
    p.terminate()
    try:
        p.wait(timeout=1)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
PY
}

init_peer() {
    local peer=$1 hz=$2 base="stellar_$1" dir="$root/$1"
    mkdir "$dir"
    load_module module-null-sink sink_name="${base}_speaker" rate=48000 channels=2
    load_module module-null-sink sink_name="${base}_tone" rate=48000 channels=1
    # Expose a microphone, not a monitor of the speaker carrying remote audio.
    load_module module-remap-source source_name="${base}_mic" \
        master="${base}_tone.monitor" rate=48000 channels=1
    python3 qa/virtual_tone.py "$hz" | pacat --raw --rate=48000 --channels=1 --format=s16le --latency-msec=60 --device="${base}_tone" >"$dir/tone.log" 2>&1 &
    echo "$!" > "$dir/tone-pid"
    # Pulse volumes are cubic. Use normal recording level for the synthetic
    # speech input instead of feeding an already attenuated microphone.
    local level=60%
    if [[ $peer == alice && ${STELLAR_SPEECH_PROBE:-0} == 1 ]]; then level=95%; fi
    pulse set-source-volume "${base}_mic" "$level"
    verify_mic "${base}_mic" "$hz" || fail "$peer virtual microphone check failed"
    printf 'STELLAR_QA %s virtual microphone verified at %s Hz\n' "$peer" "$hz"
    # Warm each independent Wine prefix before the client's 60s pairing timer.
    if ! as_client "$peer" timeout 100s "$wine" wineboot.exe --init > "$dir/client.log" 2>&1 ||
       ! as_client "$peer" timeout 40s "$wine" reg.exe add 'HKCU\Software\Wine\Drivers' \
            /v Audio /t REG_SZ /d pulse /f >> "$dir/client.log" 2>&1; then
        diagnose "$peer"
        fail "$peer Wine setup failed"
    fi
    touch "$dir/ready"
}

check_client() {
    local peer=$1 pid
    read -r pid < "$root/$peer/pid"
    if [[ ! $pid =~ ^[1-9][0-9]*$ ]] || ! kill -0 "$pid" 2>/dev/null ||
       grep -q '^State:[[:space:]]*Z' "/proc/$pid/status" 2>/dev/null; then
        diagnose "$peer"
        fail "$peer Wine client exited"
    fi
}

cleanup() {
    [[ -d $root ]] || return 0
    local peer id failed=0
    for peer in alice bob; do
        if [[ -s $root/$peer/tone-pid ]]; then kill "$(cat "$root/$peer/tone-pid")" 2>/dev/null || true; fi
        [[ -d $root/$peer/prefix ]] || continue
        diagnose "$peer"
        # -k returns nonzero if Wine has already stopped after an early failure.
        as_client "$peer" timeout 8s "$server" -k >/dev/null 2>&1 || true
        as_client "$peer" timeout 12s "$server" -w >/dev/null 2>&1 || failed=1
    done
    if [[ -f $root/modules ]]; then
        while read -r id; do
            [[ $id =~ ^[0-9]+$ ]] && pulse unload-module "$id" || failed=1
        done < <(tac "$root/modules")
    fi
    rm -rf -- "$root"
    [[ $failed == 0 ]] || fail 'Incomplete Wine or virtual device cleanup'
    echo 'STELLAR_QA Wine and virtual media cleanup complete'
}

case ${1:-} in
    init)
        [[ ${2:-} == 1 || ${2:-} == 2 ]] || fail 'Expected init 1 or init 2'
        [[ -n ${DISPLAY:-} ]] || fail 'Missing X display'
        for dep in pactl parec python3 timeout; do
            command -v "$dep" >/dev/null || fail "Missing $dep"
        done
        pulse info >/dev/null || fail 'PulseAudio unavailable'
        mkdir "$root" || fail 'Stale Wine state'
        trap cleanup EXIT
        init_peer alice 500
        if [[ $2 == 2 ]]; then init_peer bob 700; fi
        trap - EXIT
        ;;
    start)
        peer=${2:-}
        [[ $peer == alice || $peer == bob ]] || fail 'Unknown Wine client'
        dir="$root/$peer"
        [[ -f $dir/ready && ! -e $dir/pid ]] || fail 'Unprepared or duplicate Wine client'
        [[ -n ${3:-} && -f $3/stellar_ecc.exe ]] || fail 'Missing Windows QA executable'
        cd -- "$3"
        # Keep the foreground Wine loader's PID for liveness checks. Do not
        # retain open handles to a previous Actions step's stdio pipes.
        ( as_client "$peer" "$wine" ./stellar_ecc.exe --startup ) \
            </dev/null >>"$dir/client.log" 2>&1 &
        printf '%s\n' "$!" > "$dir/pid"
        sleep 1
        check_client "$peer"
        printf 'STELLAR_QA %s Windows process started under Wine\n' "$peer"
        ;;
    status)
        [[ -f $root/alice/pid ]] || fail 'Wine client not started'
        check_client alice
        if [[ -f $root/bob/pid ]]; then check_client bob; fi
        ;;
    stop) cleanup ;;
    *) fail 'Expected init, start, status or stop' ;;
esac
