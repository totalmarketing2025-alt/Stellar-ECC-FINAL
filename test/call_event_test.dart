import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/domain/models/call_event.dart';

void main() {
  const callId = '0123456789abcdef0123456789abcdef';

  test('declined history preserves the remote peer for local chat lookup', () {
    const event = CallEventPayload(
      callId: callId,
      chatId: 'caller-local-chat',
      phase: 'ended',
      kind: 'voice',
      outcome: 'declined',
      remoteNickname: 'MarvelTest',
    );
    final parsed = CallEventPayload.tryParse(event.encode());
    expect(parsed, isNotNull);
    expect(parsed!.remoteNickname, 'MarvelTest');
    expect(parsed.outcome, 'declined');
  });

  test('busy is a supported terminal outcome', () {
    const event = CallEventPayload(
      callId: callId,
      chatId: 'local-chat',
      phase: 'ended',
      kind: 'video',
      outcome: 'busy',
      remoteNickname: 'MarvelTest',
    );
    expect(CallEventPayload.tryParse(event.encode())?.outcome, 'busy');
  });

  test('answered phase is valid and carries no terminal outcome', () {
    const event = CallEventPayload(
      callId: callId,
      chatId: 'caller-local-chat',
      phase: 'answered',
      kind: 'voice',
      remoteNickname: 'MarvelTest',
    );
    final parsed = CallEventPayload.tryParse(event.encode());
    expect(parsed?.phase, 'answered');
    expect(parsed?.outcome, isNull);
  });

  test('answered phase rejects terminal-only fields', () {
    const invalid = 'STELLAR_CALL_EVENT_V1:'
        '{"v":1,"callId":"0123456789abcdef0123456789abcdef",'
        '"chatId":"caller-local-chat","phase":"answered","kind":"voice",'
        '"outcome":"completed"}';
    expect(CallEventPayload.tryParse(invalid), isNull);
  });

  test('legacy v1 call events without peer metadata remain readable', () {
    const legacy = 'STELLAR_CALL_EVENT_V1:'
        '{"v":1,"callId":"0123456789abcdef0123456789abcdef",'
        '"chatId":"old-local-id","phase":"ended","kind":"voice",'
        '"outcome":"declined"}';
    expect(CallEventPayload.tryParse(legacy)?.outcome, 'declined');
  });

  test('copyWith remaps to local chat while preserving peer identity', () {
    const event = CallEventPayload(
      callId: callId,
      chatId: 'caller-local-chat',
      phase: 'ended',
      kind: 'voice',
      outcome: 'declined',
      remoteNickname: 'MarvelTest',
    );
    final local = event.copyWith(chatId: 'receiver-local-chat');
    expect(local.chatId, 'receiver-local-chat');
    expect(local.remoteNickname, 'MarvelTest');
    expect(CallEventPayload.tryParse(local.encode())?.chatId,
        'receiver-local-chat');
  });

  test('group call history preserves the group marker across encoding', () {
    const event = CallEventPayload(
      callId: callId,
      chatId: 'group-chat-id',
      phase: 'ended',
      kind: 'video',
      outcome: 'declined',
      remoteNickname: 'member-one',
      groupCall: true,
    );
    final parsed = CallEventPayload.tryParse(event.encode());
    expect(parsed?.groupCall, isTrue);
    expect(parsed?.kind, 'video');
    expect(parsed?.remoteNickname, 'member-one');
    expect(parsed?.outcome, 'declined');
  });

  test('legacy call history defaults to direct call scope', () {
    const legacy = 'STELLAR_CALL_EVENT_V1:'
        '{"v":1,"callId":"0123456789abcdef0123456789abcdef",'
        '"chatId":"old-local-id","phase":"started","kind":"voice"}';
    expect(CallEventPayload.tryParse(legacy)?.groupCall, isFalse);
  });
}
