"""QA-only Windows variant: find tracks received before an MSID is assigned."""
import json
import os
from pathlib import Path
from shutil import copytree
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname

if os.getenv('RUNNER_ENVIRONMENT') != 'github-hosted' or os.name != 'nt':
    raise SystemExit('Only on a disposable Windows runner')
manifest = Path('.dart_tool/package_config.json').resolve()
plugin, = [p for p in json.loads(manifest.read_text(encoding='utf-8'))['packages']
           if p['name'] == 'flutter_webrtc']
src = Path(url2pathname(urlparse(urljoin(manifest.as_uri(), plugin['rootUri'])).path))
if src.name != 'flutter_webrtc-0.11.7':
    raise SystemExit('Review new WebRTC platform code first')
dest = Path('qa-webrtc-copy')
copytree(src, dest)
cpp = dest / 'common/cpp/src/flutter_peerconnection.cc'
code = cpp.read_text(encoding='utf-8')
anchor = 'FlutterPeerConnectionObserver::MediaTrackForId('
if code.count(anchor) != 1:
    raise SystemExit('Missing receiver track resolver')
idx = code.index('  return nullptr;', code.index(anchor))
cpp.write_text(code[:idx] + """
  // An onTrack event may have a video receiver but no remote streams.
  // Only look within the active observer, and match the exact track ID.
  if (peerconnection_ && !id.empty()) {
    const auto receivers = peerconnection_->receivers();
    for (auto receiver : receivers.std_vector()) {
      auto track = receiver->track();
      if (track && track->id().std_string() == id) return track;
    }
  }
""" + code[idx:], encoding='utf-8')
with Path('pubspec_overrides.yaml').open('x', encoding='utf-8') as out:
    out.write('dependency_overrides:\n  flutter_webrtc:\n    path: qa-webrtc-copy\n')
