"""Disposable Windows 2022/2025 hosted CI, 48 kHz native audio fixture.

SAR 0.14.0 control protocol: eiz/SynchronousAudioRouter, driver/docs/behavior.md
appendix A. One virtual microphone with generated PCM, one independent speaker
sink. No loopback, hardware audio, app hooks, recordings or registry filter.
"""

import ctypes as c
from ctypes import byref, sizeof
from contextlib import ExitStack
import json
import math
import os
from pathlib import Path
import struct
import sys
import threading
import time
import uuid

if (os.name != "nt" or sizeof(c.c_void_p) != 8 or sys.getwindowsversion().build not in (20348, 26100)
        or os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"):
    raise SystemExit("Disposable Windows Server 2022/2025 x64 hosted CI only.")

P, D, Q = c.c_void_p, c.c_uint32, c.c_uint64
RATE, PERIOD = 48000, 480
NAMES = ("StellarQASpeaker", "StellarQAMic")
K = c.WinDLL("kernel32", use_last_error=True)
CM = c.WinDLL("cfgmgr32")
OLE = c.WinDLL("ole32")


def bind(fn, result, *types):
    fn.restype, fn.argtypes = result, types
    return fn


open_file = bind(K.CreateFileW, P, c.c_wchar_p, D, D, P, D, D, P)
close = bind(K.CloseHandle, D, P)
event = bind(K.CreateEventW, P, P, D, D, P)
signal = bind(K.SetEvent, D, P)
ioctl = bind(K.DeviceIoControl, D, P, D, P, D, P, D, P, P)
result = bind(K.GetOverlappedResult, D, P, P, P, D)
cancel = bind(K.CancelIoEx, D, P, P)
interface_size = bind(CM.CM_Get_Device_Interface_List_SizeW, D, P, P, P, D)
interfaces = bind(CM.CM_Get_Device_Interface_ListW, D, P, P, P, D, D)
create_com = bind(OLE.CoCreateInstance, c.c_long, P, P, D, P, P)
free = bind(OLE.CoTaskMemFree, None, P)


def guid(value):
    return c.create_string_buffer(uuid.UUID(value).bytes_le, 16)


def check(ok):
    if not ok:
        raise c.WinError(c.get_last_error())


def tone(freq, channels, kind):
    amplitude = .12 if kind == "f" else .08 * (1 << 31)
    samples = [amplitude * math.sin(2 * math.pi * freq * i / RATE)
               for i in range(PERIOD) for _ in range(channels)]
    if kind == "i":
        samples = list(map(round, samples))
    return struct.pack(f"<{len(samples)}{kind}", *samples)


class Router:
    def __init__(self, stack):
        self.stack = stack
        self.shutdown = threading.Event()
        self.failure = None
        self.events = {}
        self.pending = None
        self.mic = {ch: tone(900, ch, "i") for ch in (1, 2)}
        self.stats = self.counters()
        self.start_media = threading.Event()
        self.media_started_at = None
        self.windows = {}
        interface = guid("C16E8D6C-C4CC-4C76-B11C-79B8414EA968")
        chars = D()
        if interface_size(byref(chars), interface, None, 0) or chars.value < 2:
            raise RuntimeError("No active SAR interface")
        paths = c.create_unicode_buffer(chars.value)
        if interfaces(interface, None, paths, chars.value, 0) or not paths.value:
            raise RuntimeError("Cannot enumerate SAR interface")
        self.handle = open_file(paths, 0x10000000, 0, None, 3, 0x40000080, None)
        check(self.handle != P(-1).value)
        stack.callback(close, self.handle)
        self.completed = event(None, True, False, None)
        check(self.completed)
        stack.callback(close, self.completed)
        layout = (D * 5)(16 << 20, PERIOD * 4, RATE, 4, 2)
        reply = c.create_string_buffer(16)
        self.request(0x22C007, layout, reply)
        self.base, size, self.limit = struct.unpack("<QII", reply.raw)
        if not self.base or self.limit != 16 << 20 or size < self.limit + 56:
            raise RuntimeError("Unexpected SAR audio buffer")
        self.regs = ((D * 7) * 2).from_address(self.base + self.limit)
        for index, name in enumerate(NAMES):
            label = name.encode("utf-16le")
            req = struct.pack("<III128s128s", 2 - index, index, 2, label, label)
            self.request(0x22C00B, c.create_string_buffer(req, len(req)))
        self.updates = (Q * 16)()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()
        stack.callback(self.stop)
        print("SAR speaker and microphone published")

    def request(self, code, src, dst=None):
        # x64 OVERLAPPED with a dedicated manual-reset event. Setup completes
        # before the clock starts, so only one operation is ever outstanding.
        ov = (Q * 4)(0, 0, 0, self.completed)
        count = D()
        if not ioctl(self.handle, code, src, sizeof(src) if src is not None else 0,
                     dst, sizeof(dst) if dst is not None else 0, byref(count), ov):
            check(c.get_last_error() == 997)  # ERROR_IO_PENDING
            if code == 0x22C00C:
                self.pending = ov
                return None
            check(result(self.handle, ov, byref(count), True))
        return count.value

    def notifications(self):
        if self.pending is None:
            n = self.request(0x22C00C, None, self.updates)
            if n is None:
                return
        else:
            count = D()
            if not result(self.handle, self.pending, byref(count), False):
                if c.get_last_error() == 996:  # ERROR_IO_INCOMPLETE
                    return
                check(False)
            self.pending = None
            n = count.value
        if n % 16 or n > sizeof(self.updates):
            raise RuntimeError("Invalid SAR notification size")
        for i in range(0, n // 8, 2):
            handle, tag = self.updates[i:i+2]
            index = tag >> 32
            if index not in (0, 1) or not handle:
                raise RuntimeError("Invalid SAR notification")
            if index in self.events:
                close(self.events[index][0])
            self.events[index] = (handle, (tag & 0xffffffff) >> 1)

    def tick(self, index):
        reg = self.regs[index]
        gen, pos, _, offset, size, count, channels = reg
        span = PERIOD * channels * 4
        if (not gen & 1 or channels not in self.mic or pos >= size or size < span
                or offset + size > self.limit or (pos | offset | size) % 4):
            return
        next_pos = (pos + span) % size
        notify = ((count >= 1 and pos + span >= size)
                  or (count >= 2 and pos < size // 2 <= pos + span))
        handle, token = self.events.get(index, (None, None))
        if notify and token != gen >> 1:
            return
        addr = self.base + offset
        first = min(span, size - pos)
        if index:
            pcm = self.mic[channels]
            c.memmove(addr + pos, pcm, first)
            if first < span:
                c.memmove(addr, pcm[first:], span - first)
        else:
            pcm = c.string_at(addr + pos, first) + c.string_at(addr, span - first)
            samples = memoryview(pcm).cast("i")
            peak = max(max(samples), -min(samples)) / (1 << 31)
        if reg[0] != gen:
            return
        reg[1] = next_pos
        if notify:
            check(signal(handle))
        return True if index else round(peak, 6)

    @staticmethod
    def counters():
        return dict(mic_ms=0, speaker_ms=0, speaker_signal_ms=0, speaker_peak=0,
                    duplex_signal_ms=0)

    @staticmethod
    def record(stats, mic, peak):
        if mic:
            stats["mic_ms"] += 10
        if peak is not None:
            stats["speaker_ms"] += 10
            stats["speaker_peak"] = max(stats["speaker_peak"], peak)
            if peak > 0.0003:
                stats["speaker_signal_ms"] += 10
                if mic:
                    stats["duplex_signal_ms"] += 10

    def run(self):
        deadline = time.monotonic()
        try:
            while not self.shutdown.is_set():
                self.notifications()
                if self.media_started_at is None and self.start_media.is_set():
                    # Reset on the clock thread after registration. Excludes
                    # the WASAPI check, Android boot and client startup audio.
                    self.stats = self.counters()
                    self.media_started_at = time.monotonic()
                peak = self.tick(0)
                mic = self.tick(1)
                self.record(self.stats, mic, peak)
                if self.media_started_at is not None:
                    start = int((time.monotonic() - self.media_started_at) // 2) * 2
                    if start not in self.windows:
                        self.windows[start] = dict(start_seconds=start, **self.counters())
                    self.record(self.windows[start], mic, peak)
                deadline += PERIOD / RATE
                now = time.monotonic()
                if deadline < now - .02:
                    deadline = now
                time.sleep(max(0, deadline - now))
        except Exception as error:
            self.failure = error

    def check(self):
        if self.failure:
            raise self.failure

    def stop(self):
        self.shutdown.set()
        self.thread.join()
        if self.pending is not None:
            cancel(self.handle, self.pending)
            result(self.handle, self.pending, byref(D()), True)
        for handle, _ in self.events.values():
            close(handle)
        self.check()


def hr(value, name):
    if value < 0:
        raise OSError(f"{name} HRESULT 0x{value & 0xffffffff:08x}")


def com(obj, index, *args):
    """Call a documented Windows Core Audio vtable slot, using x64 pointers."""
    address = c.cast(obj, c.POINTER(c.POINTER(P))).contents[index]
    types = [type(arg) if isinstance(arg, (D, Q)) else P for arg in args]
    method = c.WINFUNCTYPE(c.c_long, P, *types)(address)
    hr(method(obj, *args), f"COM slot {index}")


def acquire(stack, obj, slot, *args):
    ptr = P()
    com(obj, slot, *args, byref(ptr))
    stack.callback(com, ptr, 2)  # IUnknown::Release
    return ptr


def default_endpoint(stack, enum, flow, role):
    dev = acquire(stack, enum, 4, D(flow), D(role))
    with ExitStack() as tmp:
        props = acquire(tmp, dev, 4, D(0))  # IMMDevice::OpenPropertyStore
        key = c.create_string_buffer(uuid.UUID("a45c254e-df1c-4efd-8020-67d146a850e0").bytes_le
                                     + struct.pack("<I", 14))  # PKEY_Device_FriendlyName
        value = c.create_string_buffer(24)
        com(props, 5, key, value)
        try:
            if (c.c_ushort.from_buffer(value).value != 31
                    or NAMES[flow] not in c.wstring_at(P.from_buffer(value, 8).value)):
                raise OSError(f"Default device is not the test endpoint for flow {flow} role {role}")
        finally:
            OLE.PropVariantClear(value)
    return dev


def enumerator(stack):
    hr(OLE.CoInitializeEx(None, 0), "CoInitializeEx")
    stack.callback(OLE.CoUninitialize)
    enum = P()
    hr(create_com(guid("BCDE0395-E52F-467C-8E3D-C4579291692E"), None, 23,
                  guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), byref(enum)), "MMDeviceEnumerator")
    stack.callback(com, enum, 2)
    return enum


def verify_inputs(enum, expected=1):
    with ExitStack() as tmp:
        inputs = acquire(tmp, enum, 3, D(1), D(1))  # eCapture, DEVICE_STATE_ACTIVE
        n = D()
        com(inputs, 3, byref(n))
        if n.value != expected:
            raise RuntimeError(f"Refusing unexpected active audio inputs: {n.value}, expected {expected}")
        if expected:
            for role in (0, 2):
                default_endpoint(tmp, enum, 1, role)


def open_stream(stack, dev, flow):
    client = acquire(stack, dev, 3, guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), D(23), None)
    fmt = P()
    com(client, 8, byref(fmt))
    try:
        tag, channels, rate, _, align, bits, extra = struct.unpack("<HHIIHHH", c.string_at(fmt, 18))
        if tag == 65534 and extra >= 22:
            tag = D.from_address(fmt.value + 24).value
        if (tag != 3 or bits != 32 or channels not in (1, 2)
                or align != channels * 4 or rate != RATE):
            raise RuntimeError(f"Unexpected shared mix format {tag}/{channels}/{rate}/{bits}")
        com(client, 3, D(0), D(0), Q(1000000), Q(0), fmt, None)
    finally:
        free(fmt)
    frames = D()
    com(client, 4, byref(frames))
    if not 0 < frames.value <= RATE:
        raise RuntimeError("Unexpected WASAPI buffer length")
    iid = ("F294ACFC-3146-4483-A7BF-ADDCA7C260E2", "C8ADBD64-E71E-48A0-A4DE-185C395CD317")[flow]
    port = acquire(stack, client, 14, guid(iid))
    com(client, 10)
    stack.callback(com, client, 11)
    return client, port, channels, frames.value


def probe(router):
    with ExitStack() as stack:
        enum = enumerator(stack)
        deadline = time.monotonic() + 28
        while True:
            router.check()
            try:
                with ExitStack() as endpoints:
                    devices = [default_endpoint(endpoints, enum, flow, role)
                               for role in (0, 2) for flow in (0, 1)]
                    stack.enter_context(endpoints.pop_all())
                break
            except OSError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(.3)
        print("PASS Default console and communication devices are the QA endpoints")
        verify_inputs(enum)
        Path("win-audio-endpoints").touch(exist_ok=False)
        deadline = time.monotonic() + 35
        while not Path("win-audio-consent").exists():
            router.check()
            if time.monotonic() > deadline or Path("win-audio-stop").exists():
                raise RuntimeError("No consent for virtual microphone preflight")
            time.sleep(.1)
        verify_inputs(enum)
        output, render, out_channels, capacity = open_stream(stack, devices[0], 0)
        _, capture, in_channels, _ = open_stream(stack, devices[1], 1)
        wave = tone(600, out_channels, "f") * (capacity // PERIOD + 1)
        packet, padding, count, flags = P(), D(), D(), D()
        captured = matching = 0
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            router.check()
            com(output, 6, byref(padding))
            available = capacity - padding.value
            if 0 < available <= capacity:
                com(render, 3, D(available), byref(packet))
                c.memmove(packet, wave, available * out_channels * 4)
                com(render, 4, D(available), D(0))
            com(capture, 5, byref(count))
            if count.value:
                com(capture, 3, byref(packet), byref(count), byref(flags), None, None)
                try:
                    if not flags.value & 2 and 0 < count.value <= RATE:
                        n = count.value * in_channels
                        samples = (c.c_float * n).from_address(packet.value)[::in_channels]
                        captured += len(samples)
                        # Count positive zero crossings to discriminate the mic
                        # signal from speaker feedback or audio-engine silence.
                        crossings = sum(a <= 0 < b for a, b in zip(samples, samples[1:]))
                        if (max(samples) > .001
                                and abs(crossings - len(samples) * 900 / RATE) <= 1.5):
                            matching += len(samples)
                finally:
                    com(capture, 4, count)
            if matching >= RATE // 2 and router.stats["speaker_signal_ms"] >= 500:
                break
            time.sleep(.003)
        report = dict(router.stats, captured_frames=captured, mic_tone_frames=matching)
        print("Windows WASAPI preflight", json.dumps(report))
        if matching < RATE // 2 or report["speaker_signal_ms"] < 500:
            raise RuntimeError("Missing WASAPI input tone or speaker signal")
        return report


def main():
    if sys.argv[1:] in (["--assert-input"], ["--assert-empty"]):
        expected = int(sys.argv[1] == "--assert-input")
        with ExitStack() as stack:
            verify_inputs(enumerator(stack), expected)
        print("PASS Only the QA microphone is active" if expected else "PASS No active recording devices")
        return
    media = "--media" in sys.argv[1:]
    with ExitStack() as stack:
        audio = Router(stack)
        preflight = probe(audio)
        # Close both preflight streams and drain the engine before measuring
        # Stellar. The media step requires fresh signal on the render endpoint.
        time.sleep(1)
        audio.check()
        enum = enumerator(stack)
        verify_inputs(enum)
        recheck = time.monotonic() + 2
        Path("win-audio-ready").touch(exist_ok=False)
        deadline = time.monotonic() + 1080
        while not Path("win-audio-stop").exists():
            if time.monotonic() >= deadline:
                raise TimeoutError("Windows audio fixture lifetime exceeded")
            audio.check()
            if time.monotonic() >= recheck:
                verify_inputs(enum)
                recheck = time.monotonic() + 2
            if media and not audio.start_media.is_set() and Path("alice-ready").is_file():
                audio.start_media.set()
            time.sleep(.1)
    report = {"preflight": preflight}
    ok = True
    if media:
        report["media"] = audio.stats if audio.windows else audio.counters()
        report["media_intervals"] = list(audio.windows.values())
        print("Windows media endpoint counters", json.dumps(report["media"]))
        ok = report["media"]["duplex_signal_ms"] >= 500
    report["ok"] = ok
    folder = Path("qa-results")
    folder.mkdir(exist_ok=True)
    (folder / "windows-audio.json").write_text(json.dumps(report), encoding="utf-8")
    if not ok:
        raise RuntimeError("Insufficient simultaneous microphone and speaker signal after registration")
    print("PASS Windows native audio fixture")


if __name__ == "__main__":
    main()
