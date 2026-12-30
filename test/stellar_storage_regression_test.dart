import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/media/media_attachment_service.dart';
import 'package:stellar_ecc/core/storage/call_invite_cache.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/expiry_sweeper.dart';

class _Store extends Fake implements StellarDatabase {
  _Store(Database db)
      : messageDao = MessageDao(db),
        chatDao = ChatDao(db),
        mediaBlobDao = MediaBlobDao(db),
        callInvites = CallInviteCache(db);

  @override
  final MessageDao messageDao;
  @override
  final ChatDao chatDao;
  @override
  final MediaBlobDao mediaBlobDao;
  @override
  final CallInviteCache callInvites;
}

class _Media extends Fake implements MediaAttachmentService {
  final wiped = <String>{};
  bool fail = false;

  @override
  Future<void> wipeAttachmentKey(String blobId) async {
    if (fail) throw StateError('Simulated unavailable storage');
    wiped.add(blobId);
  }
}

void main() {
  late Database db;
  late _Store store;
  late MessageDao messages;
  late _Media media;

  setUp(() {
    db = sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys = ON');
    StellarDatabase.migrateTestSchema(db);
    db.execute("INSERT INTO chat(chat_id, chat_type, display_name, created_at) "
        "VALUES ('direct','direct','Direct',0), ('group','group','Group',0)");
    store = _Store(db);
    messages = store.messageDao;
    media = _Media();
  });
  tearDown(() {
    expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    db.dispose();
  });

  Future<void> add(String id, {String room = 'direct', String? parent,
      String? text, String sender = 'alice', bool deferred = false}) =>
      messages.insert(messageId: id, chatId: room, senderId: sender,
        plaintext: text ?? id, ttlSeconds: 0, replyToId: parent,
        deferMissingReply: deferred, deliveryToken: Uint8List(16));

  void expire(String id) => db.execute(
      'UPDATE message SET expires_at = 1 WHERE message_id = ?', [id]);

  Future<bool> history(String id, {String? parent}) =>
      messages.insertHistoryMessage(messageId: id, chatId: 'group',
        senderId: 'alice', plaintext: id, sentAt: 20,
        expiresAt: MessageDao.neverExpiresAt, replyToId: parent);

  test('stale local draft stays usable without a dead or foreign parent', () async {
    await add('gone');
    await add('other', room: 'group');
    await add('deleted');
    await messages.markDeletedForEveryone('deleted');
    expire('gone');
    for (final id in ['gone','other','deleted','missing']) {
      await add('draft-$id', parent: id);
      final row = (await messages.byId('draft-$id'))!;
      expect(row['reply_to_id'], isNull);
      expect(row['pending_reply_to_id'], isNull);
      expect(row['body_plaintext'], 'draft-$id');
    }
    await add('missing');
    expect((await messages.byId('draft-missing'))!['reply_to_id'], isNull);
  });

  test('history repairs reversed replies without replay or cross-chat links', () async {
    expect(await history('child', parent: 'parent'), isTrue);
    expect(await history('foreign-child', parent: 'foreign'), isTrue);
    await add('live-child', room: 'group', parent: 'parent', deferred: true);
    StellarDatabase.migrateTestSchema(db);
    await add('foreign');
    expect(await history('parent'), isTrue);
    for (final id in ['child', 'live-child']) {
      final row = (await messages.byId(id))!;
      expect(row['reply_to_id'], 'parent');
      expect(row['pending_reply_to_id'], isNull);
    }
    expect((await messages.byId('foreign-child'))!['reply_to_id'], isNull);
    expect(await history('child', parent: 'foreign'), isFalse);
    await messages.secureDelete('parent');
    await history('parent');
    expect((await messages.byId('child'))!['reply_to_id'], isNull);
  });

  test('same-second order survives paginating past a removed cursor', () async {
    for (final id in ['z','y','c','a']) {
      await add(id, text: 'value-$id');
    }
    db.execute('UPDATE message SET sent_at = 1');
    final page = await messages.recentForChat('direct', limit: 2);
    expect(page.map((r) => r['message_id']), ['c','a']);
    final summary = (await store.chatDao.all()).firstWhere((r) => r['chat_id'] == 'direct');
    expect(summary['last_message_preview'], 'value-a');
    expect((await messages.searchChat('direct','VALUE')).map((r) => r['message_id']),
        ['z','y','c','a']);
    await messages.secureDelete('c');
    final older = await messages.olderForChat('direct', beforeMessageId: 'c',
      beforeSentAt: 1, beforeLocalSequence: page.first['local_sequence'] as int);
    expect(older.map((r) => r['message_id']), ['z','y']);
  });

  test('MK/SQ use the same literal matching in both search paths', () async {
    await add('1', text: 'СКОПЈЕ ЃОРЧЕ');
    await add('2', text: 'ËNDËRR ÇAJ');
    await add('3', text: '100%');
    for (final word in ['скопје','Ѓорче','ëndërr','çaj','%']) {
      expect(await messages.searchChat('direct', word), hasLength(1));
      expect(await messages.searchInChat(chatId: 'direct', query: word), hasLength(1));
    }
  });

  test('only live incoming messages produce one receipt before cleanup', () async {
    for (final id in ['live','expired','deleted','single']) {
      await add(id);
    }
    await add('outgoing', sender: 'me');
    await messages.markDeletedForEveryone('deleted');
    expire('expired');
    for (final id in ['expired','deleted']) {
      expect(await messages.markMessageReadAndGetReceipt(id), isNull);
    }
    expect(await messages.markMessageReadAndGetReceipt('single'), isNotNull);
    expect(await messages.markMessageReadAndGetReceipt('single'), isNull);
    final rows = await messages.markChatRead(chatId: 'direct', localNickname: 'me');
    expect(rows.map((r) => r['message_id']), ['live']);
    expect(await messages.markChatRead(chatId: 'direct', localNickname: 'me'), isEmpty);
    for (final id in ['expired','deleted','outgoing']) {
      expect((await messages.byId(id))!['read_at'], isNull);
    }
    expect(messages.canSendReadReceipt('live'), isTrue);
    expire('live');
    expect(messages.canSendReadReceipt('live'), isFalse);
  });

  test('pending file cleanup survives a failed key wipe and reopen', () async {
    final dir = await Directory.systemTemp.createTemp('stellar-reopen-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/fixture.db';
    final file = await File('${dir.path}/media.enc').writeAsBytes([1,2]);
    Database open() {
      final db = sqlite3.open(path);
      db.execute('PRAGMA foreign_keys = ON');
      StellarDatabase.migrateTestSchema(db);
      return db;
    }
    final first = open();
    final saved = _Store(first);
    first.execute("INSERT INTO chat(chat_id,chat_type,display_name,created_at) "
        "VALUES('room','direct','Test',1)");
    await saved.messageDao.insert(messageId: 'item', chatId: 'room',
        senderId: 'bob', plaintext: '', ttlSeconds: 30);
    await saved.mediaBlobDao.insert(blobId: 'blob', messageId: 'item',
        mimeType: 'application/octet-stream', filePath: file.path,
        expiresAt: MessageDao.neverExpiresAt);
    expect((await saved.mediaBlobDao.byId('blob'))!['expires_at'],
        (await saved.messageDao.byId('item'))!['expires_at']);
    await saved.messageDao.secureDelete('item');
    media.fail = true;
    await MediaAttachmentService.drainCleanup(saved, media);
    expect(saved.mediaBlobDao.pendingCleanup(), hasLength(1));
    first.dispose();
    final second = open();
    addTearDown(second.dispose);
    final reopened = _Store(second);
    media.fail = false;
    await ExpirySweeper(reopened, mediaService: media).sweepOnce();
    expect(await file.exists(), isFalse);
    expect(media.wiped, contains('blob'));
    expect(reopened.mediaBlobDao.pendingCleanup(), isEmpty);
  });

  test('an individual media failure does not stall unrelated expiration', () async {
    final dir = await Directory.systemTemp.createTemp('stellar-sweep-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/fixture.enc').writeAsBytes([1]);
    await add('bad');
    await add('other');
    await store.mediaBlobDao.insert(blobId:'b', messageId:'bad',
        filePath:file.path, mimeType:'application/octet-stream', expiresAt:1);
    expire('bad');
    expire('other');
    media.fail = true;
    final sweeper = ExpirySweeper(store, mediaService: media);
    await sweeper.sweepOnce();
    expect(await messages.byId('other'), isNull);
    expect(store.mediaBlobDao.pendingCleanup(), hasLength(1));
    media.fail = false;
    await sweeper.sweepOnce();
    expect(await file.exists(), isFalse);
    expect(store.mediaBlobDao.pendingCleanup(), isEmpty);
  });
  test('legacy recovery limits deletion to old, unlinked app files', () async {
    final dir = await Directory.systemTemp.createTemp('stellar-recovery-');
    addTearDown(() => dir.delete(recursive: true));
    const orphan = '10000000-0000-4000-8000-000000000001';
    const known = '10000000-0000-4000-8000-000000000002';
    const newId = '10000000-0000-4000-8000-000000000003';
    const alternate = '10000000-0000-4000-8000-000000000004';
    Future<File> oldFile(String name) async {
      final file = await File('${dir.path}/$name.enc').writeAsBytes([1]);
      await file.setLastModified(DateTime.now().subtract(const Duration(days: 2)));
      return file;
    }
    final stale = await oldFile(orphan);
    final linked = await oldFile(known);
    final other = await oldFile('other');
    final active = await File('${dir.path}/$newId.enc').writeAsBytes([2]);
    final renamed = await oldFile(alternate);
    await add('item');
    await store.mediaBlobDao.insert(blobId:known, messageId:'item',
        mimeType:'application/octet-stream', filePath:linked.path,
        expiresAt:MessageDao.neverExpiresAt);
    await store.mediaBlobDao.insert(blobId:'reference', messageId:'item',
        mimeType:'application/octet-stream', filePath:renamed.path,
        expiresAt:MessageDao.neverExpiresAt);
    await MediaAttachmentService.queueOldMedia(store, dir);
    await MediaAttachmentService.drainCleanup(store, media);
    expect(await stale.exists(), isFalse);
    expect(media.wiped, {orphan});
    for (final file in [linked, other, active, renamed]) {
      expect(await file.exists(), isTrue);
    }
  });

  test('orphan cleanup preserves a referenced Windows path alias', () async {
    await add('keep');
    const file = r'C:\Stellar\media\active.enc';
    await store.mediaBlobDao.insert(
      blobId: 'active',
      messageId: 'keep',
      mimeType: 'application/octet-stream',
      filePath: file,
      expiresAt: MessageDao.neverExpiresAt,
    );
    final dao = store.mediaBlobDao;
    dao.enqueueIfUnreferenced('alias', 'c:/stellar/MEDIA/active.enc');
    expect(dao.pendingCleanup(), isEmpty);
    expect(db.select('SELECT * FROM media_cleanup'), isEmpty);
    db.execute("INSERT INTO media_cleanup(blob_id,message_id,file_path) "
        "VALUES('legacy-alias','','C:/Stellar/media/active.enc')");
    expect(dao.pendingCleanup(), isEmpty);
    dao.enqueueIfUnreferenced('orphan', 'c:/stellar/media/orphan.enc');
    expect(dao.pendingCleanup().single['blob_id'], 'orphan');
  }, skip: !Platform.isWindows);

  for (final purge in [false, true]) {
    test('retire offline payloads while preserving independent control rows (purge=$purge)', () async {
      await add('m');
      await add('other');
      final queue = TransportOutboxDao(db);
      for (final kind in ['message', 'message_receipt', 'ack', 'control', 'other', 'sent']) {
        await queue.enqueue(
          messageId: kind == 'other' ? 'other' : 'm',
          transportId: kind,
          transportType: ['sent', 'other'].contains(kind) ? 'message' : kind,
          deliveryToken: Uint8List(16),
          recipientRoute: 'bob',
          envelopeBytes: Uint8List(10),
          createdAt: 1,
        );
      }
      await queue.markRelaySent('sent');
      if (purge) {
        db.execute("CREATE TRIGGER fail_delete BEFORE DELETE ON message "
            "BEGIN SELECT RAISE(ABORT,'simulated'); END");
        await expectLater(messages.secureDelete('m'), throwsA(isA<SqliteException>()));
        expect(await queue.forMessageId('m'), hasLength(5));
        db.execute('DROP TRIGGER fail_delete');
        await messages.secureDelete('m');
      } else {
        await messages.markDeletedForEveryone('m');
      }
      expect((await queue.forMessageId('m')).map((r) => r['transport_id']),
          unorderedEquals(['ack', 'control', 'sent']));
      expect(await queue.forMessageId('other'), hasLength(1));
    });
  }
}
