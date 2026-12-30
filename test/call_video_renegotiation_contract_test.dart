import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final service = File('lib/core/calls/call_service.dart').readAsStringSync();
  final router = File('lib/core/calls/call_signal_router.dart').readAsStringSync();
  final relayListener =
      File('lib/presentation/state/relay_listener.dart').readAsStringSync();

  test('the voice offer reserves video and the answer binds that channel', () {
    final voiceTransceiver = service.indexOf(
      'init: RTCRtpTransceiverInit(\n'
      '            direction: TransceiverDirection.SendRecv,',
    );
    expect(voiceTransceiver, greaterThanOrEqualTo(0));
    expect(service,
        contains('if (!video && direction == CallDirection.outgoing) {'));
    expect(service, contains('_videoSender = transceiver.sender;'));
    final offer = service.indexOf("case 'offer':");
    expect(offer, greaterThanOrEqualTo(0));
    final applied = service.indexOf('setRemoteDescription(', offer);
    final bound = service.indexOf('answerVideoSender(peerConnection)', offer);
    final answer = service.indexOf('createAnswer()', offer);
    expect(applied, greaterThan(offer));
    expect(bound, greaterThan(applied));
    expect(bound, lessThan(answer));
  });

  test('camera activation renegotiates media before advertising video state', () {
    final enable = service.indexOf('Future<void> _setVideoEnabled(');
    final disable = service.indexOf(
      'Future<void> _createMediaNegotiationOffer(',
      enable,
    );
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

  test('group upgrade borrows camera without direct call renegotiation', () {
    final groupUpgrade = service.indexOf('Future<CallGroupMedia?> prepareGroupUpgradeMedia(');
    final fetchIce = service.indexOf('Future<Map<String, dynamic>> _fetchIceServers(', groupUpgrade);
    expect(groupUpgrade, greaterThanOrEqualTo(0));
    expect(fetchIce, greaterThan(groupUpgrade));
    expect(
      service.substring(groupUpgrade, fetchIce),
      contains('renegotiateDirectPeer: false'),
    );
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
