import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/answer_video_sender.dart';

class _Track extends Fake implements MediaStreamTrack {
  _Track(this.kind);
  @override
  final String kind;
}

class _Receiver extends Fake implements RTCRtpReceiver {
  _Receiver(String kind) : track = _Track(kind);
  @override
  final MediaStreamTrack track;
}

class _Sender extends Fake implements RTCRtpSender {}

class _Channel extends Fake implements RTCRtpTransceiver {
  _Channel(this.mid, String kind) : receiver = _Receiver(kind);
  @override
  final String mid;
  @override
  final RTCRtpReceiver receiver;
  @override
  final RTCRtpSender sender = _Sender();
  TransceiverDirection? requested;

  @override
  Future<void> setDirection(TransceiverDirection direction) async {
    requested = direction;
  }
}

class _Peer extends Fake implements RTCPeerConnection {
  _Peer(this.channels);
  final List<RTCRtpTransceiver> channels;

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async => channels;
}

void main() {
  test('only the offered video channel gets a bidirectional answer', () async {
    final audio = _Channel('0', 'audio');
    final spare = _Channel('', 'video');
    final video = _Channel('1', 'video');
    final peer = _Peer([audio, spare, video]);
    expect(await answerVideoSender(peer), same(video.sender));
    expect(video.requested, TransceiverDirection.SendRecv);
    expect(audio.requested, isNull);
    expect(spare.requested, isNull);
  });

  test('audio-only offer leaves unassociated video sender unused', () async {
    final spare = _Channel('', 'video');
    expect(await answerVideoSender(_Peer([_Channel('0', 'audio'), spare])),
        isNull);
    expect(spare.requested, isNull);
  });
}
