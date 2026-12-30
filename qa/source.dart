// Inject a moving test picture and synthetic audio on hosted desktops with
// no webcam or microphone. The call still uses the native Flutter WebRTC stack.
import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart';

class Sources {
  static late void Function(Map<String,dynamic>) request;
  static late void Function(String,bool,Map<String,num>) record;
  static Completer<String>? pending;
  static final connections = <RTCPeerConnection>[];

  static Future<MediaStream> capture(Map<String,dynamic> constraints) async {
    if (Platform.isAndroid) return navigator.mediaDevices.getUserMedia(constraints);
    if (!Platform.isWindows || Platform.environment['RUNNER_ENVIRONMENT'] != 'github-hosted') {
      throw StateError('Not a disposable runner');
    }
    final audio = constraints['audio'] == true;
    final video = constraints['video'] != false;
    final number = connections.length;
    if (pending != null) throw StateError('Concurrent acquisition');
    final offer = pending = Completer<String>();
    request({'op':'source','audio':audio,'video':video});
    final sdp = await offer.future.timeout(const Duration(seconds:15));
    pending = null;
    final pc = await createPeerConnection({'iceServers':<dynamic>[]});
    connections.add(pc);
    final tracks = <String,MediaStreamTrack>{};
    pc.onTrack = (e) { tracks[e.track.kind!] = e.track; };
    await pc.setRemoteDescription(RTCSessionDescription(sdp,'offer'));
    await pc.setLocalDescription(await pc.createAnswer());
    final watch = Stopwatch()..start();
    while (await pc.getIceGatheringState() != RTCIceGatheringState.RTCIceGatheringStateComplete) {
      if (watch.elapsed.inSeconds > 9) throw TimeoutException('Source ICE');
      await Future<void>.delayed(const Duration(milliseconds:60));
    }
    request({'op':'sourceAnswer','sdp':(await pc.getLocalDescription())!.sdp});
    final stream = await createLocalMediaStream('fixture_$number');
    int rxAudio = 0, rxVideo = 0;
    while (watch.elapsed.inSeconds < 13) {
      await Future<void>.delayed(const Duration(milliseconds:120));
      for (final report in await pc.getStats()) {
        if (report.type != 'inbound-rtp') continue;
        final data = report.values;
        final kind = data['kind'] ?? data['mediaType'];
        final count = int.tryParse(data['packetsReceived'].toString()) ?? 0;
        if (kind == 'audio') rxAudio = count;
        if (kind == 'video') rxVideo = count;
      }
      if ((!audio || rxAudio > 1) && (!video || rxVideo > 1)) break;
    }
    final ready = (!audio || (rxAudio > 0 && tracks.containsKey('audio'))) &&
        (!video || (rxVideo > 0 && tracks.containsKey('video')));
    record('source_$number',ready,{'audio':rxAudio,'video':rxVideo,'tracks':tracks.length});
    if (!ready) throw StateError('No input');
    if (audio) await stream.addTrack(tracks['audio']!);
    if (video) await stream.addTrack(tracks['video']!);
    record('tracks_$number',true,{'count':stream.getTracks().length});
    return stream;
  }
}
