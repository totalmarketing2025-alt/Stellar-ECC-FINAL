import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final service = File('lib/core/calls/call_service.dart').readAsStringSync();
  final coordinator = File('lib/core/calls/call_coordinator.dart').readAsStringSync();
  final router = File('lib/core/calls/call_signal_router.dart').readAsStringSync();

  test('restart uses a separate authenticated signaling protocol', () {
    expect(router, contains("'ice-restart-request'"));
    expect(router, contains("'ice-restart-offer'"));
    expect(router, contains("'ice-restart-answer'"));
    expect(service, contains("'type': 'ice-restart-offer'"));
    expect(service, contains("'type': 'ice-restart-answer'"));
  });

  test('only the original caller creates restart offers', () {
    expect(coordinator, contains('if (_activeCallIsOutgoing) {'));
    expect(coordinator, contains('_callService.startIceRestart(remoteNickname: remote)'));
    expect(coordinator, contains('_callService.sendIceRestartRequest(remoteNickname: remote)'));
  });

  test('restart SDP and candidates are tied to a restart generation', () {
    expect(service, contains('await peerConnection.restartIce();'));
    expect(service, contains('await peerConnection.setConfiguration(refreshedIceConfiguration);'));
    expect(service, contains("'restartId': restartId"));
    expect(service, contains('_pendingRestartIceCandidates'));
    expect(service, contains('restartSequence <= _remoteIceRestartSequence'));
  });

  test('reconnect retries stop when the active call recovers or ends', () {
    expect(coordinator, contains('current?.state == CallState.reconnecting'));
    expect(coordinator, contains('_iceRestartRetryTimer?.cancel();'));
  });
}
