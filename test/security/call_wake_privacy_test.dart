import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/pending_call_platform_actions.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

void main() {
  const callId = '0123456789abcdef0123456789abcdef';

  test('direct and group wakes identify V2 without sending the chat ID', () {
    for (final group in [true, false]) {
      for (final event in group ? ['incoming'] : ['incoming', 'ended']) {
        final payload = RelayClient.callWakePayload(
          recipient: 'bob',
          callId: callId,
          kind: 'video',
          group: group,
          event: event,
        );
        expect(payload, {
          'signalingVersion': 2,
          'recipient': 'bob',
          'callId': callId,
          'kind': 'video',
          if (group) 'group': true,
          'event': event,
        });
      }
    }
  });

  test(
      'native actions without a chat ID still require the correct signed offer',
      () {
    final queue = PendingCallPlatformActions();
    final session = CallSession(
      callId: callId,
      chatId: 'private-chat',
      kind: CallKind.voice,
      state: CallState.ringing,
      remoteNickname: 'alice',
    );
    for (final action in ['answer', 'reject', 'end']) {
      for (final peer in ['alice', 'different']) {
        final queued = CallPlatformAction.fromMap({
          'action': action,
          'callId': callId,
          'kind': 'voice',
          'remoteNickname': peer,
        });
        queue.put(queued);
        expect(queue.takeFor(session), peer == 'alice' ? same(queued) : isNull);
      }
    }
  });
}
