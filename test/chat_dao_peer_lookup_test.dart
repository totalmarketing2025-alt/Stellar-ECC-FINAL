import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/storage/database.dart';

void main() {
  late Database database;
  late ChatDao chatDao;

  setUp(() {
    database = sqlite3.openInMemory();
    database.execute('''
      CREATE TABLE chat (
        chat_id TEXT PRIMARY KEY,
        chat_type TEXT NOT NULL,
        display_name TEXT NOT NULL,
        default_ttl_sec INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        peer_name TEXT,
        peer_device_id INTEGER
      );
    ''');
    chatDao = ChatDao(database);
  });

  tearDown(() => database.dispose());

  test('directByPeer matches local chats case-insensitively', () async {
    await chatDao.insert(
      chatId: 'receiver-local-chat',
      chatType: 'direct',
      displayName: 'MarvelTest',
      defaultTtlSec: 3600,
      peerName: 'MarvelTest',
      peerDeviceId: 1,
    );
    final row = await chatDao.directByPeer('  marveltest  ');
    expect(row?['chat_id'], 'receiver-local-chat');
  });

  test('directByPeer ignores group chats', () async {
    await chatDao.insert(
      chatId: 'group-chat',
      chatType: 'group',
      displayName: 'MarvelTest',
      defaultTtlSec: 3600,
      peerName: 'MarvelTest',
      peerDeviceId: 1,
    );
    expect(await chatDao.directByPeer('MarvelTest'), isNull);
  });

  test('directByPeer returns null for empty or unknown peer', () async {
    expect(await chatDao.directByPeer('   '), isNull);
    expect(await chatDao.directByPeer('unknown'), isNull);
  });
}
