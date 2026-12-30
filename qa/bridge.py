"""One disposable native peer per runner, scoped to a single Actions run."""
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys

ROLES = ("wina", "winb", "android")
OUT, IN = Path("qa-out.json"), Path("qa-in.json")
LIMIT = 1024 * 1024


def require(ok):
    if not ok:
        raise ValueError("Peer protocol check failed")


def validate(role, data, index):
    require(type(data) is dict)
    if index == 0:
        require(set(data) == {"nickname", "bundle"} and data["nickname"] == role)
        b = data["bundle"]
        require(set(b) == {"registrationId", "callCapability", "deviceId", "identityKey", "signedPreKey", "preKey"})
        require(set(b["callCapability"]) == {"version", "day", "signature"})
        require(set(b["preKey"]) == {"keyId", "publicKey"})
        require(set(b["signedPreKey"]) == {"keyId", "publicKey", "signature"})
    else:
        require(0 < len(data) <= 2 and set(data) <= set(ROLES) - {role})
        for frames in data.values():
            for item in frames if isinstance(frames, list) else [frames]:
                require(type(item) is str and re.fullmatch("[A-Za-z0-9+/]{32,}={0,2}", item))


def exchange(role, index, data):
    validate(role, data, index)
    OUT.write_text(json.dumps(data), encoding="utf-8")
    IN.unlink(missing_ok=True)
    try:
        subprocess.run(["node", "qa/exchange.cjs", role, str(index)], check=True,
                       timeout=660 if index == 0 else 110)
        require(IN.stat().st_size < LIMIT * 3)
        peers = json.loads(IN.read_text(encoding="utf-8"))
        require(set(peers) == set(ROLES) and peers[role] == data)
        for sender, packet in peers.items():
            validate(sender, packet, index)
        return peers
    finally:
        OUT.unlink(missing_ok=True)
        IN.unlink(missing_ok=True)


def run(role):
    require(os.getenv("RUNNER_ENVIRONMENT") == "github-hosted" and role in ROLES)
    with socket.socket() as server:
        server.bind(("127.0.0.1", 18782))
        server.listen(1)
        server.settimeout(95)
        Path("qa-ready").touch(exist_ok=False)
        client, _ = server.accept()
    checks = set()
    index = 0
    with client, client.makefile("rb") as source:
        client.settimeout(110)
        client.sendall((role + "\n").encode())
        while True:
            line = source.readline(LIMIT)
            require(0 < len(line) < LIMIT)
            packet = json.loads(line)
            if "fail" in packet:
                err = [str(packet.get(k, "?")) for k in ("fail", "error", "at")]
                if all(re.fullmatch(r"[a-zA-Z0-9_:. ]{0,170}", s) for s in err):
                    print("Native test error", *err, flush=True)
                raise RuntimeError("Peer reported failure")
            if "ok" in packet:
                test = packet["ok"]
                require(re.fullmatch(r"[a-z_]{1,80}",test) and test not in checks)
                checks.add(test)
                print("PASS",role,test,flush=True)
            elif "round" in packet:
                require(index == packet["round"] and index < 13)
                print("Exchange", index, role, flush=True)
                response = exchange(role, index, packet["out"])
                client.sendall(json.dumps(response).encode() + b"\n")
                index += 1
            else:
                require(packet.get("done") == index == 13 and len(checks) == 10)
                print("PASS", role, "13 exchanges, 10 checkpoints. No live RTP in this phase.")
                return


if __name__ == "__main__":
    try:
        run(sys.argv[1])
    except Exception as exc:
        print("QA bridge failed:", type(exc).__name__, flush=True)
        sys.exit(1)
