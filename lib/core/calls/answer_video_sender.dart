import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Called after applying the offer, before creating the answer. A video
/// transceiver created locally by addTransceiver on the answering side can
/// remain unassociated. Only the video section with a MID reaches the peer.
Future<RTCRtpSender?> answerVideoSender(RTCPeerConnection pc) async {
  final transceivers = await pc.getTransceivers();
  for (final channel in transceivers) {
    if ((channel.mid ?? '').isEmpty || channel.receiver.track?.kind != 'video') {
      continue;
    }
    // Cutting the answer down to recvonly would make later replaceTrack
    // ineffective. No capture is requested until the user turns video on.
    await channel.setDirection(TransceiverDirection.SendRecv);
    return channel.sender;
  }
  // A voice-only peer may have offered no video section at all.
  return null;
}
