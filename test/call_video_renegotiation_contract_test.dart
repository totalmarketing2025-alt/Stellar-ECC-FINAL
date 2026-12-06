import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final service = File('lib/core/calls/call_service.dart').readAsStringSync();
  final router = File('lib/core/calls/call_signal_router.dart').readAsStringSync();
  final relayListener =
      File('lib/presentation/state/relay_listener.dart').readAsStringSync();

  test('voice calls reserve a bidirectional video transceiver', () {
    final voiceTransceiver = service.indexOf(
      'init: RTCRtpTransceiverInit(\n'
      '            direction: TransceiverDirection.SendRecv,',
    );
    expect(voiceTransceiver, greaterThanOrEqualTo(0));
    expect(service, contains('if (!video) {'));
    expect(service, contains('_videoSender = transceiver.sender;'));
  });

  test('camera activation renegotiates media before advertising video state', () {
    final enable = service.indexOf('Future<void> setVideoEnabled(');
    final disable = service.indexOf('Future<void> setSpeakerphone(', enable);
    expect(enable, greaterThanOrEqualTo(0));
    expect(disable, greaterThan(enable));
    final toggle = service.substring(enable, disable);

    expect(toggle, contains("'type': 'media-negotiate-request'"));
    expect(toggle, contains('_createMediaNegotiationOffer(remoteNickname, generation)'));
    expect(toggle.indexOf('_createMediaNegotiationOffer(remoteNickname, generation)'),
        lessThan(toggle.indexOf("'type': 'media-state'")));
  });

  test('only call initiator creates correlated media offers', () {
    expect(service, contains("if (!_isCallInitiator)"));
    expect(service, contains("'type': 'media-offer'"));
    expect(service, contains("'type': 'media-answer'"));
    expect(service, contains("negotiationId != _pendingMediaNegotiationId"));
    expect(service, contains('answerReceived.future.timeout'));
  });

  test('media renegotiation types pass both relay and call-router allowlists', () {
    for (final type in <String>[
      'media-negotiate-request',
      'media-offer',
      'media-answer',
    ]) {
      expect(router, contains("'$type'"));
      expect(relayListener, contains("'$type'"));
    }
  });

  test('remote streamless camera tracks remain bound to the remote renderer', () {
    expect(service, contains('_attachStreamlessRemoteVideo(event.track, generation)'));
    expect(service, contains('remoteRenderer?.srcObject = stream;'));
  });
}
