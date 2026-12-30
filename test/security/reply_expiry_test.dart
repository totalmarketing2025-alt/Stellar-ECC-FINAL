import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/storage/call_invite_cache.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/expiry_sweeper.dart';

class _Store extends Fake implements StellarDatabase {
  _Store(Database db)
      : messageDao = MessageDao(db),
        mediaBlobDao = MediaBlobDao(db),
        callInvites = CallInviteCache(db);

  @override
  final MessageDao messageDao;
  @override
  final MediaBlobDao mediaBlobDao;
  @override
  final CallInviteCache callInvites;
}

void main() {
  late Database db;
  late _Store store;

  setUp(() {
    db = sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys = ON');
    StellarDatabase.migrateTestSchema(db);
    db.execute("INSERT INTO chat(chat_id,chat_type,display_name,created_at) "
        "VALUES('chat','direct','Test',1)");
    store = _Store(db);
  });
  tearDown(() => db.dispose());

  void add(String id, {String? replyTo, int expiry = MessageDao.neverExpiresAt}) {
    db.execute(
      "INSERT INTO message(message_id,chat_id,sender_id,body_plaintext,"
      "sent_at,expires_at,reply_to_id,status) VALUES(?,'chat','test',?,1,?,?,'read')",
      [id, 'body-$id', expiry, replyTo],
    );
  }

  test('local deletion detaches direct replies and keeps nested replies', () async {
    add('parent');
    add('reply1', replyTo: 'parent');
    add('reply2', replyTo: 'parent');
    add('nested', replyTo: 'reply1');
    await store.messageDao.secureDelete('parent');
    expect(await store.messageDao.byId('parent'), isNull);
    for (final id in ['reply1', 'reply2']) {
      final reply = (await store.messageDao.byId(id))!;
      expect(reply['body_plaintext'], 'body-$id');
      expect(reply['expires_at'], MessageDao.neverExpiresAt);
      expect(reply['reply_to_id'], isNull);
    }
    expect((await store.messageDao.byId('nested'))!['reply_to_id'], 'reply1');
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test('expiry removes a replied-to message and other expired rows', () async {
    add('parent', expiry: 1);
    add('reply', replyTo: 'parent');
    add('other', expiry: 2);
    await ExpirySweeper(store).sweepOnce();
    expect(await store.messageDao.expired(), isEmpty);
    expect((await store.messageDao.byId('reply'))!['reply_to_id'], isNull);
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test('failed deletion rolls back and does not block the expiry batch', () async {
    add('parent', expiry: 1);
    add('reply', replyTo: 'parent');
    add('other', expiry: 2);
    db.execute('''
      CREATE TRIGGER stop_parent_delete BEFORE DELETE ON message
      WHEN OLD.message_id = 'parent'
      BEGIN SELECT RAISE(ABORT, 'test failure'); END;
    ''');
    final sweeper = ExpirySweeper(store);
    await sweeper.sweepOnce();
    expect((await store.messageDao.byId('parent'))!['body_plaintext'],
        'body-parent');
    expect((await store.messageDao.byId('reply'))!['reply_to_id'], 'parent');
    expect(await store.messageDao.byId('other'), isNull);
    db.execute('DROP TRIGGER stop_parent_delete');
    await sweeper.sweepOnce();
    expect(await store.messageDao.expired(), isEmpty);
    expect((await store.messageDao.byId('reply'))!['reply_to_id'], isNull);
  });
}
