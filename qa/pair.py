"""Single-use signaling and local TURN for two synthetic Android calls clients."""
import asyncio
import contextlib
import ipaddress
import json
import math
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import time

HOST = "127.0.0.1"
SIGNAL_PORT, TURN_PORT = 18782, 34879
PEERS = ("alice", "bob")
LABEL = re.compile(r"[a-zA-Z0-9_.: /-]{1,80}")


class TestFailure(Exception):
    """Only sanitized descriptions can be reported."""


def private_address():
    # No Internet discovery. The two relay allocations must reach only each other.
    addresses = subprocess.check_output(
        ["ip", "-4", "-o", "addr", "show", "scope", "global"], text=True, timeout=5)
    ranges = [ipaddress.ip_network(s) for s in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
    for line in addresses.splitlines():
        ip = ipaddress.ip_interface(line.split()[3]).ip
        if any(ip in subnet for subnet in ranges):
            return str(ip)
    raise TestFailure("No private IPv4 interface on runner")


@contextlib.asynccontextmanager
async def local_turn():
    ip = private_address()
    password = secrets.token_hex(24)
    with tempfile.TemporaryDirectory(prefix="stellar-qa-") as folder:
        config = Path(folder) / "turn.conf"
        config.write_text(f"""listening-ip={HOST}
listening-port={TURN_PORT}
relay-ip={ip}
min-port=49000
max-port=49095
denied-peer-ip=0.0.0.0-255.255.255.255
allowed-peer-ip={ip}
no-multicast-peers
no-udp
no-tcp-relay
no-cli
no-tls
no-dtls
lt-cred-mech
realm=stellar.invalid
fingerprint
user=synthetic:{password}
user-quota=18
total-quota=36
pidfile={folder}/turn.pid
userdb={folder}/turn.db
log-file=stdout
""")
        # Credentials exist in the private temporary directory and the local
        # client handshake only. Never export the config or raw TURN logs.
        proc = await asyncio.create_subprocess_exec(
            "turnserver", "-c", str(config), cwd=folder,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(60):
                await asyncio.sleep(0.1)
                if proc.returncode is not None:
                    raise TestFailure("TURN process exited during startup")
                try:
                    _, writer = await asyncio.open_connection(HOST, TURN_PORT)
                except OSError:
                    continue
                writer.close()
                await writer.wait_closed()
                break
            else:
                raise TestFailure("TURN loopback listener did not start")
            yield {
                "iceTransportPolicy": "relay",
                "sdpSemantics": "unified-plan",
                "iceServers": [{
                    "urls": [f"turn:10.0.2.2:{TURN_PORT}?transport=tcp"],
                    "username": "synthetic", "credential": password,
                }],
            }
        finally:
            if proc.returncode is None:
                proc.terminate()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=3)
                except asyncio.TimeoutError:
                    proc.kill()
                    await proc.wait()


def label(value):
    if not isinstance(value, str) or not LABEL.fullmatch(value):
        raise TestFailure("Invalid stage or metric name")
    return value


def metric(name, stage, packet):
    values = packet.get("values", {})
    ok = packet.get("ok")
    if type(ok) is not bool or not isinstance(values, dict):
        raise TestFailure("Malformed metric")
    clean = {label(k): v for k, v in values.items()
             if isinstance(v, (bool, int, float)) and math.isfinite(v)}
    return {"name": name, "stage": stage, "ok": ok, "values": clean}


async def send(writer, message):
    writer.write(json.dumps(message, allow_nan=False).encode() + b"\n")
    await writer.drain()


async def exchange(ice, report, port=SIGNAL_PORT):
    connections = asyncio.Queue()
    clients = {}
    waiting = {}
    report.update(metrics=[], barriers=[], done=[], signals=dict.fromkeys(PEERS, 0))

    def accept(reader, writer):
        if len(clients) + connections.qsize() >= 2:
            writer.close()
        else:
            connections.put_nowait((reader, writer))

    async def receive(name, peer):
        reader, _ = clients[name]
        other = clients[peer][1]
        while True:
            raw = await reader.readline()
            if not raw:
                raise TestFailure(f"{name} disconnected before done")
            packet = json.loads(raw)
            if not isinstance(packet, dict):
                raise TestFailure(f"{name} sent invalid packet")
            op = packet.get("op")
            if op == "signal" and isinstance(packet.get("payload"), dict):
                report["signals"][name] += 1
                other.write(raw)
                await other.drain()
            elif op == "barrier":
                stage = label(packet.get("stage"))
                if name in waiting or (peer in waiting and waiting[peer] != stage):
                    raise TestFailure(f"Barrier mismatch at {stage}")
                waiting[name] = stage
                if peer in waiting:
                    waiting.clear()
                    report["barriers"].append(stage)
                    for _, writer in clients.values():
                        await send(writer, {"op": "barrier", "stage": stage})
            elif op == "metric":
                item = metric(name, label(packet.get("stage")), packet)
                report["metrics"].append(item)
                print("STELLAR_QA", json.dumps(item), flush=True)
            elif op == "error":
                stage = label(packet.get("stage", "unknown"))
                reason = packet.get("reason")
                if not isinstance(reason, str) or not re.fullmatch(r"[A-Za-z_]{1,40}", reason):
                    reason = "client error"
                raise TestFailure(f"{name} at {stage}: {reason}")
            elif op == "done":
                if waiting:
                    raise TestFailure("Peer finished with an incomplete barrier")
                report["done"].append(name)
                return
            else:
                raise TestFailure(f"Unknown or malformed packet from {name}")

    tasks = []
    server = await asyncio.start_server(accept, HOST, port, limit=256 * 1024)
    try:
        for name in PEERS:
            clients[name] = await connections.get()
            print("STELLAR_QA connected", name, flush=True)
        server.close()
        for name, peer in zip(PEERS, reversed(PEERS)):
            await send(clients[name][1], {"op": "start", "name": name, "peer": peer, "ice": ice})
        tasks = [asyncio.create_task(receive(name, peer)) for name, peer in zip(PEERS, reversed(PEERS))]
        await asyncio.gather(*tasks)
        if {item["name"] for item in report["metrics"]} != set(PEERS):
            raise TestFailure("Missing metrics from one or both emulators")
        if not all(item["ok"] for item in report["metrics"]):
            raise TestFailure("One or more metrics failed")
    finally:
        server.close()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        for _, writer in clients.values():
            writer.close()
        while not connections.empty():
            connections.get_nowait()[1].close()
        await server.wait_closed()


async def main():
    start = time.monotonic()
    report = {"ok": False, "transport": "local TURN TCP", "synthetic": True}
    try:
        async with local_turn() as ice:
            await asyncio.wait_for(exchange(ice, report), timeout=215)
        report["ok"] = True
    except TestFailure as exc:
        report["error"] = str(exc)
    except asyncio.TimeoutError:
        report["error"] = "Timeout waiting for both test clients"
    except Exception as exc:
        report["error"] = type(exc).__name__
    finally:
        report["elapsedSeconds"] = round(time.monotonic() - start, 2)
        out = Path("qa-results")
        out.mkdir(exist_ok=True)
        (out / "pair.json").write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")
    print("STELLAR_QA", report.get("error", "pair complete"))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
