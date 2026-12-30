"""Check only the two virtual speakers. Discard the audio as it arrives."""
import asyncio
import json
import os
import signal
import subprocess
import sys
import threading
from pathlib import Path

import numpy as np
import media_server as server
from verify_calls import callers


def power(block, expect, local, details=None):
    x = np.frombuffer(block, dtype='<i2').astype(float) / 32768.
    x -= x.mean()
    hz = np.fft.rfftfreq(len(x), 1/16000)
    energy = np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2
    total = max(energy.sum(), 1e-12)
    wanted = energy[np.abs(hz-expect) <= 30].sum() / total
    wrong = energy[np.abs(hz-local) <= 30].sum() / total
    rms = np.sqrt(np.mean(x*x))
    if details is not None:
        details.append((int(round(rms*1000000)), int(hz[energy.argmax()]), int(wanted*100), int(wrong*100)))
    return bool(rms > 0.0001 and wanted > 0.18 and wanted > wrong * 2)


class Monitor:
    def __init__(self, sink, remote, own):
        self.sink, self.remote, self.own = sink, remote, own
        self.hits = self.blocks = 0
        self.details = []
        self.lock = threading.Lock()
        self.proc = subprocess.Popen(['parec', '--raw', '--rate=16000', '--channels=1',
            '--format=s16le', '--latency-msec=30', '--device='+sink+'.monitor'],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def read(self):
        while True:
            block = self.proc.stdout.read(3200)
            if len(block) < 3200:
                return
            # Publish counters and sample metadata atomically to the barrier reader.
            with self.lock:
                self.hits += int(power(block, self.remote, self.own, self.details))
                self.blocks += 1

    def snapshot(self, start=None):
        with self.lock:
            return (self.blocks, self.hits) if start is None else (
                self.blocks, self.hits, list(self.details[start:self.blocks]))

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(2)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.thread.join(2)


async def main():
    if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted": return 2
    mixed = '--ice' in sys.argv
    outage_pid = int(os.environ.get('STELLAR_QA_TURN_PID', '0'))
    if outage_pid and (not mixed or sys.platform != 'linux' or outage_pid <= 1):
        raise RuntimeError('Network outage requires the private Linux TURN process')
    outage_paused, outage_events = False, set()
    monitors = [Monitor("stellar_alice_speaker", 700, 500),
                Monitor("stellar_android_out" if mixed else "stellar_bob_speaker", 500, 700)]
    original_send = server.send
    recording, finished, measurements, switches = {}, set(), [], []
    async def observed(writer, packet):
        nonlocal outage_paused
        if packet.get('op') == 'start':
            packet = {**packet, 'networkOutage': bool(outage_pid)}
        if packet.get('op') == 'barrier':
            stage = packet['stage']
            if outage_pid and stage in {'voice_network_down','voice_network_up',
                                         'video_network_down','video_network_up'} and stage not in outage_events:
                down = stage.endswith('_down')
                if outage_paused == down:
                    raise RuntimeError('Unexpected local TURN outage sequence')
                os.kill(outage_pid, signal.SIGSTOP if down else signal.SIGCONT)
                outage_paused = down
                outage_events.add(stage)
                print('STELLAR_NETWORK', stage, flush=True)
            if stage.endswith('_listen') and stage not in recording:
                recording[stage] = [m.snapshot() for m in monitors]
            elif stage.endswith('_checked') and stage not in finished:
                finished.add(stage)
                label = stage.removesuffix('_checked')
                call, state = label.rsplit('_', 1)
                for i, (blocks, hits) in enumerate(recording[label+'_listen']):
                    sink = monitors[i]
                    end, end_hits, details = sink.snapshot(blocks)
                    total, tones = end - blocks, end_hits - hits
                    quiet = state == 'muted' and server.PEERS[i] != callers[call]
                    peaks = [r[0] for r in details]
                    passed = total >= 10 and (tones == 0 if quiet else
                                              tones >= max(4,total*.25))
                    item = {'stage':label, 'speaker':server.PEERS[i], 'expectSilence':quiet,
                            'blocks':total,'toneBlocks':tones,'peakRmsMicro':max(peaks, default=0),
                            'ok':passed}
                    switches.append(item)
                    print('VIRTUAL_MUTE', json.dumps(item), flush=True)
            elif stage.endswith('_sample') and stage not in recording:
                recording[stage] = [m.snapshot() for m in monitors]
            elif stage.endswith('_measured') and stage not in finished:
                finished.add(stage)
                name = stage.removesuffix('_measured')
                for index, (blocks, hits) in enumerate(recording[name+'_sample']):
                    m = monitors[index]
                    end, end_hits, details = m.snapshot(blocks)
                    count, detected = end - blocks, end_hits - hits
                    passed = count >= 10 and detected >= 4 and detected >= count*0.25
                    item = {'stage':name, 'speaker':server.PEERS[index], 'expectedHz':m.remote,
                            'blocks':count, 'toneBlocks':detected, 'ok':passed}
                    if count > 0:
                        picked = np.array(details)
                        item['rmsMicro'], item['peakHz'], item['wantedPct'], item['ownPct'] = map(int, np.median(picked, axis=0))
                    measurements.append(item)
                    print('VIRTUAL_SPEAKER', json.dumps(item), flush=True)
        await original_send(writer, packet)
    server.send = observed
    phases = ['voice_initial','video_initial','reverse_voice_initial','reverse_video_initial',
              'voice_upgrade','voice_upgrade_late','voice_b_stopped','voice_caller_upgrade',
              'voice_caller_upgrade_late','voice_off','video_off','reverse_voice_off','reverse_video_off']
    for label in phases:
        sys.argv.extend(['--require', label,'--require', label+'_pcm'])
    if outage_pid:
        phases += ['voice_recovered','video_recovered']
        for call in ('voice','video'):
            for phase in ('network_blocked','network_resumed','recovered','recovered_pcm'):
                sys.argv.extend(['--require', f'{call}_{phase}'])
    for phase in ('voice','video','reverse_voice','reverse_video','decline','denied','old'):
        sys.argv.extend(['--require', phase+'_cleanup'])
    try:
        rc = await server.main()
    finally:
        if outage_paused:
            os.kill(outage_pid, signal.SIGCONT)
        for m in monitors: m.stop()
    data = json.loads(Path('qa-results/media.json').read_text())
    data['networkOutage'] = bool(outage_pid)
    data['networkEvents'] = sorted(outage_events)
    Path('qa-results/media.json').write_text(json.dumps(data, indent=2))
    roles = {x['name']:x['values']['android'] for x in data['metrics'] if x['stage']=='platform'}
    expected = {(name,phase) for name in server.PEERS for phase in phases}
    measured = {(item['speaker'],item['stage']) for item in measurements if item['ok']}
    observed_switches = {(m['speaker'],m['stage']) for m in switches if m['ok']}
    expected_switches = {(p,call+'_'+action) for p in server.PEERS for call in callers
                         for action in ('muted','restored')}
    print(f"STELLAR_MUTE confirmed {len(observed_switches)}/{len(expected_switches)} speaker states")
    outage_ok = not outage_pid or outage_events == {
        'voice_network_down','voice_network_up','video_network_down','video_network_up'}
    ok = (outage_ok and observed_switches == expected_switches and len(switches) == len(expected_switches)
          and rc == 0 and roles == {'alice':0,'bob':int(mixed)}
          and expected == measured and len(measurements)==len(expected))
    summary = {'ok':ok, 'roles':roles, 'speakers':measurements, 'switches':switches,
               'confirmed':len(measured), 'required':len(expected)}
    print(f"STELLAR_OUTPUT confirmed {len(measured)}/{len(expected)} tone intervals, client result {rc}, pass={ok}")
    Path('qa-results/speakers.json').write_text(json.dumps(summary,indent=2))
    return 0 if ok else 1

if __name__ == '__main__':
    raise SystemExit(asyncio.run(main()))
