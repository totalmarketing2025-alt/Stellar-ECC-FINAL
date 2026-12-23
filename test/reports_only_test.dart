import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('chat delivery never schedules or drains legacy moderation copies', () {
    final chat = File('lib/data/repositories/chat_repository.dart').readAsStringSync();
    expect(chat, isNot(contains('moderationOutbox')));
    expect(chat, isNot(contains('ModerationOutboxService')));
    expect(chat, isNot(contains('moderationClient.send')));
    final background = File('lib/core/network/push_background_handler.dart').readAsStringSync();
    expect(background, isNot(contains('moderationOutbox')));
    expect(background, contains('receiveDecryptedEnvelope'));
  });
  test('explicit reporting and caller blocking remain connected', () {
    expect(File('lib/core/moderation/moderation_client.dart').readAsStringSync(),
        contains('/v1/moderation/reports'));
    expect(File('lib/presentation/screens/chat/chat_screen.dart').readAsStringSync(),
        contains('reportContent('));
    expect(File('lib/presentation/state/relay_listener.dart').readAsStringSync(),
        contains('blockedUsersProvider.future'));
  });
}
