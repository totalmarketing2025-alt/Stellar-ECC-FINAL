"""Check the packaged base manifest and 64-bit native load segments offline."""
import re
import struct
import sys
import zipfile


def check(condition, label):
    if not condition:
        raise SystemExit("Play bundle check failed: " + label)


def verify(path):
    with zipfile.ZipFile(path) as bundle:
        data = bundle.read("base/manifest/AndroidManifest.xml")
        permissions = set(re.findall(rb"android\.permission\.([A-Z_]+)", data))
        for name in (b"READ_MEDIA_IMAGES", b"READ_MEDIA_VIDEO", b"READ_MEDIA_AUDIO",
                     b"SYSTEM_ALERT_WINDOW", b"FOREGROUND_SERVICE_CONNECTED_DEVICE"):
            check(name not in permissions, "unexpected " + name.decode())
        for name in (b"USE_FULL_SCREEN_INTENT", b"FOREGROUND_SERVICE_SPECIAL_USE",
                     b"FOREGROUND_SERVICE_PHONE_CALL", b"FOREGROUND_SERVICE_MICROPHONE",
                     b"FOREGROUND_SERVICE_CAMERA"):
            check(name in permissions, "missing " + name.decode())
        check(b"android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE" in data, "missing service rationale")
        names = [name for name in bundle.namelist()
                 if name.startswith(("base/lib/arm64-v8a/", "base/lib/x86_64/")) and name.endswith(".so")]
        check(any("/arm64-v8a/" in name for name in names), "missing arm64")
        for name in names:
            with bundle.open(name) as stream:
                header = stream.read(64)
                check(header[:6] == b"\x7fELF\x02\x01", name)
                offset, = struct.unpack_from("<Q", header, 32)
                size, count = struct.unpack_from("<HH", header, 54)
                stream.seek(offset)
                segments = [stream.read(size) for _ in range(count)]
                loads = [s for s in segments if struct.unpack_from("<I", s)[0] == 1]
                check(loads and all(struct.unpack_from("<Q", s, 48)[0] >= 16384 for s in loads), name)
        print("Play permission checks passed and", len(names), "64-bit libraries verified")


if __name__ == "__main__":
    verify(sys.argv[1])
