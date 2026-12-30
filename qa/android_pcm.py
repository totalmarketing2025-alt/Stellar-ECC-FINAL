"""Generate a non-musical signal for the Android emulator's own test microphone.

Keep the host microphone disabled. The stream of guest output is sent to a
virtual PulseAudio speaker on Linux. No sound or credentials are saved.
"""
import json
import os
import re
import getpass
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import grpc
import numpy as np
from google.protobuf.empty_pb2 import Empty
from virtual_tone import tone

RATE = 48000


def controller():
    # Only use the loopback advertisement of the AVD we just created.
    roots = [Path(tempfile.gettempdir()), Path.home()/'.android']
    for env in ('XDG_RUNTIME_DIR','ANDROID_AVD_HOME','ANDROID_USER_HOME','ANDROID_EMULATOR_HOME','LOCALAPPDATA'):
        if os.getenv(env): roots.append(Path(os.environ[env]))
    if os.getenv('LOCALAPPDATA'): roots.append(Path(os.environ['LOCALAPPDATA'])/'Temp')
    state = Path(os.environ['RUNNER_TEMP']) / ('stellar-virtual-sound' if os.name == 'nt' else 'stellar-avd-media')
    roots.extend((state/'android', state/'android/avd', state, Path.home()/'.android/avd'))
    if os.name == 'posix':
        roots.extend([Path('/tmp'), Path('/run/user')/str(os.getuid()),Path('/tmp')/('android-'+getpass.getuser())])
    # The SDK also advertises its exact discovery path. Read only a PID
    # record inside a per-user emulator runtime directory on this host.
    logs = ['probe.out','probe.err'] if os.name == 'nt' else ['emulator.log']
    for f in logs:
        if not (state/f).is_file(): continue
        for line in (state/f).read_text(errors='ignore').splitlines():
            record = re.search(r'(?i)(?:advertising in|discovery file)[: ]+(.+?pid_\d+\.ini)',line)
            if 'grpc' in line.lower() and ('server' in line.lower() or 'error' in line.lower()):
                print("SDK status", dict(active='started' in line.lower(),token='token' in line.lower(),
                                         failed='error' in line.lower()),flush=True)
            if record:
                directory = Path(record[1].strip()).parent
                if directory.name=='running' and directory.parent.name == 'avd':
                    roots.append(directory.parent.parent)
    seen = set()
    name = 'stellar_mixed_api35' if os.name == 'nt' else 'stellar_mixed_'+os.environ.get('STELLAR_API','35')
    exe = 'adb.exe' if os.name == 'nt' else 'adb'
    cmd = [str(Path(os.environ['ANDROID_HOME'])/'platform-tools'/exe),'-s','emulator-5554','emu','avd']
    def avd(key):
        result = subprocess.run([*cmd,key],capture_output=True,text=True,timeout=8)
        return [s.strip() for s in result.stdout.splitlines() if s.strip() and s.strip() != 'OK']
    if name not in avd('name'):
        raise RuntimeError("This is not the owned AVD")
    directories = []
    for line in avd('discoverypath'):
        ad = Path(line)
        if ad.is_absolute() and re.fullmatch(r'pid_[0-9]+(?:_info)?\.ini',ad.name):
            directories.append(ad.parent)
        elif ad.is_absolute() and ad.name=='running':
            directories.append(ad)
    print('SDK controller discovery via console:',bool(directories),flush=True)
    for base in roots:
        directories.extend([base/'avd/running',base/'running',base/'android-unknown/avd/running'])
    for d in dict.fromkeys(directories):
        if d.is_dir():
            for p in d.glob('pid_*.ini'):
                if p.is_symlink() or not p.is_file() or p in seen: continue
                if os.name=='posix' and p.stat().st_uid != os.getuid(): continue
                seen.add(p)
                info = {k.strip():v.strip() for x in p.read_text(errors='replace').splitlines()
                        if '=' in x for k,v in [x.split('=',1)]}
                match = name in (info.get('avd.id'),info.get('avd.name')) or name+'.avd' in info.get('avd.dir','')
                serial_ok = info.get('port.serial','5554')=='5554'
                print("AVD discovery", dict(name=match, serial=serial_ok, port='grpc.port' in info,
                                           token=bool(info.get('grpc.token')),jwt='grpc.jwks' in info),flush=True)
                if not match or not serial_ok: continue
                port = int(info.get('grpc.port',0))
                key = info.get('grpc.token')
                if not key or not 1024 <= port <= 65535: continue
                channel = grpc.insecure_channel('127.0.0.1:'+str(port),options=(('grpc.enable_http_proxy',0),))
                grpc.channel_ready_future(channel).result(timeout=10)
                return channel,(('authorization','Bearer '+key),)
    raise RuntimeError("Test AVD did not publish a local authenticated endpoint")


def packet_source(pb, stop):
    raw = tone(700)
    fmt = pb.AudioFormat(samplingRate=RATE, channels=0, format=1, mode=0)
    size = 2*RATE//50
    deadline = time.monotonic()
    n = 0
    while not stop.is_set():
        yield pb.AudioPacket(format=fmt, timestamp=time.time_ns()//1000, audio=raw[n:n+size])
        n = (n+size)%len(raw)
        deadline += .02
        if deadline < time.monotonic()-.08: deadline = time.monotonic()
        stop.wait(max(0,deadline-time.monotonic()))


def main():
    if os.getenv('RUNNER_ENVIRONMENT')!='github-hosted' or os.getenv('GITHUB_ACTIONS')!='true':
        raise RuntimeError("Hosted test guest only")
    import emulator_controller_pb2 as pb
    from emulator_controller_pb2_grpc import EmulatorControllerStub
    channel, auth = controller()
    client = EmulatorControllerStub(channel)
    if client.getMicrophoneState(Empty(),metadata=auth,timeout=10).realAudioEnabled:
        raise RuntimeError("Refusing an active host input")
    stop = threading.Event()
    stream = client.streamAudio(pb.AudioFormat(samplingRate=RATE,channels=1,format=1),metadata=auth,timeout=520)
    virtual = os.environ.get('STELLAR_TEST_RECORDER') == '1'
    signal = None if virtual else client.injectAudio.future(packet_source(pb,stop),metadata=auth,timeout=520)
    render = None
    if sys.platform == 'linux':
        render = subprocess.Popen(['pacat','--raw','--format=s16le','--channels=2','--rate=48000',
            '--device=stellar_android_out','--latency-msec=40'],stdin=subprocess.PIPE)
    measures = {'frames':0,'blocks':0,'toneBlocks':0}
    def receiver():
        pending = b''
        try:
            for packet in stream:
                if stop.is_set(): break
                if not Path('alice-ready').exists(): continue
                if render: render.stdin.write(packet.audio)
                pending += packet.audio
                while len(pending) >= 19200:
                    block, pending = pending[:19200], pending[19200:]
                    x = np.frombuffer(block, dtype='<i2')[::2].astype(float)/32768
                    power = np.abs(np.fft.rfft((x-x.mean())*np.hanning(len(x))))**2
                    hz = 50 if render else 90
                    measures['frames'] += len(x)
                    measures['blocks'] += 1
                    if np.std(x)>.0001 and power[hz-3:hz+4].sum() > .18*power.sum():
                        measures['toneBlocks'] += 1
        except grpc.RpcError as err:
            if not stop.is_set(): print('Android output stopped',err.code().name,flush=True)
    t=threading.Thread(target=receiver,daemon=True)
    t.start()
    try:
        time.sleep(1)
        if signal is not None and signal.done(): signal.result(); raise RuntimeError('Android audio input closed')
        if not t.is_alive(): raise RuntimeError("Android audio output closed")
        print('Android speaker ready. Host input disabled. Test source:', 'debug recorder' if virtual else 'emulator PCM',flush=True)
        Path('avd-pcm-ready').touch()
        deadline = time.monotonic()+490
        while not Path('avd-pcm-stop').exists() and time.monotonic()<deadline:
            if signal is not None and signal.done(): signal.result(); raise RuntimeError('Android audio input closed')
            if not t.is_alive(): raise RuntimeError('Android playback stopped')
            time.sleep(.25)
    finally:
        stop.set()
        stream.cancel()
        if signal is not None: signal.cancel()
        channel.close()
        t.join(2)
        if render:
            render.terminate()
            render.wait(timeout=3)
        print('Android playback',json.dumps(measures),flush=True)
        Path('qa-results').mkdir(exist_ok=True)
        Path('qa-results/android-output.json').write_text(json.dumps(measures))
    if measures['toneBlocks']<8: raise RuntimeError('No sustained Windows tone on Android speaker')


if __name__ == '__main__':
    try:
        main()
    except grpc.RpcError as error:
        print('Emulator interface error',error.code().name)
        sys.exit(1)
