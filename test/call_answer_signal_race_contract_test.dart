import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guards the incoming-call Answer path against signaling that arrives while
/// the user is deciding or while WebRTC is still being initialized.
void main() {
  final coordinator = File('lib/core/calls/call_coordinator.dart')
      .readAsStringSync();

  test('Answer reads the retained offer instead of the latest signal', () {
    final answerStart = coordinator.indexOf('Future<void> answerIncomingCall()');
    final rejectStart = coordinator.indexOf('Future<void> rejectIncomingCall()');
    expect(answerStart, greaterThanOrEqualTo(0));
    expect(rejectStart, greaterThan(answerStart));

    final answer = coordinator.substring(answerStart, rejectStart);
    expect(answer, contains('final signal = _incomingOfferSignal;'));
    expect(answer, isNot(contains('final signal = _lastSignal;')));
  });

  test('early incoming media-state is deferred until after offer setup', () {
    final mediaGuard = coordinator.indexOf(
      "if (signal.type == 'media-state' &&",
    );
    final offerHandling = coordinator.indexOf(
      'await _callService.handleSignal(\n            remoteNickname: remoteNickname,\n            signal: signal.payload,',
    );
    expect(mediaGuard, greaterThanOrEqualTo(0));
    expect(offerHandling, greaterThan(mediaGuard));
    expect(
      coordinator.substring(mediaGuard, offerHandling),
      contains('_pendingIncomingMediaSignals.add(signal)'),
    );
    expect(
      coordinator.substring(offerHandling),
      contains('while (_activeSession?.callId == session.callId &&'),
    );
  });
}
