// Exercise a live conversation and its draft across local and remote changes.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/theme/stellar_theme.dart';
import 'package:stellar_ecc/data/repositories/chat_repository.dart';
import 'package:stellar_ecc/domain/models/chat.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';
import 'package:stellar_ecc/presentation/screens/chat/chat_screen.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';

class _Store extends Fake implements StellarDatabase {
  _Store(Database sql) : messageDao = MessageDao(sql);
  @override
  final MessageDao messageDao;
}

class _Keys extends Fake implements PlatformKeyStore {}

class _Relay extends Fake implements RelayClient {
  @override
  bool get isConnected => false;
  @override
  Stream<bool> get connectionStateChanges => const Stream.empty();
}

class _Repository extends Fake implements ChatRepository {
  _Repository(this.db);

  @override
  final StellarDatabase db;
  @override
  Future<void> markChatRead(String chatId) async {}
  @override
  Future<void> syncGroupHistory(String chatId) async {}

  @override
  Future<void> deleteMessage(String id) => db.messageDao.secureDelete(id);

  @override
  Future<List<Message>> loadMessages(String chatId) async {
    final rows = await db.messageDao.forChat(chatId);
    return rows.map(Message.fromRow).toList();
  }
  @override
  Future<List<Message>> loadRecentMessages(String chatId) => loadMessages(chatId);
}

Future<void> _flush(WidgetTester tester) async {
  // Drain the provider update and subsequent quote validation.
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 15));
  }
}

void main() {
  for (final action in ['expire', 'delete here', 'delete everywhere']) {
    testWidgets('$action removes the quote and keeps the draft', (tester) async {
      final sql = sqlite3.openInMemory();
      addTearDown(sql.dispose);
      sql.execute('PRAGMA foreign_keys = ON');
      StellarDatabase.migrateTestSchema(sql);
      sql.execute("INSERT INTO chat(chat_id,chat_type,display_name,created_at) "
          "VALUES('room','direct','Chat',1)");
      final repo = _Repository(_Store(sql));
      final dao = repo.db.messageDao;
      await dao.insert(
        messageId: 'quoted',
        chatId: 'room',
        senderId: 'alice',
        plaintext: 'original',
        ttlSeconds: 600,
      );

      final relay = _Relay();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          localNicknameProvider.overrideWith((_) =>
              LocalNicknameController(_Keys(), relay)
                ..restoreBackgroundIdentity('alice')),
          relayClientProvider.overrideWithValue(relay),
          chatRepositoryProvider.overrideWithValue(repo),
          chatListProvider.overrideWith((_) async => const <Chat>[]),
        ],
        child: MaterialApp(
          theme: StellarTheme.dark(),
          locale: const Locale('en'),
          localizationsDelegates: const [AppLocalizations.delegate],
          home: const ChatScreen(chatId: 'room'),
        ),
      ));
      await _flush(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)), listen: false,
      );
      final bubble = tester.widget<MessageBubble>(find.byType(MessageBubble));
      bubble.onReply();
      final composer = tester.widget<TextField>(find.byType(TextField)).controller!;
      composer.text = 'unsent draft';
      await _flush(tester);
      expect(find.text('original', findRichText: true), findsNWidgets(2));

      await dao.updateEditedMessage(messageId: 'quoted', plaintext: 'updated', revision: 1);
      container.invalidate(chatMessagesProvider('room'));
      await _flush(tester);
      expect(find.text('original', findRichText: true), findsNothing);
      expect(find.text('updated', findRichText: true), findsNWidgets(2));

      if (action == 'delete here') {
        tester.widget<MessageBubble>(find.byType(MessageBubble)).onDelete();
      } else {
        if (action == 'delete everywhere') {
          await dao.markDeletedForEveryone('quoted');
        } else {
          sql.execute("UPDATE message SET expires_at=1 WHERE message_id='quoted'");
        }
        container.invalidate(chatMessagesProvider('room'));
      }
      await _flush(tester);
      expect(find.text('updated', findRichText: true), findsNothing);
      expect(composer.text, 'unsent draft');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
