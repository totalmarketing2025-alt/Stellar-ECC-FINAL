"""Expose read-only group state to the disposable Android QA entry point."""
from pathlib import Path


def instrument(original: str) -> str:
    anchor = "  GroupCallRoom? get activeRoom => _room;\n"
    if original.count(anchor) != 1 or "qaPc(" in original:
        raise ValueError("Check the group coordinator's telemetry hooks")
    observations = """
  RTCRtpSender? qaSender(String name) => _peers[name]?.videoSender;
  RTCPeerConnection? qaPc(String name) => _peers[name]?.pc;
  int get qaCameraTracks =>
      (_cameraCaptureStream ?? _localStream)?.getVideoTracks().length ?? 0;
  bool get qaAudioEnabled =>
      _localStream?.getAudioTracks().any((track) => track.enabled) ?? false;
  Future<void> get qaDrained => _incomingQueue;
"""
    return original.replace(anchor, anchor + observations)


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    source = root / "lib/core/calls/group_call_coordinator.dart"
    target = source.with_name("qa_group_call_coordinator.dart")
    generated = instrument(source.read_text(encoding="utf-8"))
    if target.exists():
        if target.read_text(encoding="utf-8") != generated:
            raise FileExistsError("Refusing to replace another QA source")
    else:
        with target.open("x", encoding="utf-8") as dst:
            dst.write(generated)
