"""Synthetic negative controls for the independent two-peer call audit."""
import unittest

if __package__:
    from .verify_calls import verify
else:
    from verify_calls import verify


def fixture(mixed=False):
    rows = []
    for peer in ("alice", "bob"):
        def add(stage, **values):
            rows.append({"name": peer, "stage": stage, "ok": True, "values": values})

        android = int(mixed and peer == "bob")
        add("platform", android=android, windows=1 - android)
        for kind in ("voice", "video", "reverse_voice", "reverse_video", "decline", "denied", "old"):
            add(kind + "_offer")
            add(kind + "_cleanup")
        for call in ("voice", "video", "reverse_voice", "reverse_video"):
            caller = (call in ("voice", "reverse_video")) == (peer == "alice")
            add(call + "_connected")
            if caller:
                add(call + "_mute_again")
            for mode in ("muted", "restored"):
                quiet = mode == "muted" and not caller
                add(call + "_" + mode, silence=int(quiet), rxAudio=0 if quiet else 105,
                    energyMicro=1 if quiet else 400, rxSamples=100800, concealed=0, durationMs=2100)

        # Directions are specified from Alice's perspective in each group.
        for sends, receives, stages in (
            (0, 0, "voice_initial voice_b_stopped voice_off reverse_voice_initial reverse_voice_off"),
            (0, 1, "voice_upgrade voice_upgrade_late reverse_video_off"),
            (1, 0, "voice_caller_upgrade voice_caller_upgrade_late video_off"),
            (1, 1, "video_initial reverse_video_initial"),
        ):
            tx, rx = (sends, receives) if peer == "alice" else (receives, sends)
            for phase in stages.split():
                add(phase, uiLocal=tx, uiRemote=rx, capture=tx, txFrames=50*tx, rxFrames=50*rx,
                    txPackets=60*tx, rxVideo=60*rx, videoSections=1, boundVideo=1, selectedBound=1,
                    txAudio=120, rxAudio=120)
                add(phase + "_pcm", txAudio=120, rxAudio=120, rxSamples=115200, concealed=10,
                    durationMs=2400, energyReported=1, samplesReported=1, energyMicro=500, levelMicro=300)
    return {"ok": True, "done": ["alice", "bob"], "metrics": rows}


def row(data, peer, stage):
    return next(r for r in data["metrics"] if r["name"] == peer and r["stage"] == stage)


class CallAuditTests(unittest.TestCase):
    def test_original_totals_exclude_mute_and_restore(self):
        for mixed in (False, True):
            result = verify(fixture(mixed), mixed)
            for peer in ("alice", "bob"):
                self.assertEqual(len(result[peer]), 13)
                self.assertEqual(sum(p["rxSamples"] for p in result[peer]), 13 * 115200)
                for mode, quiet in (("muted", 2), ("restored", 0)):
                    self.assertEqual(len(result[mode][peer]), 4)
                    self.assertEqual(sum(p["silence"] for p in result[mode][peer]), quiet)
        with self.assertRaises(ValueError):
            verify(fixture(True), False)

    def test_muted_receiver_may_advance_in_silence_only(self):
        data = fixture()
        muted = row(data, "bob", "voice_muted")["values"]
        muted.update(rxAudio=0, energyMicro=0, concealed=muted["rxSamples"])
        verify(data, False)
        muted["concealed"] += 1
        with self.assertRaises(ValueError):
            verify(data, False)
        for peer, phase in (("alice","voice_muted"), ("bob","voice_restored")):
            data = fixture()
            live = row(data, peer, phase)["values"]
            live["concealed"] = live["rxSamples"]
            with self.assertRaises(ValueError):
                verify(data, False)

    def test_ui_and_counters_cannot_agree_on_the_wrong_video_direction(self):
        for stage in ("voice_upgrade", "voice_caller_upgrade_late", "video_off", "reverse_video_off"):
            with self.subTest(stage=stage), self.assertRaises(ValueError):
                data = fixture()
                a, b = (row(data, peer, stage) for peer in ("alice", "bob"))
                a["values"], b["values"] = b["values"], a["values"]
                verify(data, False)

    def test_reject_bad_counters_even_if_client_reports_success(self):
        for peer, stage, changes in (
            ("alice", "voice_initial_pcm", {"energyReported": 0, "energyMicro": -1}),
            ("alice", "voice_initial_pcm", {"samplesReported": 0, "rxSamples": -1}),
            ("alice", "voice_initial_pcm", {"txAudio": 119}),
            ("alice", "voice_initial_pcm", {"durationMs": 0}),
            ("alice", "voice_initial_pcm", {"concealed": -1}),
            ("alice", "voice_initial_pcm", {"concealed": 115200}),
            ("alice", "voice_off", {"capture": 1}),
            ("alice", "voice_off", {"txPackets": 1}),
            ("bob", "video_initial", {"rxFrames": 0}),
            ("bob", "voice_muted", {"silence": 0}),
            ("bob", "voice_muted", {"energyMicro": 2}),
            ("bob", "voice_muted", {"rxSamples": 0}),
            ("bob", "voice_muted", {"durationMs": -1}),
            ("alice", "voice_muted", {"energyMicro": 0}),
            ("alice", "reverse_voice_restored", {"energyMicro": 1}),
            ("bob", "reverse_video_restored", {"rxAudio": 0}),
        ):
            with self.subTest(peer=peer, stage=stage, changes=changes), self.assertRaises(ValueError):
                data = fixture()
                row(data, peer, stage)["values"].update(changes)
                verify(data, False)

    def test_outage_requires_packet_loss_and_same_call_recovery(self):
        import copy
        data = fixture(True)
        data.update(networkOutage=True, networkEvents=[
            "voice_network_down", "voice_network_up", "video_network_down", "video_network_up"])
        for peer in ("alice", "bob"):
            for name in ("voice", "video"):
                for suffix, values in (
                    ("network_blocked", {"sameCall":1, "rxAudio":0, "rxVideo":0, "reconnecting":1}),
                    ("network_resumed", {"sameCall":1}),
                ):
                    data["metrics"].append({"name":peer, "stage":name+"_"+suffix, "ok":True, "values":values})
                for suffix in ("", "_pcm"):
                    new = copy.deepcopy(row(data, peer, name+"_initial"+suffix))
                    new["stage"] = name+"_recovered"+suffix
                    data["metrics"].append(new)
        self.assertEqual(len(verify(data, True, True)["alice"]), 15)
        with self.assertRaises(ValueError):
            verify(fixture(True), True, True)
        for stage, changes in (("voice_network_blocked", {"rxAudio":1}),
                               ("video_network_blocked", {"rxVideo":1}),
                               ("voice_network_resumed", {"sameCall":0}),
                               ("video_recovered_pcm", {"energyMicro":0})):
            broken = copy.deepcopy(data)
            row(broken, "alice", stage)["values"].update(changes)
            with self.assertRaises(ValueError):
                verify(broken, True, True)
        broken = copy.deepcopy(data)
        broken["networkEvents"].pop()
        with self.assertRaises(ValueError):
            verify(broken, True, True)

    def test_reject_missing_or_duplicate_windows(self):
        for stage in ("voice_initial_pcm", "video_muted", "reverse_video_restored"):
            for duplicate in (False, True):
                with self.subTest(stage=stage, duplicate=duplicate), self.assertRaises(ValueError):
                    data = fixture()
                    item = row(data, "alice", stage)
                    if duplicate:
                        data["metrics"].append(item)
                    else:
                        data["metrics"].remove(item)
                    verify(data, False)


if __name__ == "__main__":
    unittest.main()
