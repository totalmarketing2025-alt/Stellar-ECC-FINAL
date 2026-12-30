"""Build-only observations in a disposable checkout. Never package these builds."""
import os
from pathlib import Path
from shutil import copyfile

if not (os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted" and
        os.environ.get("GITHUB_REF") == "refs/heads/qa/stellar-windows-android-60"):
    raise SystemExit("Only run on the QA branch of a hosted runner")


def patch(path, old, new, count=1):
    p = Path(path)
    text = p.read_text(encoding="utf-8")
    if text.count(old) != count:
        raise ValueError("Changed fixture anchor in " + path)
    p.write_text(text.replace(old, new), encoding="utf-8")


# Pin and reuse the Android call lab, not its build or any credentials.
previous = Path('source-lab/qa')
for name in ['pair.dart', 'group.dart', 'group_prepare.py']:
    copyfile(previous / name, Path('qa') / name)
import group_prepare
service = 'lib/core/calls/call_service.dart'
groups = Path('lib/core/calls/group_call_coordinator.dart')
groups.with_name('qa_group_call_coordinator.dart').write_text(
    group_prepare.instrument(groups.read_text(encoding='utf-8')), encoding='utf-8')
copyfile('qa/source.dart', 'lib/core/calls/qa_source.dart')
marker = '  RTCPeerConnection? _peerConnection;'
patch(service, marker, marker + """
  RTCRtpSender? get qaSender => _videoSender;
  RTCPeerConnection? get qaPc => _peerConnection;
  bool? get qaMic => _localStream?.getAudioTracks().any((t) => t.enabled);
  bool get qaCamera => (_cameraCaptureStream?.getVideoTracks().isNotEmpty ?? false)
      || (_localStream?.getVideoTracks().isNotEmpty ?? false);
""")
patch(service, "import 'dart:async';", "import 'dart:async';\nimport 'qa_source.dart';")
patch(service, 'navigator.mediaDevices.getUserMedia(', 'Sources.capture(', 2)
# The normal second launch redirects to the primary window. Isolate just the
# mutex name in this QA build, leaving the installed binary untouched.
patch('windows/runner/stellar_desktop.cpp',
      r'L"Local\\IWorks.StellarECC.Desktop"',
      r'(std::wstring(L"Local\\Stellar.MediaQA.") + std::to_wstring(GetCurrentProcessId())).c_str()')
pair = 'qa/pair.dart'
imp = "import 'package:stellar_ecc/core/calls/qa_source.dart';"
patch(pair, "import 'package:stellar_ecc/core/calls/call_privacy.dart';", imp)
patch(pair, "      case 'signal':", """      case 'source':
        Sources.pending!.complete(m['sdp'] as String);
        break;
      case 'signal':""")
patch(pair, '    await CallPrivacy().setEnabled(true);', """    Sources.request = lab._tx;
    Sources.record = lab.metric;""")
patch(pair, '    await runGroup(lab);', '')
patch(pair, 'show QaTransport, runGroup, probeHandoff;', 'show QaTransport, probeHandoff;')
patch(pair, "  await cycle('video','bob',video:true);", """  await cycle('video','bob',video:true);
  await cycle('reverse_voice','bob');
  await cycle('reverse_video','alice',video:true);""")
patch(pair, "    if (!video) {\n      if (!outgoing)", """    if (id == 'reverse_voice') {
      await lab.sync('reverse_audio_only');
    } else if (!video) {
      if (!outgoing)""")
patch(pair, '    await lab.begin();', """    await lab.begin();
    lab.metric('platform',Platform.isWindows || Platform.isAndroid,
      {'windows':Platform.isWindows?1:0,'android':Platform.isAndroid?1:0});""")
patch(pair, "'reason':e.runtimeType.toString()", """'reason':e.runtimeType.toString(),
        'platformCode':e is PlatformException ? e.code : 'none',
        'sites':RegExp(r'[a-zA-Z_]+[.]dart:[0-9]+').allMatches(trace.toString())
          .map((m)=>m[0]).take(8).join(' ')""")

patch(pair, 'int audio = 0, video = 0,', 'int audioTx = 0, audio = 0, video = 0,')
patch(pair, "if (r.type == 'media-source'", "if (r.type == 'outbound-rtp' && kind == 'audio') audioTx += count('packetsSent');\n      if (r.type == 'media-source'")
patch(pair, "return {'audioPackets':audio,", "return {'txAudio':audioTx,'audioPackets':audio,")
patch(pair, "'rxAudio':audio,'rxFrames':frames,", "'rxAudio':audio,'rxFrames':frames,'txAudio':b['txAudio']!-a['txAudio']!,")
