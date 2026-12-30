"""Expose read-only media observations solely in a disposable CI debug build."""
import os
from pathlib import Path
if os.getenv('GITHUB_ACTIONS') != 'true' or os.getenv('GITHUB_REF') != 'refs/heads/qa/stellar-call-lab-58':
    raise SystemExit('Only run in disposable call-lab checkout')
p=Path('lib/core/calls/call_service.dart')
src=p.read_text()
marker='  RTCPeerConnection? _peerConnection;'
assert src.count(marker)==1 and 'get qaPc' not in src
p.write_text(src.replace(marker,marker+"""
  RTCRtpSender? get qaSender => _videoSender;
  RTCPeerConnection? get qaPc => _peerConnection;
  bool? get qaMic {
    final tracks = _localStream?.getAudioTracks();
    if (tracks == null || tracks.isEmpty) return null;
    return tracks.any((t) => t.enabled);
  }
  bool get qaCamera => (_cameraCaptureStream?.getVideoTracks().isNotEmpty ?? false)
      || (_localStream?.getVideoTracks().isNotEmpty ?? false);
"""))
