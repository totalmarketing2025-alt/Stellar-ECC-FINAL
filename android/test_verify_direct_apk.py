"""Offline regression tests. Run python3 -m unittest discover -s android."""
import io
import struct
import unittest
import zipfile

if __package__:
    from . import verify_direct_apk as gate
else:
    import verify_direct_apk as gate


VERSION = "0.1.16+56"
TREE = "E: application (line=57)\n"
BADGING = (
    "package: name='ecc.stellar.app' versionCode='56' versionName='0.1.16'\n"
    "minSdkVersion:'26'\ntargetSdkVersion:'36'\n"
    + "".join(f"uses-permission: name='android.permission.{p}'\n" for p in gate.REQUIRED)
)


def fixture(omit=None, alignment=16384):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for abi, machine in gate.ABIS.items():
            elf = bytearray(120)
            elf[:6] = b"\x7fELF\x02\x01"
            if abi == "armeabi-v7a":
                elf[4] = 1
            struct.pack_into("<H", elf, 18, machine)
            struct.pack_into("<Q", elf, 32, 64)
            struct.pack_into("<HH", elf, 54, 56, 1)
            struct.pack_into("<II6Q", elf, 64, 1, 0, 0, 0, 0, 120, 120, alignment)
            for lib in gate.LIBS:
                name = f"lib/{abi}/{lib}"
                if name != omit:
                    archive.writestr(name, elf)
    return data


class DirectApkTest(unittest.TestCase):
    def test_signer(self):
        signer = f"Signer #1 certificate SHA-256 digest: {gate.CERT}\n"
        report = "Verified using v2 scheme (APK Signature Scheme v2): true\n" + signer
        gate.check_signer(report)
        for bad in [report.replace("true", "false"), report.replace(gate.CERT, "0" * 64),
                    report + signer.replace("#1", "#2")]:
            with self.assertRaises(ValueError):
                gate.check_signer(bad)

    def test_identity_and_sdk(self):
        gate.check_manifest(BADGING, TREE, VERSION)
        for value in ["ecc.stellar.app", "0.1.16", "56", "26", "36"]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                gate.check_manifest(BADGING.replace(value, "wrong"), TREE, VERSION)

    def test_debug_and_test_only(self):
        for flag in ["testOnly", "debuggable"]:
            with self.assertRaises(ValueError):
                gate.check_manifest(BADGING, TREE + f"  A: android:{flag}(0x01010272)=true", VERSION)

    def test_permissions(self):
        for info in [BADGING.replace("android.permission.CAMERA", "android.permission.WAKE_LOCK"),
                     BADGING + "uses-permission: name='android.permission.READ_MEDIA_IMAGES'",
                     BADGING + "uses-permission-sdk-23: name='android.permission.REQUEST_INSTALL_PACKAGES'"]:
            with self.assertRaises(ValueError):
                gate.check_manifest(info, TREE, VERSION)

    def test_missing_abi_and_small_page_alignment(self):
        gate.check_native(fixture())
        for invalid in [fixture(omit="lib/arm64-v8a/libapp.so"), fixture(alignment=4096)]:
            with self.assertRaises(ValueError):
                gate.check_native(invalid)


if __name__ == "__main__":
    unittest.main()
