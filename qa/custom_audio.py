"""Disposable Windows call experiment with flutter_webrtc 1.8.0 and custom PCM.

Run after prepare_media.py and flutter pub get with only flutter_webrtc: 1.8.0
in pubspec_overrides.yaml. Run flutter pub get --offline again before building.
Never package this test build. It exercises neither a microphone nor a speaker.
"""
import json
import os
from pathlib import Path
from shutil import copytree
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname


def replace(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"Expected exactly one fixture anchor: {old[:65]}")
    return text.replace(old, new)


def customize_plugin(header, cpp):
    # Each worker owns a source reference. Stop before releasing its track.
    header = replace(header, 'class FlutterMediaStream {',
                     'class QaPcm;\nclass FlutterMediaStream {')
    header = replace(header, '  FlutterWebRTCBase* base_;', '''  FlutterWebRTCBase* base_;
  std::map<std::string, std::shared_ptr<QaPcm>> qa_pcm_;''')
    cpp = replace(cpp, 'namespace flutter_webrtc_plugin {', '''#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <thread>

namespace flutter_webrtc_plugin {

// Five complete 500 Hz periods per 10 ms frame. No recording devices.
class QaPcm {
 public:
  explicit QaPcm(scoped_refptr<RTCAudioSource> source)
      : worker_([this, source]() mutable {
          std::array<int16_t, 480> frame{};
          for (int n = 0; n < 480; ++n) {
            frame[n] = static_cast<int16_t>(
                4500.0 * std::sin(6.283185307179586 * n / 96.0));
          }
          auto next = std::chrono::steady_clock::now();
          while (!stop_.load()) {
            source->CaptureFrame(frame.data(), 16, 48000, 1, 480);
            next += std::chrono::milliseconds(10);
            std::this_thread::sleep_until(next);
          }
        }) {}
  ~QaPcm() {
    stop_.store(true);
    worker_.join();
  }

 private:
  std::atomic<bool> stop_{false};
  std::thread worker_;
};''')
    before = cpp.index('    char strRecordingName[256];', cpp.index('void FlutterMediaStream::GetUserAudio('))
    end = 'RTCAudioSource::SourceType::kMicrophone, audio_options);'
    after = cpp.index(end, before) + len(end)
    cpp = cpp[:before] + '''    sourceId = "qa_pcm";
    audio_options.echo_cancellation = false;
    audio_options.noise_suppression = false;
    audio_options.auto_gain_control = false;
    auto source = base_->factory_->CreateAudioSource(
        sourceId.c_str(), RTCAudioSource::SourceType::kCustom, audio_options);
    if (!source) return;''' + cpp[after:]
    anchor = 'base_->factory_->CreateAudioTrack(source, uuid.c_str());'
    cpp = replace(cpp, anchor, anchor + '''
    if (!track) return;
    qa_pcm_[track->id().std_string()] = std::make_shared<QaPcm>(source);''')
    anchor = 'for (auto track : audio_tracks.std_vector()) {\n    stream->RemoveTrack(track);'
    cpp = replace(cpp, anchor, '''for (auto track : audio_tracks.std_vector()) {
    qa_pcm_.erase(track->id().std_string());
    stream->RemoveTrack(track);''')
    anchor = '  for (auto it : base_->local_streams_) {'
    cpp = replace(cpp, anchor, '  qa_pcm_.erase(track_id);\n' + anchor)
    return header, cpp


def customize_capture(code):
    # Reuse the ordinary video fixture. Audio never goes through a source PC.
    code = replace(code, '    final audio = constraints[\'audio\'] == true;', '''    final needMic = constraints['audio'] == true;
    final stream = needMic
        ? await navigator.mediaDevices.getUserMedia({'audio':true,'video':false})
        : await createLocalMediaStream('fixture_${connections.length}');
    if (needMic && stream.getAudioTracks().length != 1) {
      throw StateError('Custom audio source missing');
    }''')
    code = replace(code, "    final number = connections.length;", """    if (!video) return stream;
    final number = connections.length;""")
    code = replace(code, "'audio':audio,", "'audio':false,")
    code = replace(code, "    final stream = await createLocalMediaStream('fixture_$number');", '')
    code = replace(code, "(!audio || rxAudio > 1) && (!video || rxVideo > 1)", "rxVideo > 1")
    code = replace(code, """(!audio || (rxAudio > 0 && tracks.containsKey('audio'))) &&
        (!video || (rxVideo > 0 && tracks.containsKey('video')))""",
                   "rxVideo > 0 && tracks.containsKey('video')")
    return replace(code, """    if (audio) await stream.addTrack(tracks['audio']!);
    if (video) await stream.addTrack(tracks['video']!);""",
                   """    await stream.addTrack(tracks['video']!);""")


def instrument(code):
    # Keep all existing checks. Absent or static energy and level must not
    # turn a packet-only result into a passing non-silence assertion.
    code = replace(code, "    int audioTx = 0,", """    int samples = -1, concealed = -1, energy = -1, level = -1, duration = -1;
    int audioTx = 0,""")
    code = replace(code, "if (kind == 'audio') audio += count('packetsReceived');", """if (kind == 'audio') {
          audio += count('packetsReceived');
          int read(String key, [int scale = 1]) {
            final x = num.tryParse(v[key].toString());
            return x != null && x.isFinite ? (x * scale).round() : -1;
          }
          samples = read('totalSamplesReceived');
          concealed = read('concealedSamples');
          duration = read('totalSamplesDuration',1000);
          energy = read('totalAudioEnergy',1000000);
          level = read('audioLevel',1000000);
        }""")
    code = replace(code, "return {'txAudio':audioTx,", """return {'samples':samples,'concealed':concealed,'energy':energy,
      'duration':duration,'level':level,'txAudio':audioTx,""")
    anchor = "      final audio = b['audioPackets']! - a['audioPackets']!;"
    return replace(code, anchor, anchor + """
      int delta(String key) => a[key]! < 0 || b[key]! < 0 ? -1 : b[key]! - a[key]!;
      final samples = delta('samples');
      final concealed = delta('concealed');
      final duration = delta('duration');
      final energy = delta('energy');
      final level = b['level']!;
      final txAudio = delta('txAudio');
      final audible = a['energy']! >= 0 || b['energy']! >= 0
          ? energy > 0 : level > 0;
      final sampleOk = (a['samples']! < 0 && b['samples']! < 0) ||
          (samples > 0 && (concealed < 0 || samples > concealed));
      final durationOk = (a['duration']! < 0 && b['duration']! < 0) || duration > 0;
      lab.metric('${id}_${suffix}_pcm',
          audio > 0 && txAudio > 0 && audible && sampleOk && durationOk,
          {'rxAudio':audio,'txAudio':txAudio,'rxSamples':samples,'concealed':concealed,
           'durationMs':duration,'energyMicro':energy,'levelMicro':level,
           'energyReported':b['energy']! >= 0 ? 1 : 0,
           'samplesReported':b['samples']! >= 0 ? 1 : 0});""")


def main():
    if (os.name != 'nt' or os.getenv('RUNNER_ENVIRONMENT') != 'github-hosted'
            or os.getenv('GITHUB_REF') != 'refs/heads/fix/stellar-windows-60'):
        raise SystemExit('Only run on the Windows hosted QA branch')
    override = Path('pubspec_overrides.yaml')
    if override.read_text(encoding='utf-8-sig').strip() != 'dependency_overrides:\n  flutter_webrtc: 1.8.0':
        raise SystemExit('Expected the standalone Windows test dependency override')
    config = Path('.dart_tool/package_config.json').resolve()
    plugin, = [p for p in json.loads(config.read_text(encoding='utf-8'))['packages']
               if p['name'] == 'flutter_webrtc']
    src = Path(url2pathname(urlparse(urljoin(config.as_uri(), plugin['rootUri'])).path))
    if src.name != 'flutter_webrtc-1.8.0':
        raise SystemExit('Wrong WebRTC package')
    dest = Path('qa-webrtc-copy')
    copytree(src, dest)
    header = dest / 'common/cpp/include/flutter_media_stream.h'
    cpp = dest / 'common/cpp/src/flutter_media_stream.cc'
    source = Path('lib/core/calls/qa_source.dart')
    pair = Path('qa/pair.dart')
    h, c = customize_plugin(header.read_text(encoding='utf-8'), cpp.read_text(encoding='utf-8'))
    dart = customize_capture(source.read_text(encoding='utf-8'))
    observed = instrument(pair.read_text(encoding='utf-8'))
    for path, data in ((header, h), (cpp, c), (source, dart), (pair, observed)):
        path.write_text(data, encoding='utf-8')
    override.write_text('dependency_overrides:\n  flutter_webrtc:\n    path: qa-webrtc-copy\n',
                        encoding='utf-8')


if __name__ == '__main__':
    main()
