// Functional QA for temporary in-memory stores. On Android call this after
// StellarDatabase.open() has registered the normal SQLCipher driver.
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/storage/call_invite_cache.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/expiry_sweeper.dart';

class _Store implements StellarDatabase {
  _Store(this.db);
  final Database db;
  @override
  late final messageDao = MessageDao(db);
  @override
  late final mediaBlobDao = MediaBlobDao(db);
  @override
  late final callInvites = CallInviteCache(db);
  @override
  late final transportOutboxDao = TransportOutboxDao(db);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected test dependency');
}

Future<List<Map<String, dynamic>>> runMessageProbes() async {
  final checks = <Map<String, dynamic>>[];
  final db = sqlite3.openInMemory();
  final dir = await Directory.systemTemp.createTemp('stellar-message-qa-');
  try {
    db.execute('PRAGMA foreign_keys = ON');
    // The disposable emulator uses the same schema as the regression suite.
    // ignore: invalid_use_of_visible_for_testing_member
    StellarDatabase.migrateTestSchema(db);
    db.execute("INSERT INTO chat(chat_id,chat_type,display_name,created_at) "
        "VALUES ('d','direct','Direct',1),('g','group','Group',1),"
        "('pages','group','Pages',1)");
    final store = _Store(db);
    final messages = store.messageDao;
    final sweeper = ExpirySweeper(store);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    void check(String id, String expected, String actual) {
      checks.add({'id': 'msg_$id', 'expected': expected, 'actual': actual,
        'ok': expected == actual});
    }
    Future<void> add(String id, {String chat = 'd', String? parent}) =>
        messages.insert(messageId: id, chatId: chat, senderId: 'qa',
          plaintext: 'fixture', ttlSeconds: 3600, replyToId: parent);
    void expire(String id) {
      db.execute('UPDATE message SET expires_at=? WHERE message_id=?',
          [now - 1, id]);
    }
    Future<File> addMedia(String id, int expiry) async {
      final file = File('${dir.path}/$id.bin');
      await file.writeAsBytes([23, 17, 8]);
      await store.mediaBlobDao.insert(blobId: 'blob-$id', messageId: id,
          mimeType: 'application/octet-stream', filePath: file.path,
          expiresAt: expiry);
      return file;
    }

    // An already stored reply survives expiry. Compare to a draft sent
    // after a sweep. In the latter case the chat still has the old ID.
    for (final chat in ['d', 'g']) {
      final parent = '$chat-original';
      final first = '$chat-first';
      final draft = '$chat-draft';
      await add(parent, chat: chat);
      await add(first, chat: chat, parent: parent);
      expire(parent);
      await sweeper.sweepOnce();
      final existing = await messages.byId(first);
      check('${chat}_existing_reply', 'detached',
          existing != null && existing['reply_to_id'] == null
              ? 'detached' : 'unexpected');
      String outcome;
      try {
        await add(draft, chat: chat, parent: parent);
        final added = await messages.byId(draft);
        outcome = added != null && added['reply_to_id'] == null
            ? 'detached' : 'unexpected';
      } on SqliteException catch (e) {
        outcome = 'sqlite_${e.extendedResultCode}';
      }
      check('${chat}_expired_parent_draft', 'detached', outcome);
    }

    // Simulate two group history pages delivered in either order. Replaying
    // the same ID must not duplicate a row or move its original deadline.
    Future<bool> history(String id, {String chat = 'g', String? parent,
        int? expires}) => messages.insertHistoryMessage(
          messageId: id, chatId: chat, senderId: 'qa', plaintext: 'history',
          sentAt: now - 10, expiresAt: expires ?? now + 600, replyToId: parent);
    await history('p1');
    await history('r1', parent: 'p1');
    check('ordered_history', 'p1', '${(await messages.byId('r1'))?['reply_to_id']}');
    await history('r2', parent: 'p2');
    await history('p2');
    final duplicate = await history('r2', parent: 'p2', expires: now + 900);
    final afterReplay = await messages.byId('r2');
    check('group_history_duplicate', 'false/600',
        '$duplicate/${(afterReplay!['expires_at'] as int) - now}');
    check('group_history_out_of_order', 'p2', "${afterReplay['reply_to_id']}");
    check('group_expired_history', 'false',
        '${await history('gone', expires: now - 1)}');

    // Same-second bursts exercise both halves of the pagination cursor.
    for (var i = 0; i < 123; ++i) {
      await history('pg${i.toString().padLeft(3, '0')}', chat: 'pages');
    }
    var page = await messages.recentForChat('pages');
    final seen = <String>[];
    for (var i = 0; page.isNotEmpty && i < 5; ++i) {
      seen.insertAll(0, page.map((r) => r['message_id'] as String));
      page = await messages.olderForChat('pages',
          beforeSentAt: page.first['sent_at'] as int,
          beforeMessageId: page.first['message_id'] as String);
    }
    check('group_history_cursor', '123/123/pg000/pg122',
        seen.isEmpty ? 'empty' :
        '${seen.length}/${seen.toSet().length}/${seen.first}/${seen.last}');

    // Probe the same eligibility check the outbox uses before each upload.
    final outbox = store.transportOutboxDao;
    for (final chat in ['d', 'g']) {
      final id = 'queue-$chat';
      await add(id, chat: chat);
      await outbox.enqueue(messageId: id, deliveryToken: Uint8List(16),
          recipientRoute: 'tester', envelopeBytes: Uint8List(10), createdAt: now);
      bool eligible() => outbox.stillPending(id, message: true);
      final before = eligible();
      expire(id);
      await outbox.wakeRetries();
      final after = eligible();
      await sweeper.sweepOnce();
      check('${chat}_offline_queue', 'true/false/false',
          '$before/$after/${eligible()}');
    }

    // Use tiny synthetic files only. Their contents and paths never leave
    // this scope. A later media deadline models a slow attachment write.
    for (final skew in [false, true]) {
      final id = 'attachment-$skew';
      await add(id);
      expire(id);
      final file = await addMedia(id, skew ? now + 15 : now - 1);
      await sweeper.sweepOnce();
      final row = await store.mediaBlobDao.byMessageId(id);
      final message = await messages.byId(id);
      check(skew ? 'media_later_deadline' : 'media_matched_deadline',
          'message=false/blob=false/file=false',
          'message=${message != null}/blob=${row != null}/file=${await file.exists()}');
    }

    // Fail just one attachment-row deletion. Other expired messages should
    // still be processed, and the row should be retried on a later sweep.
    await add('broken');
    await add('unrelated');
    expire('broken');
    expire('unrelated');
    await addMedia('broken', now - 1);
    db.execute("CREATE TRIGGER qa_media_failure BEFORE DELETE ON media_blob "
        "WHEN OLD.blob_id = 'blob-broken' "
        "BEGIN SELECT RAISE(ABORT, 'synthetic media failure'); END;");
    var threw = false;
    try {
      await sweeper.sweepOnce();
    } on SqliteException {
      threw = true;
    } finally {
      db.execute('DROP TRIGGER qa_media_failure');
    }
    check('media_failure_isolation', 'threw=false/unrelated=false',
        'threw=$threw/unrelated=${await messages.byId('unrelated') != null}');
    await sweeper.sweepOnce();
    check('media_failure_retry', '0', '${(await messages.expired()).length}');
    check('foreign_key_integrity', '0', '${db.select('PRAGMA foreign_key_check').length}');
    return checks;
  } finally {
    db.dispose();
    await dir.delete(recursive: true);
  }
}
