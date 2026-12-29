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

  test('incoming ICE waits for Answer setup while outgoing ICE is handled', () {
    final iceGuardStart = coordinator.indexOf(
      "if (signal.type == 'ice-candidate' &&",
    );
    final mediaGuardStart = coordinator.indexOf(
      "if (signal.type == 'media-state' &&",
      iceGuardStart,
    );
    expect(iceGuardStart, greaterThanOrEqualTo(0));
    expect(mediaGuardStart, greaterThan(iceGuardStart));

    final iceGuard = coordinator.substring(iceGuardStart, mediaGuardStart);
    expect(iceGuard, contains('!_activeCallIsOutgoing'));
    expect(iceGuard, contains('CallState.ringing'));
    expect(
      iceGuard,
      contains('_answeringCallIds.contains(activeSession.callId)'),
    );
    expect(iceGuard, contains('_pendingIncomingIceSignals.add(signal)'));
    expect(iceGuard, contains('_pendingIncomingIceSignals.length < 128'));

    final answerStart = coordinator.indexOf('Future<void> _handlePlatformAction(');
    final incomingOfferStart = coordinator.indexOf(
      'await _callService.handleSignal(\n            remoteNickname: remoteNickname,\n            signal: signal.payload,',
      coordinator.indexOf("case 'answer':", answerStart),
    );
    final drainStart = coordinator.indexOf(
      'while (_activeSession?.callId == session.callId &&',
      incomingOfferStart,
    );
    expect(incomingOfferStart, greaterThan(answerStart));
    expect(drainStart, greaterThan(incomingOfferStart));
    final drainEnd = coordinator.indexOf(RegExp(r'\} catch \([^)]+\)'), drainStart);
    expect(drainEnd, greaterThan(drainStart));
    final drain = coordinator.substring(drainStart, drainEnd);
    expect(drain, contains('_pendingIncomingIceSignals.isNotEmpty'));
    expect(drain, contains('List<CallSignal>.from(_pendingIncomingIceSignals)'));
    expect(drain, contains('_pendingIncomingIceSignals.clear()'));
    expect(drain, contains('signal: pendingSignal.payload'));
  });

  test('a caller termination during the Android check blocks ringing', () {
    final offerStart = coordinator.indexOf('Future<void> _handleIncomingOffer(');
    final platformCheck = coordinator.indexOf(
      'await _platformBridge.isExternalCallActive()',
      offerStart,
    );
    final staleOfferGuard = coordinator.indexOf(
      '_pendingIncomingCallGate.wasTerminated(session)',
      platformCheck,
    );
    final ringingState = coordinator.indexOf(
      'state: CallState.ringing',
      staleOfferGuard,
    );
    expect(offerStart, greaterThanOrEqualTo(0));
    expect(platformCheck, greaterThan(offerStart));
    expect(staleOfferGuard, greaterThan(platformCheck));
    expect(ringingState, greaterThan(staleOfferGuard));

    final handlerStart = coordinator.indexOf('void _handleSignal(');
    final handlerEnd = coordinator.indexOf(
      'Future<void> _handlePlatformAction(',
      handlerStart,
    );
    final handler = coordinator.substring(handlerStart, handlerEnd);
    expect(handler, contains('_pendingIncomingCallGate.captureTermination(signal)'));
  });

  test('Android Answer actions are queued by call ID during offer checks', () {
    expect(coordinator, contains('_pendingPlatformActions.put(action)'));
    expect(coordinator, contains('_pendingPlatformActions.takeFor(session)'));
    expect(coordinator, contains('_pendingPlatformActions.remove(session.callId)'));
    final drain = coordinator.indexOf('_pendingPlatformActions.takeFor(session)');
    final incomingOffer = coordinator.indexOf('Future<void> _handleIncomingOffer(');
    final ringingState = coordinator.indexOf('state: CallState.ringing', incomingOffer);
    expect(drain, greaterThan(ringingState));
  });
}
