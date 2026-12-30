"""Audit the fixed call matrix on both sides; keep only aggregate counters."""
import json
from pathlib import Path
from sys import argv

pairs = {
    "voice": ("alice", False),
    "reverse_voice": ("bob", False),
    "video": ("bob", True),
    "reverse_video": ("alice", True)
}
peers = ("alice", "bob")
phases = ["voice_upgrade","voice_upgrade_late","voice_b_stopped","voice_caller_upgrade","voice_caller_upgrade_late"]
phases += [f"{name}_{suffix}" for name in pairs for suffix in ("initial","off")]


def verify(data, mixed):
    def require(ok, message):
        if not ok:
            raise ValueError(message)
    require(data.get("ok") is True and sorted(data.get("done", [])) == list(peers), "Incomplete server result")
    results = {}
    for peer in peers:
        def check(stage):
            records = [row for row in data["metrics"] if row["name"] == peer and row["stage"] == stage]
            require(len(records) == 1 and records[0]["ok"] is True, f"{peer} {stage}")
            return records[0]['values']
        os = check("platform")
        android = int(mixed and peer == "bob")
        require(os == {"android":android, "windows":1-android}, "Unexpected pair of clients")
        for kind in [*pairs, "decline","denied","old"]:
            check(kind+"_offer")
            check(kind+"_cleanup")
        for name in pairs:
            check(name+"_connected")
            # Only the originator toggles its microphone in each cycle.
            # Check the event on that side and reject a mislabeled copy.
            if pairs[name][0] == peer:
                check(name+"_mute_again")
            else:
                require(not any(row["name"] == peer and row["stage"] == name+"_mute_again"
                                for row in data["metrics"]), "Unexpected remote mute assertion")
        entries = []
        for phase in phases:
            p = check(phase)
            s = check(phase+"_pcm")
            for k in ("txAudio", "rxAudio"):
                require(p[k] == s[k] and p[k] > 0, f"{peer} {phase} {k}")
            require(s['energyMicro'] > 0 or (not s['energyReported'] and s['levelMicro']>0),
                    "No remote audio energy")
            require(not s['samplesReported'] or s['rxSamples']>max(s['concealed'],0),
                    "Missing audio samples")
            require((p['rxFrames']>0) == bool(p['uiRemote']) and
                    (p['txFrames']>0) == bool(p['uiLocal']), "Unexpected video counter")
            if phase.endswith('_initial'):
                wantVideo = pairs[phase.removesuffix('_initial')][1]
                require(p['uiRemote']==p['uiLocal']==int(wantVideo), "Wrong initial video state")
            entries.append({**s, 'phase':phase, 'rxFrames':p['rxFrames'], 'txFrames':p['txFrames']})
        results[peer] = entries
    return results


if __name__ == '__main__':
    root = Path('qa-results')
    data = json.loads((root/'media.json').read_text())
    result = verify(data, argv[1]=='mixed')
    for peer, entries in result.items():
        print('CALL_VERIFIED',peer,'windows' if peer=='alice' or argv[1]!='mixed' else 'android',
              json.dumps({k:sum(p[k] for p in entries) for k in
                ('txAudio','rxAudio','rxSamples','concealed','rxFrames','txFrames')}))
    (root/'verified.json').write_text(json.dumps(result, indent=2))
