import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/pending_call_platform_actions.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

void main() {
  CallSession session({
    required String callId,
    String chatId = 'chat-1',
    CallKind kind = CallKind.voice,
    String peer = 'alice',
  }) =>
      CallSession(
        callId: callId,
        chatId: chatId,
        kind: kind,
        state: CallState.ringing,
        remoteNickname: peer,
      );

  CallPlatformAction makeAction({
    required String callId,
    String chatId = 'chat-1',
    String kind = 'voice',
    String peer = 'alice',
    String action = 'answer',
  }) =>
      CallPlatformAction(
        action: action,
        callId: callId,
        remoteNickname: peer,
        kind: kind,
        chatId: chatId,
      );

  test('Answer received during platform check is replayed for its offer', () {
    final queue = PendingCallPlatformActions();
    final offer = session(callId: 'call-a');
    final answer = makeAction(callId: offer.callId);

    queue.put(answer);
    expect(queue.takeFor(offer), same(answer));
  });

  test('parallel call checks keep Answer actions isolated by call ID', () {
    final queue = PendingCallPlatformActions();
    final offerA = session(callId: 'call-a', peer: 'alice');
    final offerB = session(callId: 'call-b', peer: 'bob');
    final answerA = makeAction(callId: 'call-a', peer: 'alice');
    final answerB = makeAction(callId: 'call-b', peer: 'bob');

    queue.put(answerA);
    queue.put(answerB);
    expect(queue.takeFor(offerB), same(answerB));
    expect(queue.takeFor(offerA), same(answerA));
  });

  test('an Answer cannot be replayed into a mismatched offer', () {
    final queue = PendingCallPlatformActions();
    queue.put(makeAction(callId: 'call-a', peer: 'alice'));
    expect(queue.takeFor(session(callId: 'call-a', peer: 'bob')), isNull);
  });

  test('stale queued Answer actions expire', () {
    var now = DateTime(2026, 12, 4);
    final queue = PendingCallPlatformActions(now: () => now);
    final offer = session(callId: 'call-a');

    queue.put(makeAction(callId: offer.callId));
    now = now.add(const Duration(minutes: 3));
    expect(queue.takeFor(offer), isNull);
  });
}
