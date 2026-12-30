"""Check only the two virtual speakers. Discard the audio as it arrives."""
import asyncio
import json
import os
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
            self.hits += int(power(block, self.remote, self.own, self.details))
            self.blocks += 1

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
    monitors = [Monitor("stellar_alice_speaker", 700, 500),
                Monitor("stellar_android_out" if mixed else "stellar_bob_speaker", 500, 700)]
    original_send = server.send
    recording, finished, measurements, switches = {}, set(), [], []
    async def observed(writer, packet):
        if packet.get('op') == 'barrier':
            stage = packet['stage']
            if stage.endswith('_listen') and stage not in recording:
                recording[stage] = [(m.blocks, m.hits) for m in monitors]
            elif stage.endswith('_checked') and stage not in finished:
                finished.add(stage)
                label = stage.removesuffix('_checked')
                call, state = label.rsplit('_', 1)
                for i, (blocks, hits) in enumerate(recording[label+'_listen']):
                    sink = monitors[i]
                    total, tones = sink.blocks - blocks, sink.hits - hits
                    quiet = state == 'muted' and server.PEERS[i] != callers[call]
                    peaks = [r[0] for r in sink.details[blocks:blocks+total]]
                    passed = total >= 10 and (tones == 0 if quiet else
                                              tones >= max(4,total*.25))
                    item = {'stage':label, 'speaker':server.PEERS[i], 'expectSilence':quiet,
                            'blocks':total,'toneBlocks':tones,'peakRmsMicro':max(peaks, default=0),
                            'ok':passed}
                    switches.append(item)
                    print('VIRTUAL_MUTE', json.dumps(item), flush=True)
            elif stage.endswith('_sample') and stage not in recording:
                recording[stage] = [(m.blocks, m.hits) for m in monitors]
            elif stage.endswith('_measured') and stage not in finished:
                finished.add(stage)
                name = stage.removesuffix('_measured')
                for index, (blocks, hits) in enumerate(recording[name+'_sample']):
                    m = monitors[index]
                    count, detected = m.blocks - blocks, m.hits - hits
                    passed = count >= 10 and detected >= 4 and detected >= count*0.25
                    item = {'stage':name, 'speaker':server.PEERS[index], 'expectedHz':m.remote,
                            'blocks':count, 'toneBlocks':detected, 'ok':passed}
                    if count > 0:
                        picked = np.array(m.details[blocks:blocks+count])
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
    for phase in ('voice','video','reverse_voice','reverse_video','decline','denied','old'):
        sys.argv.extend(['--require', phase+'_cleanup'])
    try:
        rc = await server.main()
    finally:
        for m in monitors: m.stop()
    data = json.loads(Path('qa-results/media.json').read_text())
    roles = {x['name']:x['values']['android'] for x in data['metrics'] if x['stage']=='platform'}
    expected = {(name,phase) for name in server.PEERS for phase in phases}
    measured = {(item['speaker'],item['stage']) for item in measurements if item['ok']}
    observed_switches = {(m['speaker'],m['stage']) for m in switches if m['ok']}
    expected_switches = {(p,call+'_'+action) for p in server.PEERS for call in callers
                         for action in ('muted','restored')}
    print(f"STELLAR_MUTE confirmed {len(observed_switches)}/{len(expected_switches)} speaker states")
    ok = (observed_switches == expected_switches and len(switches) == len(expected_switches)
          and rc == 0 and roles == {'alice':0,'bob':int(mixed)}
          and expected == measured and len(measurements)==len(expected))
    summary = {'ok':ok, 'roles':roles, 'speakers':measurements, 'switches':switches,
               'confirmed':len(measured), 'required':len(expected)}
    print(f"STELLAR_OUTPUT confirmed {len(measured)}/{len(expected)} tone intervals, client result {rc}, pass={ok}")
    Path('qa-results/speakers.json').write_text(json.dumps(summary,indent=2))
    return 0 if ok else 1

if __name__ == '__main__':
    raise SystemExit(asyncio.run(main()))
