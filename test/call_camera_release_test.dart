import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/call_camera_release.dart';

class _Video extends Fake implements MediaStreamTrack {
  final events = <String>[];
  bool failStop = false;

  @override
  Future<void> stop() async {
    events.add('stop');
    if (failStop) throw StateError('Stop failed');
  }
}

class _Capture extends Fake implements MediaStream {
  final tracks = <_Video>[_Video(), _Video()];
  bool failRemove = false;
  bool failDispose = false;
  bool disposed = false;

  @override
  List<MediaStreamTrack> getVideoTracks() => tracks;

  @override
  Future<void> removeTrack(MediaStreamTrack track,
      {bool removeFromNative = true}) async {
    final video = track as _Video;
    tracks.remove(video);
    video.events.add('remove');
    if (failRemove) throw StateError('Native removal failed');
  }

  @override
  Future<void> dispose() async {
    if (failDispose) throw StateError('Native disposal failed');
    disposed = true;
  }
}

void main() {
  for (final failRemove in [false, true]) {
    test('shared capture keeps audio and stops every camera, remove error '
        '$failRemove', () async {
      final stream = _Capture()..failRemove = failRemove;
      final original = stream.tracks.toList();
      expect(await releaseCallCamera(localStream: stream, cameraStream: null),
          isTrue);
      expect(stream.tracks, isEmpty);
      expect(stream.disposed, isFalse);
      for (final video in original) {
        expect(video.events, ['remove', 'stop']);
      }
    });
  }

  test('camera-only stream uses disposal and falls back to track shutdown',
      () async {
    final local = _Capture();
    final camera = _Capture();
    expect(await releaseCallCamera(localStream: local, cameraStream: camera),
        isTrue);
    expect(camera.disposed, isTrue);
    final fallback = _Capture()..failDispose = true;
    final track = fallback.tracks.first;
    expect(await releaseCallCamera(localStream: local, cameraStream: fallback),
        isTrue);
    expect(track.events, ['remove', 'stop']);
    expect(local.disposed, isFalse);
    expect(local.tracks, hasLength(2));
  });

  test('stop error is reported separately and remaining tracks still stop',
      () async {
    final local = _Capture();
    local.tracks.first.failStop = true;
    final last = local.tracks.last;
    expect(await releaseCallCamera(localStream: local, cameraStream: local),
        isFalse);
    expect(last.events, ['remove', 'stop']);
    expect(local.disposed, isFalse);
  });
}
