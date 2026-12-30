"""Independently check the fixed two-client call matrix using numeric counters."""
import json
from pathlib import Path
from sys import argv

peers = ("alice", "bob")
callers = {"voice": "alice", "reverse_voice": "bob", "video": "bob", "reverse_video": "alice"}

# Each entry lists expected video senders, independently of the client's UI.
# In the two video calls the caller alone turns the camera off.
video_senders = {
    "voice_initial": (),
    "voice_upgrade": ("bob",),
    "voice_upgrade_late": ("bob",),
    "voice_b_stopped": (),
    "voice_caller_upgrade": ("alice",),
    "voice_caller_upgrade_late": ("alice",),
    "voice_off": (),
    "video_initial": peers,
    "video_off": ("alice",),
    "reverse_voice_initial": (),
    "reverse_voice_off": (),
    "reverse_video_initial": peers,
    "reverse_video_off": ("bob",),
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def counter(values, key, stage):
    value = values.get(key)
    # Missing native counters use -1. Booleans must not count as integers.
    require(type(value) is int and value >= 0, f"{stage} missing or invalid {key}")
    return value


def check_audio(values, stage, silent):
    audio = {k: counter(values, k, stage) for k in
             ("rxAudio", "rxSamples", "concealed", "durationMs", "energyMicro")}
    require(audio["durationMs"] > 0 and 0 < audio["rxSamples"] >= audio["concealed"],
            f"{stage} missing decoder time")
    # Disabling the sender can stop RTP entirely. The WebRTC receiver
    # advances its clock with silence, reporting all samples as concealed.
    # Never count those as recovered speech or accept this for an active peer.
    if silent:
        require(audio["energyMicro"] <= 1, f"{stage} audible during mute")
    else:
        require(audio["rxSamples"] > audio["concealed"] and
                audio["rxAudio"] > 0 and audio["energyMicro"] > 1,
                f"{stage} missing remote audio")
    return audio


def check_video(values, stage, local, remote):
    for key in ("videoSections", "boundVideo", "selectedBound"):
        require(counter(values, key, stage) == 1, f"{stage} unexpected {key}")
    for key, expected in (("uiLocal", local), ("capture", local), ("uiRemote", remote)):
        require(counter(values, key, stage) == int(expected), f"{stage} unexpected {key}")
    for key, expected in (("txFrames", local), ("rxFrames", remote),
                          ("txPackets", local), ("rxVideo", remote)):
        require((counter(values, key, stage) > 0) == expected, f"{stage} unexpected {key}")


def verify(data, mixed, require_outage=False):
    require(data.get("ok") is True and sorted(data.get("done", [])) == list(peers),
            "Incomplete server result")
    rows = {}
    for row in data["metrics"]:
        key = row["name"], row["stage"]
        require(key[0] in peers and key not in rows and row.get("ok") is True,
                "Unexpected peer, duplicate or failed metric")
        rows[key] = row["values"]

    outage = data.get("networkOutage") is True
    require(not require_outage or (mixed and outage), "Required real TURN outage absent")
    phases = dict(video_senders)
    if outage:
        require(mixed and set(data.get("networkEvents", [])) == {
            "voice_network_down", "voice_network_up", "video_network_down", "video_network_up"},
            "Missing TURN interruption or restoration")
        phases.update(voice_recovered=(), video_recovered=peers)
    results = {peer: [] for peer in peers}
    for mode in ("muted", "restored"):
        results[mode] = {peer: [] for peer in peers}
    for peer, other in zip(peers, reversed(peers)):
        def check(stage):
            require((peer, stage) in rows, f"{peer} missing {stage}")
            return rows[peer, stage]

        android = int(mixed and peer == "bob")
        require(check("platform") == {"android": android, "windows": 1 - android},
                "Unexpected pair of clients")
        for kind in (*callers, "decline", "denied", "old"):
            check(kind + "_offer")
            check(kind + "_cleanup")
        for name, caller in callers.items():
            check(name + "_connected")
            require(((peer, name + "_mute_again") in rows) == (caller == peer),
                    f"{peer} {name} wrong mute action")
            for mode in ("muted", "restored"):
                phase = f"{name}_{mode}"
                label = f"{peer} {phase}"
                v = check(phase)
                # The caller mutes. The callee hears silence, the caller still hears audio.
                silent = mode == "muted" and peer != caller
                require(counter(v, "silence", label) == int(silent), f"{label} wrong direction")
                audio = check_audio(v, label, silent)
                results[mode][peer].append({"phase": phase, "silence": int(silent), **audio})

        if outage:
            for name in ("voice", "video"):
                stage = name + "_network_blocked"
                blocked = check(stage)
                require(counter(blocked, "sameCall", stage) == 1 and
                        counter(blocked, "rxAudio", stage) == 0 and
                        counter(blocked, "rxVideo", stage) == 0 and
                        counter(blocked, "reconnecting", stage) in (0, 1),
                        stage + " did not interrupt media while preserving the call")
                stage = name + "_network_resumed"
                require(counter(check(stage), "sameCall", stage) == 1,
                        stage + " resumed a different call")
        for phase, senders in phases.items():
            label = f"{peer} {phase}"
            p, s = check(phase), check(phase + "_pcm")
            check_video(p, label, peer in senders, other in senders)
            for flag in ("energyReported", "samplesReported"):
                require(counter(s, flag, label) == 1, f"{label} missing {flag}")
            audio = check_audio(s, label, False)
            for k in ("txAudio", "rxAudio"):
                require(counter(p, k, label) == counter(s, k, label) > 0, f"{label} {k} mismatch")
            results[peer].append({"phase": phase, **audio, "txAudio": p["txAudio"],
                                  "rxFrames": p["rxFrames"], "txFrames": p["txFrames"]})
    return results


def main(mode):
    require(mode in ("desktop", "mixed"), "Expected desktop or mixed")
    root = Path("qa-results")
    data = json.loads((root / "media.json").read_text())
    result = verify(data, mode == "mixed", "--require-outage" in argv[2:])
    for peer in peers:
        platform = "android" if mode == "mixed" and peer == "bob" else "windows"
        print("CALL_VERIFIED", peer, platform,
              json.dumps({k: sum(p[k] for p in result[peer]) for k in
                          ("txAudio", "rxAudio", "rxSamples", "concealed", "rxFrames", "txFrames")}))
        for state in ("muted", "restored"):
            rows = result[state][peer]
            print(state.upper() + "_VERIFIED", peer, platform, json.dumps({
                "windows": len(rows), "silent": sum(r["silence"] for r in rows),
                "rxSamples": sum(r["rxSamples"] for r in rows),
                "concealed": sum(r["concealed"] for r in rows),
            }))
    (root / "verified.json").write_text(json.dumps(result, indent=2))


if __name__ == "__main__":
    main(argv[1])
