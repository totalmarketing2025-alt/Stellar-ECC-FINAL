"""Validate the signed, universal Stellar APK before distribution."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import zipfile

PACKAGE = "ecc.stellar.app"
CERT = "0149d51958c64c81acd1cf35e4ef62f17fbf9bfabb98cf90d3dd45d369c1a665"
REQUIRED = {
    "INTERNET", "RECORD_AUDIO", "CAMERA", "MODIFY_AUDIO_SETTINGS",
    "FOREGROUND_SERVICE", "FOREGROUND_SERVICE_CAMERA", "FOREGROUND_SERVICE_MICROPHONE",
    "FOREGROUND_SERVICE_PHONE_CALL", "MANAGE_OWN_CALLS", "USE_FULL_SCREEN_INTENT",
    "POST_NOTIFICATIONS",
}
# Review any additional merged permissions, including those added by plugins.
ALLOWED = REQUIRED | {
    "ACCESS_NETWORK_STATE", "WAKE_LOCK", "BLUETOOTH", "BLUETOOTH_CONNECT",
    "USE_BIOMETRIC", "USE_FINGERPRINT", "RECEIVE_BOOT_COMPLETED",
    "SYSTEM_ALERT_WINDOW",  # opt-in edge lighting on the direct channel
    "FOREGROUND_SERVICE_CONNECTED_DEVICE",
}
LIBS = {"libapp.so", "libflutter.so", "libjingle_peerconnection_so.so", "libsqlcipher.so"}
ABIS = {"arm64-v8a": 183, "armeabi-v7a": 40, "x86_64": 62}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_signer(report):
    certs = re.findall(r"^Signer #\d+ certificate SHA-256 digest: ([\da-fA-F:]+)$", report, re.M)
    require([c.lower().replace(":", "") for c in certs] == [CERT], "unexpected APK signer(s)")
    require(re.search(r"^Verified using v2 scheme .*: true$", report, re.M), "missing v2 signature")


def check_manifest(info, tree, version):
    require(re.fullmatch(r"\d+\.\d+\.\d+\+[1-9]\d*", version), "invalid version")
    name, code = version.split("+")
    package = next((line for line in info.splitlines() if line.startswith("package:")), "")
    fields = dict(re.findall(r"(\w+)='([^']*)'", package))
    for key, expected in [("name", PACKAGE), ("versionName", name), ("versionCode", code)]:
        require(fields.get(key) == expected, f"unexpected {key}")
    require(re.search(r"^(?:minSdkVersion|sdkVersion):'26'$", info, re.M)
            and "targetSdkVersion:'36'" in info.splitlines(), "SDK mismatch")
    require("application-debuggable" not in info and "application-testOnly" not in info,
            "debug or test APK")
    # testOnly may be absent from badging. Check the packaged XML independently.
    require(re.search(r"E:\s+application\b", tree), "missing application")
    for flag in re.findall(r"\b(?:debuggable|testOnly)\b[^=\n]*=([^\n]+)", tree):
        require(re.fullmatch(r"(?:\(type 0x12\))?(?:false|0|0x0+)", flag.strip()),
                "debug or test flag enabled")
    permissions = set(re.findall(r"^uses-permission(?:-sdk-?\d+)?: name='([^']+)'", info, re.M))
    missing = {"android.permission." + p for p in REQUIRED} - permissions
    unexpected = permissions - {"android.permission." + p for p in ALLOWED} - {
        "com.google.android.c2dm.permission.RECEIVE",
        PACKAGE + ".DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION",
    }
    require(not missing, f"missing permissions {sorted(missing)}")
    require(not unexpected, f"unreviewed permissions {sorted(unexpected)}")


def check_native(apk):
    with zipfile.ZipFile(apk) as archive:
        names = set(archive.namelist())
        require(len(names) == len(archive.infolist()), "duplicate ZIP entries")
        for abi, machine in ABIS.items():
            prefix = f"lib/{abi}/"
            require(all(prefix + lib in names for lib in LIBS), f"incomplete {abi} libraries")
            for name in names:
                if not (name.startswith(prefix) and name.endswith(".so")):
                    continue
                with archive.open(name) as stream:
                    header = stream.read(64)
                    elf_class = 1 if abi == "armeabi-v7a" else 2
                    require(header[:6] == b"\x7fELF" + bytes([elf_class, 1])
                            and struct.unpack_from("<H", header, 18)[0] == machine, name)
                    if elf_class == 1:
                        continue
                    offset, = struct.unpack_from("<Q", header, 32)
                    size, count = struct.unpack_from("<HH", header, 54)
                    require(size == 56 and offset + size * count <= archive.getinfo(name).file_size, name)
                    stream.seek(offset)
                    loads = 0
                    for _ in range(count):
                        kind, _, pos, addr, _, _, _, align = struct.unpack("<II6Q", stream.read(size))
                        if kind == 1:  # PT_LOAD
                            loads += 1
                            require(align >= 16384 and align & (align - 1) == 0
                                    and (addr - pos) % align == 0, f"unaligned ELF {name}")
                    require(loads, f"missing PT_LOAD in {name}")


def verify(apk, version, tools):
    def run(name, *args):
        return subprocess.check_output([tools / name, *args, apk], text=True, encoding="utf-8",
                                       env={**os.environ, "LC_ALL": "C"})

    check_signer(run("apksigner", "verify", "--verbose", "--print-certs"))
    check_manifest(run("aapt2", "dump", "badging"),
                   run("aapt2", "dump", "xmltree", "--file", "AndroidManifest.xml"), version)
    run("zipalign", "-c", "-P", "16", "4")
    check_native(apk)
    digest = hashlib.sha256()
    with apk.open("rb") as stream:
        for data in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(data)
    return {"version": version, "package": PACKAGE, "minSdk": 26, "targetSdk": 36,
            "bytes": apk.stat().st_size, "sha256": digest.hexdigest(), "certificateSha256": CERT}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("version", help="expected version including +build")
    parser.add_argument("--metadata", type=Path)
    parser.add_argument("--build-tools", type=Path)
    args = parser.parse_args()
    tools = args.build_tools or Path(os.environ["ANDROID_HOME"]) / "build-tools/36.0.0"
    try:
        result = json.dumps(verify(args.apk.resolve(), args.version, tools), indent=2)
        if args.metadata:
            require(args.apk.resolve() != args.metadata.resolve(), "cannot overwrite APK")
            args.metadata.write_text(result + "\n", encoding="utf-8")
        print(result)
    except (ValueError, OSError, zipfile.BadZipFile, struct.error, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"Direct APK check failed: {exc}") from exc
