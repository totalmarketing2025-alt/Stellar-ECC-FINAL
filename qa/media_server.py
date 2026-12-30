"""Single-use loopback signaling broker with optional generated WebRTC sources."""
import argparse
import asyncio
import json
import logging
import math
import os
from pathlib import Path
import re
import time


PEERS = ("alice", "bob")
# Nonempty, deliberately local test STUN entry for clients requiring a URL.
LOCAL_ICE = {
    "iceServers": [{"urls": ["stun:127.0.0.1:9"]}],
    "sdpSemantics": "unified-plan",
    "iceTransportPolicy": "all",
}
READY, FIRST = Path("media-ready"), Path("alice-ready")


class TestFailure(Exception):
    """Only fixed text and checked labels may be reported."""


def label(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z][A-Za-z0-9_. /-]{0,47}", value):
        raise TestFailure("Invalid stage label")
    return value


def metric(name, packet):
    ok, values = packet.get("ok"), packet.get("values", {})
    if type(ok) is not bool or not isinstance(values, dict):
        raise TestFailure("Malformed metric")
    if any(type(v) not in (int, bool, float) or not math.isfinite(v) for v in values.values()):
        raise TestFailure("Invalid metric value")
    return {"name": name, "stage": label(packet.get("stage")), "ok": ok,
            "values": {label(k): v for k, v in values.items()}}


async def send(writer, packet):
    writer.write(json.dumps(packet, allow_nan=False).encode() + b"\n")
    await writer.drain()


async def offer_source(packet, sources):
    # Never touch a system camera or microphone. No external ICE discovery.
    from aiortc import AudioStreamTrack, RTCConfiguration, RTCPeerConnection, VideoStreamTrack
    from av import VideoFrame

    class TestAudio(AudioStreamTrack):
        # Use a continuous test tone so synthetic silence does not trigger DTX.
        async def recv(self):
            import array
            frame = await super().recv()
            tone = array.array('h', (int(4500 * math.sin(
                2 * math.pi * 500 * (frame.pts + n) / frame.sample_rate))
                for n in range(frame.samples)))
            frame.planes[0].update(tone.tobytes())
            return frame

    class ColorTrack(VideoStreamTrack):
        async def recv(self):
            # Match a low-frame-rate test webcam on nested WHPX guests.
            # Advance the RTP clock at 90 kHz without enqueueing 30 frames/s
            # for a software decoder that cannot drain that queue in time.
            low_rate = os.environ.get("STELLAR_WHPX_CAMERA") == "10"
            pts, base = await self.next_timestamp()
            if low_rate:
                for _ in range(2):
                    pts, base = await self.next_timestamp()
            frame = VideoFrame(320, 240, "yuv420p")
            tick = pts // 3000
            for plane, value in zip(frame.planes, (64 + tick % 144, 120, 80 + tick % 96)):
                plane.update(bytes([value]) * plane.buffer_size)
            frame.pts, frame.time_base = pts, base
            return frame

    audio, video = packet.get("audio"), packet.get("video")
    if type(audio) is not bool or type(video) is not bool or not (audio or video):
        raise TestFailure("Invalid track selection")
    if len(sources) >= 64:
        raise TestFailure("Too many test sources")
    pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    sources.append(pc)
    if audio:
        pc.addTransceiver(TestAudio(), direction="sendonly")
    if video:
        pc.addTransceiver(ColorTrack(), direction="sendonly")
    await pc.setLocalDescription(await pc.createOffer())
    if pc.iceGatheringState != "complete":
        raise TestFailure("Source gathering incomplete")
    return pc


async def exchange(ice, report, required, port=18782):
    queue = asyncio.Queue()
    clients, waiting, sources, tasks = {}, {}, [], []
    report.update(metrics=[], barriers=[], done=[], signals=dict.fromkeys(PEERS, 0),
                  sources=dict.fromkeys(PEERS, 0))

    def accept(reader, writer):
        if len(clients) + queue.qsize() >= 2:
            writer.close()
        else:
            queue.put_nowait((reader, writer))

    async def receive(name, peer):
        reader, writer = clients[name]
        pending = None
        while True:
            raw = await reader.readline()
            if not raw:
                raise TestFailure(f"{name} disconnected before done")
            packet = json.loads(raw)
            if not isinstance(packet, dict):
                raise TestFailure("Invalid packet")
            op = packet.get("op")
            if op == "signal" and isinstance(packet.get("payload"), dict):
                report["signals"][name] += 1
                await send(clients[peer][1], packet)
            elif op == "source":
                if pending is not None:
                    raise TestFailure(f"{name} overlapping source requests")
                pending = await offer_source(packet, sources)
                await send(writer, {"op": "source", "type": "offer", "sdp": pending.localDescription.sdp})
            elif op == "sourceAnswer":
                from aiortc import RTCSessionDescription
                if pending is None or not isinstance(packet.get("sdp"), str):
                    raise TestFailure(f"{name} invalid source answer")
                await pending.setRemoteDescription(RTCSessionDescription(sdp=packet["sdp"], type="answer"))
                report["sources"][name] += 1
                pending = None
            elif op == "barrier":
                stage = label(packet.get("stage"))
                if name in waiting or (peer in waiting and waiting[peer] != stage):
                    raise TestFailure(f"Barrier mismatch at {stage}")
                waiting[name] = stage
                if peer in waiting:
                    waiting.clear()
                    report["barriers"].append(stage)
                    for _, output in clients.values():
                        await send(output, {"op": "barrier", "stage": stage})
            elif op == "metric":
                item = metric(name, packet)
                report["metrics"].append(item)
                print("STELLAR_QA", json.dumps(item), flush=True)
            elif op == "error":
                stage = label(packet.get("stage", "unknown"))
                reason = packet.get("reason")
                if not isinstance(reason, str) or not re.fullmatch(r"[A-Za-z_]{1,40}", reason):
                    reason = "client error"
                for key in ("platformCode","sites"):
                    val = packet.get(key)
                    if isinstance(val, str) and re.fullmatch("[A-Za-z_0-9.: ]{1,250}", val):
                        print("STELLAR_QA", key, val, flush=True)
                raise TestFailure(f"{name} at {stage}: {reason}")
            elif op == "done":
                if waiting or pending is not None:
                    raise TestFailure("Incomplete barrier or source negotiation")
                report["done"].append(name)
                return
            else:
                raise TestFailure(f"{name} unknown or malformed packet")

    server = await asyncio.start_server(accept, "127.0.0.1", port, limit=256 * 1024)
    try:
        READY.touch()
        for name in PEERS:
            clients[name] = await queue.get()
            if name == "alice":
                FIRST.touch()
            print("STELLAR_QA connected", name, flush=True)
        server.close()
        for name, peer in zip(PEERS, reversed(PEERS)):
            await send(clients[name][1], {"op": "start", "name": name, "peer": peer, "ice": ice[name]})
        tasks = [asyncio.create_task(receive(name, peer)) for name, peer in zip(PEERS, reversed(PEERS))]
        await asyncio.gather(*tasks)
        for name in PEERS:
            seen = {m["stage"] for m in report["metrics"] if m["name"] == name}
            if not seen or not required.issubset(seen):
                raise TestFailure(f"{name} missing required metrics")
            if not report["signals"][name]:
                raise TestFailure(f"{name} no app signaling")
        if not all(item["ok"] for item in report["metrics"]):
            raise TestFailure("One or more media metrics failed")
    finally:
        server.close()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        for _, writer in clients.values():
            writer.close()
        while not queue.empty():
            queue.get_nowait()[1].close()
        await server.wait_closed()
        await asyncio.gather(*(pc.close() for pc in sources), return_exceptions=True)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ice", type=Path, help="JSON RTCConfiguration or per-peer alice/bob object")
    parser.add_argument("--timeout", type=int, default=360)
    parser.add_argument("--require", action="append", default=[], help="metric required from both peers")
    args = parser.parse_args()
    # Suppress raw SDP, candidates and platform details from third-party logs.
    logging.disable(logging.CRITICAL)
    start = time.monotonic()
    report = {"ok": False, "synthetic": True, "iceConfig": "custom" if args.ice else "local"}
    try:
        READY.unlink(missing_ok=True)
        FIRST.unlink(missing_ok=True)
        config = json.loads(args.ice.read_text(encoding="utf-8-sig")) if args.ice else LOCAL_ICE
        ice = config if "alice" in config or "bob" in config else dict.fromkeys(PEERS, config)
        for name in PEERS:
            if not isinstance(ice[name].get("iceServers"), list):
                raise TestFailure("Invalid ICE configuration")
        await asyncio.wait_for(exchange(ice, report, set(map(label, args.require))), timeout=args.timeout)
        report["ok"] = True
    except TestFailure as exc:
        report["error"] = str(exc)
    except asyncio.TimeoutError:
        report["error"] = "Timeout waiting for paired media test"
    except Exception as exc:
        report["error"] = type(exc).__name__
    finally:
        report["elapsedSeconds"] = round(time.monotonic() - start, 2)
        out = Path("qa-results")
        out.mkdir(exist_ok=True)
        (out / "media.json").write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")
    print("STELLAR_QA", report.get("error", "paired media complete"), flush=True)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
