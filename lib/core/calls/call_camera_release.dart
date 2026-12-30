import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../security/debug_event.dart';

/// Called after detaching the sender. Keep the original audio stream alive.
/// Report native stop failures separately so peers still learn video is off.
Future<bool> releaseCallCamera({
  required MediaStream? localStream,
  required MediaStream? cameraStream,
}) async {
  final stream = cameraStream ?? localStream;
  if (stream == null) return true;
  if (cameraStream != null && !identical(cameraStream, localStream)) {
    try {
      await cameraStream.dispose();
      return true;
    } catch (_) {
      // Fall back to stopping individual tracks if stream disposal failed.
      debugEvent('CALL_CAMERA_STREAM_DISPOSE_FAILED');
    }
  }

  // flutter_webrtc mutates its live list during removeTrack. Android also
  // drops the native track ID on stop, so remove it from the stream first.
  final List<MediaStreamTrack> tracks;
  try {
    tracks = stream.getVideoTracks().toList(growable: false);
  } catch (_) {
    debugEvent('CALL_CAMERA_TRACK_LOOKUP_FAILED');
    return false;
  }
  var stopped = true;
  for (final track in tracks) {
    try {
      await stream.removeTrack(track);
    } catch (_) {
      debugEvent('CALL_CAMERA_TRACK_REMOVE_FAILED');
    }
    try {
      await track.stop();
    } catch (_) {
      stopped = false;
      debugEvent('CALL_CAMERA_TRACK_STOP_FAILED');
    }
  }
  return stopped;
}
