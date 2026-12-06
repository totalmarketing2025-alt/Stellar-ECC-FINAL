import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/minimized_call.dart';

void main() {
  test('direct call minimization preserves route identity and audio mode', () {
    const call = MinimizedCall(
      kind: MinimizedCallKind.voice,
      chatId: 'direct_alice',
      callId: 'call-1',
      title: 'alice',
      speakerOn: true,
    );

    expect(call.isGroup, isFalse);
    expect(call.isVideo, isFalse);
    expect(call.speakerOn, isTrue);
  });

  test('group video minimization restores as a group video route', () {
    const call = MinimizedCall(
      kind: MinimizedCallKind.groupVideo,
      chatId: 'group-1',
      callId: 'room-1',
      title: 'Group call',
      speakerOn: false,
    );

    expect(call.isGroup, isTrue);
    expect(call.isVideo, isTrue);
    expect(call.speakerOn, isFalse);
  });
}
