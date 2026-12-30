import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlcipher_flutter_libs/sqlcipher_flutter_libs.dart';
import 'package:sqlite3/sqlite3.dart';

import '../security/platform_key_store.dart';
import 'contact_trust.dart';
import 'call_invite_cache.dart';

/// Opens the ephemeral, SQLCipher-encrypted local message database and
/// exposes small DAO-style wrapper classes over hand-written SQL — no
/// code-generation step required to build this project.
class StellarDatabase {
  StellarDatabase._(this._db);

  final Database _db;

  late final CallInviteCache callInvites = CallInviteCache(_db);
  late final ContactTrust contactTrust = ContactTrust(_db);
  late final TrustedIdentityDao trustedIdentityDao = TrustedIdentityDao(_db);
  late final PreKeyDao preKeyDao = PreKeyDao(_db);
  late final SignedPreKeyDao signedPreKeyDao = SignedPreKeyDao(_db);
  late final SessionDao sessionDao = SessionDao(_db);
  late final SenderKeyDao senderKeyDao = SenderKeyDao(_db);
  late final ChatDao chatDao = ChatDao(_db);
  late final MessageDao messageDao = MessageDao(_db);
  late final ReactionDao reactionDao = ReactionDao(_db);
  late final MediaBlobDao mediaBlobDao = MediaBlobDao(_db);
  late final ModerationOutboxDao moderationOutboxDao = ModerationOutboxDao(_db);
  late final TransportOutboxDao transportOutboxDao = TransportOutboxDao(_db);

  static Future<StellarDatabase> open() async {
    sqlite3_open.open.overrideFor(sqlite3_open.OperatingSystem.android, openCipherOnAndroid);
    final dir = await getApplicationSupportDirectory();
    final dbPath = p.join(dir.path, 'stellar_ephemeral.sqlite');

    final keyStore = PlatformKeyStore();
    final rawKey = await keyStore.getOrCreateDatabaseKey();
    final hexKey = _bytesToHex(rawKey);

    final db = sqlite3.open(dbPath);

    final cipherVersion = db.select('PRAGMA cipher_version;');

    if (cipherVersion.isEmpty) {
      db.dispose();
      throw StateError(
        'SQLCipher is not available. '
        'Refusing to open the database without encryption.',
      );
    }
    // SQLCipher key pragma must be the first statement executed on the
    // connection, before any schema access.
    db.execute("PRAGMA key = \"x'$hexKey'\";");
    db.execute('PRAGMA cipher_page_size = 4096;');
    db.execute('PRAGMA kdf_iter = 256000;');
    db.execute('PRAGMA secure_delete = ON;'); // overwrite freed pages, see Phase 2
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute('PRAGMA busy_timeout = 250;');

    _runMigrations(db);

    return StellarDatabase._(db);
  }

  static void _ensureMessageDeliveryTokenColumn(Database db) {
    final columns = db.select('PRAGMA table_info(message);');
    final hasDeliveryToken = columns.any(
      (row) => row['name'] == 'delivery_token',
    );

    if (!hasDeliveryToken) {
      db.execute(
        'ALTER TABLE message ADD COLUMN delivery_token BLOB;',
      );
    }
  }

  static void _ensureMessageEnhancementColumns(Database db) {
    final columns = db.select('PRAGMA table_info(message);');
    final names = columns.map((row) => row['name']).toSet();
    for (final entry in const {
      'edited_at': 'INTEGER',
      'edit_revision': 'INTEGER NOT NULL DEFAULT 0',
      'is_deleted': 'INTEGER NOT NULL DEFAULT 0',
      'is_mention': 'INTEGER NOT NULL DEFAULT 0',
      'is_reply_to_me': 'INTEGER NOT NULL DEFAULT 0',
      'pending_reply_to_id': 'TEXT',
    }.entries) {
      if (!names.contains(entry.key)) {
        db.execute('ALTER TABLE message ADD COLUMN ${entry.key} ${entry.value};');
      }
    }
  }

  static void _ensureMessageAttachmentViewColumns(Database db) {
    final names = db
        .select('PRAGMA table_info(message);')
        .map((row) => row['name'])
        .toSet();
    for (final entry in const {
      'attachment_view_mode': "TEXT NOT NULL DEFAULT 'normal'",
      'attachment_view_seconds': 'INTEGER NOT NULL DEFAULT 0',
      'attachment_view_opened_at': 'INTEGER',
    }.entries) {
      if (!names.contains(entry.key)) {
        db.execute(
          'ALTER TABLE message ADD COLUMN ${entry.key} ${entry.value};',
        );
      }
    }
  }

  static void _ensureTransportOutboxSchema(Database db) {
    final columns = db.select('PRAGMA table_info(transport_outbox);');
    final hasTransportId =
        columns.any((row) => row['name'] == 'transport_id');

    if (!hasTransportId) {
      // Preserve every pending legacy envelope. Existing direct-message
      // rows retain message_id as their transport_id.
      db.execute('DROP INDEX IF EXISTS idx_transport_outbox_due;');
      db.execute('ALTER TABLE transport_outbox RENAME TO transport_outbox_legacy;');

      db.execute('''
        CREATE TABLE transport_outbox (
          transport_id    TEXT PRIMARY KEY,
          message_id      TEXT NOT NULL,
          delivery_token  BLOB NOT NULL,
          recipient_route TEXT NOT NULL,
          envelope_bytes  BLOB NOT NULL,
          created_at      INTEGER NOT NULL,
          state           TEXT NOT NULL,
          attempt_count   INTEGER NOT NULL DEFAULT 0,
          next_attempt_at INTEGER NOT NULL,
          last_error      TEXT
        );
      ''');

      db.execute('''
        INSERT INTO transport_outbox (
          transport_id, message_id, delivery_token, recipient_route,
          envelope_bytes, created_at, state, attempt_count,
          next_attempt_at, last_error
        )
        SELECT
          message_id, message_id, delivery_token, recipient_route,
          envelope_bytes, created_at, state, attempt_count,
          next_attempt_at, last_error
        FROM transport_outbox_legacy;
      ''');

      db.execute('DROP TABLE transport_outbox_legacy;');
    }

    // Existing records are normal messages by default. Distribution
    // records use a dedicated callback lifecycle.
    final refreshedColumns =
        db.select('PRAGMA table_info(transport_outbox);');
    final hasTransportType = refreshedColumns.any(
      (row) => row['name'] == 'transport_type',
    );

    if (!hasTransportType) {
      db.execute(
        "ALTER TABLE transport_outbox "
        "ADD COLUMN transport_type TEXT NOT NULL DEFAULT 'message';",
      );
    }

    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_transport_outbox_due
      ON transport_outbox(next_attempt_at);
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_transport_outbox_message
      ON transport_outbox(message_id);
    ''');
  }

  // Exercise the actual schema on SQLite fixtures without introducing a
  // plaintext alternative to open() for the application.
  @visibleForTesting
  static void migrateTestSchema(Database db) => _runMigrations(db);

  static void _runMigrations(Database db) {
    // SQLite's built-in lower() folds ASCII only. Keep this connection-local:
    // no duplicate plaintext column or persistent search index for expiring text.
    db.createFunction(
      functionName: 'stellar_lower',
      argumentCount: const AllowedArgumentCount(1),
      deterministic: true,
      function: (args) => (args.single as String?)?.toLowerCase() ?? '',
    );
    db.execute('''
      CREATE TABLE IF NOT EXISTS chat (
        chat_id         TEXT PRIMARY KEY,
        chat_type       TEXT NOT NULL,
        display_name    TEXT NOT NULL,
        default_ttl_sec INTEGER NOT NULL DEFAULT 3600,
        created_at      INTEGER NOT NULL,
        peer_name       TEXT,
        peer_device_id  INTEGER,
        is_hidden       INTEGER NOT NULL DEFAULT 0
      );
    ''');

    _ensureChatPeerColumns(db);
    _ensureChatPinColumn(db);
    _ensureChatHiddenColumn(db);

    db.execute('''
      CREATE TABLE IF NOT EXISTS message (
        message_id          TEXT PRIMARY KEY,
        chat_id              TEXT NOT NULL REFERENCES chat(chat_id) ON DELETE CASCADE,
        sender_id             TEXT NOT NULL,
        body_plaintext         TEXT,
        sent_at                 INTEGER NOT NULL,
        delivered_at             INTEGER,
        read_at                   INTEGER,
        expires_at                 INTEGER NOT NULL,
        reply_to_id                 TEXT REFERENCES message(message_id),
        status                       TEXT NOT NULL
      );
    ''');
    db.execute('CREATE INDEX IF NOT EXISTS idx_message_expiry ON message(expires_at);');
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_message_reply ON message(reply_to_id) '
      'WHERE reply_to_id IS NOT NULL;',
    );
    db.execute('CREATE INDEX IF NOT EXISTS idx_message_chat ON message(chat_id);');
    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_message_chat_history '
      'ON message(chat_id, sent_at DESC, message_id DESC);',
    );

    _ensureMessageDeliveryTokenColumn(db);
    _ensureMessageEnhancementColumns(db);
    _ensureMessageAttachmentViewColumns(db);
    // The implicit rowid at the end of this index orders equal-second arrivals.
    db.execute('CREATE INDEX IF NOT EXISTS idx_message_arrival '
        'ON message(chat_id, sent_at)');
    db.execute('CREATE INDEX IF NOT EXISTS idx_message_pending_reply '
        'ON message(pending_reply_to_id) WHERE pending_reply_to_id IS NOT NULL');
    // Page delivery is not ordered. Resolve a waiting child in the same
    // transaction as its parent, even when a different isolate does the insert.
    db.execute('''
      CREATE TRIGGER IF NOT EXISTS resolve_pending_reply AFTER INSERT ON message
      WHEN NEW.is_deleted = 0 AND NEW.expires_at > CAST(strftime('%s','now') AS INTEGER)
      BEGIN
        UPDATE message SET reply_to_id = NEW.message_id, pending_reply_to_id = NULL
        WHERE pending_reply_to_id = NEW.message_id AND chat_id = NEW.chat_id
          AND message_id != NEW.message_id AND reply_to_id IS NULL
          AND is_deleted = 0 AND expires_at > CAST(strftime('%s','now') AS INTEGER);
      END
    ''');

    // Per-recipient delivery/read receipts for outgoing direct and group messages.
    // Existing message rows are preserved; tracking begins for newly sent messages.
    db.execute('''
      CREATE TABLE IF NOT EXISTS message_recipient_status (
        message_id TEXT NOT NULL REFERENCES message(message_id) ON DELETE CASCADE,
        recipient_nickname TEXT NOT NULL,
        delivered_at INTEGER,
        read_at INTEGER,
        PRIMARY KEY (message_id, recipient_nickname)
      );
    ''');
    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_message_recipient_status_message
      ON message_recipient_status(message_id);
    ''');

    MessageDao.createDeliveryClaims(db);
    db.execute('''
      CREATE TABLE IF NOT EXISTS processed_envelope (
        delivery_token BLOB PRIMARY KEY,
        processed_at INTEGER NOT NULL
      );
    ''');

    db.execute(
      'CREATE INDEX IF NOT EXISTS idx_processed_envelope_time '
      'ON processed_envelope(processed_at);',
    );

    db.execute('''
      CREATE TABLE IF NOT EXISTS reaction (
        message_id TEXT NOT NULL REFERENCES message(message_id) ON DELETE CASCADE,
        sender_id  TEXT NOT NULL,
        emoji      TEXT NOT NULL,
        PRIMARY KEY (message_id, sender_id)
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS pinned_message (
        chat_id TEXT NOT NULL REFERENCES chat(chat_id) ON DELETE CASCADE,
        message_id TEXT NOT NULL REFERENCES message(message_id) ON DELETE CASCADE,
        pinned_by TEXT NOT NULL,
        pinned_at INTEGER NOT NULL,
        PRIMARY KEY (chat_id, message_id)
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS media_blob (
        blob_id    TEXT PRIMARY KEY,
        message_id TEXT NOT NULL REFERENCES message(message_id) ON DELETE CASCADE,
        mime_type  TEXT NOT NULL,
        file_path  TEXT NOT NULL,
        expires_at INTEGER NOT NULL
      );
    ''');

    // A cascade must not discard the only path to a file. Keep the cleanup
    // job in the same transaction, with no message content or foreign key.
    db.execute('CREATE INDEX IF NOT EXISTS idx_media_message ON media_blob(message_id)');
    db.execute("""
      CREATE TABLE IF NOT EXISTS media_cleanup (
        blob_id TEXT PRIMARY KEY, message_id TEXT NOT NULL, file_path TEXT NOT NULL
      )
    """);
    db.execute("""
      CREATE TRIGGER IF NOT EXISTS remember_message_media BEFORE DELETE ON message
      BEGIN
        INSERT OR IGNORE INTO media_cleanup (blob_id, message_id, file_path)
          SELECT blob_id, message_id, file_path FROM media_blob
          WHERE message_id = OLD.message_id;
      END
    """);

    // Signal protocol state — long-lived, no TTL, separate from the
    // ephemeral message tables above (Phase 2 §2A vs §2B distinction).
    db.execute('''
      CREATE TABLE IF NOT EXISTS transport_outbox (
  message_id       TEXT PRIMARY KEY,
  delivery_token   BLOB NOT NULL,
  recipient_route  TEXT NOT NULL,
  envelope_bytes   BLOB NOT NULL,
  created_at       INTEGER NOT NULL,
  state            TEXT NOT NULL,
  attempt_count    INTEGER NOT NULL DEFAULT 0,
  next_attempt_at  INTEGER NOT NULL,
  last_error       TEXT
);
CREATE INDEX IF NOT EXISTS idx_transport_outbox_due
ON transport_outbox(next_attempt_at);

CREATE TABLE IF NOT EXISTS moderation_outbox (
        message_id             TEXT PRIMARY KEY,
        direction              TEXT NOT NULL,
        sender                 TEXT NOT NULL,
        recipient              TEXT NOT NULL,
        chat_id                TEXT,
        content_type           TEXT NOT NULL,
        plaintext              TEXT NOT NULL,
        attachment_mime_type   TEXT,
        attachment_blob_id     TEXT,
        created_at             INTEGER NOT NULL,
        attempt_count          INTEGER NOT NULL DEFAULT 0,
        next_attempt_at        INTEGER NOT NULL,
        last_error             TEXT
      );
    ''');

    _ensureTransportOutboxSchema(db);

    db.execute('''
      CREATE INDEX IF NOT EXISTS idx_moderation_outbox_due
      ON moderation_outbox(next_attempt_at);
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS trusted_identity (
        name      TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        key_bytes BLOB NOT NULL,
        PRIMARY KEY (name, device_id)
      );
    ''');

    ContactTrust.migrate(db);
    TransportOutboxDao.installIdentityGuard(db);
    CallInviteCache.migrate(db);

    db.execute('''
      CREATE TABLE IF NOT EXISTS pre_key (
        id     INTEGER PRIMARY KEY,
        record BLOB NOT NULL
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS signed_pre_key (
        id     INTEGER PRIMARY KEY,
        record BLOB NOT NULL
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS session (
        name      TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        record    BLOB NOT NULL,
        PRIMARY KEY (name, device_id)
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS group_member (
        group_id  TEXT NOT NULL,
        nickname  TEXT NOT NULL,
        role      TEXT NOT NULL DEFAULT 'member',
        joined_at INTEGER NOT NULL,
        PRIMARY KEY (group_id, nickname),
        FOREIGN KEY (group_id) REFERENCES chat(chat_id) ON DELETE CASCADE
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS group_membership_state (
        group_id          TEXT PRIMARY KEY REFERENCES chat(chat_id) ON DELETE CASCADE,
        owner_nickname    TEXT NOT NULL,
        membership_epoch INTEGER NOT NULL DEFAULT 1,
        local_key_epoch  INTEGER NOT NULL DEFAULT 0,
        active            INTEGER NOT NULL DEFAULT 1
      );
    ''');

    db.execute('''
      CREATE TABLE IF NOT EXISTS group_policy (
        group_id TEXT PRIMARY KEY REFERENCES chat(chat_id) ON DELETE CASCADE,
        members_can_send INTEGER NOT NULL DEFAULT 1,
        members_can_send_media INTEGER NOT NULL DEFAULT 1,
        slow_mode_seconds INTEGER NOT NULL DEFAULT 0,
        updated_by TEXT NOT NULL DEFAULT ''
      );
    ''');

    // Sender Keys group state (Phase 3 §4) — persisted so group chats
    // survive an app restart, replacing the earlier in-memory-only store.
    db.execute('''
      CREATE TABLE IF NOT EXISTS sender_key (
        group_id  TEXT NOT NULL,
        sender    TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        record    BLOB NOT NULL,
        PRIMARY KEY (group_id, sender, device_id)
      );
    ''');
  }

  static void _ensureChatPeerColumns(Database db) {
    final columns = db.select('PRAGMA table_info(chat)');
    final names = columns.map((row) => row['name'] as String).toSet();

    if (!names.contains('peer_name')) {
      db.execute('ALTER TABLE chat ADD COLUMN peer_name TEXT;');
    }

    if (!names.contains('peer_device_id')) {
      db.execute('ALTER TABLE chat ADD COLUMN peer_device_id INTEGER;');
    }
  }

  static void _ensureChatHiddenColumn(Database db) {
    if (!db.select('PRAGMA table_info(chat)').any((row) => row['name'] == 'is_hidden')) {
      db.execute('ALTER TABLE chat ADD COLUMN is_hidden INTEGER NOT NULL DEFAULT 0;');
    }
  }

  static void _ensureChatPinColumn(Database db) {
    if (!db.select('PRAGMA table_info(chat)').any((row) => row['name'] == 'pinned_at')) {
      db.execute('ALTER TABLE chat ADD COLUMN pinned_at INTEGER;');
    }
  }

  static String _bytesToHex(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();


  /// Removes local application records while retaining the open database
  /// and its SQLCipher master key.
  Future<void> clearAllLocalData() async {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute('PRAGMA defer_foreign_keys = ON');
      for (final table in <String>[
        'message_recipient_status',
        'reaction',
        'media_blob',
        'media_cleanup',
        'message',
        'group_membership_state',
        'group_member',
        'sender_key',
        'session',
        'signed_pre_key',
        'pre_key',
        'call_invite_cache',
        'contact_trust',
        'trusted_identity',
        'delivery_claim',
        'processed_envelope',
        'moderation_outbox',
        'transport_outbox',
        'chat',
      ]) {
        _db.execute('DELETE FROM $table');
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void close() => _db.dispose();
}

class TrustedIdentityDao {
  TrustedIdentityDao(this._db);
  final Database _db;

  Future<Uint8List?> get(String name, int deviceId) async {
    final rows = _db.select(
      'SELECT key_bytes FROM trusted_identity WHERE name = ? AND device_id = ?',
      [name, deviceId],
    );
    if (rows.isEmpty) return null;
    return rows.first['key_bytes'] as Uint8List;
  }
}

class PreKeyDao {
  PreKeyDao(this._db);
  final Database _db;

  Future<Uint8List?> get(int id) async {
    final rows = _db.select('SELECT record FROM pre_key WHERE id = ?', [id]);
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  Future<Uint8List?> getFirst() async {
    final rows = _db.select(
      'SELECT record FROM pre_key ORDER BY id LIMIT 1',
    );
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  Future<void> put(int id, Uint8List record) async {
    _db.execute(
      'INSERT INTO pre_key (id, record) VALUES (?, ?) '
      'ON CONFLICT(id) DO UPDATE SET record = excluded.record',
      [id, record],
    );
  }

  Future<bool> contains(int id) async {
    final rows = _db.select('SELECT 1 FROM pre_key WHERE id = ?', [id]);
    return rows.isNotEmpty;
  }

  Future<int> count() async {
    final rows = _db.select('SELECT COUNT(*) AS count FROM pre_key');
    return (rows.first['count'] as int?) ?? 0;
  }

  Future<int?> maxId() async {
    final rows = _db.select('SELECT MAX(id) AS max_id FROM pre_key');
    return rows.first['max_id'] as int?;
  }

  Future<void> remove(int id) async {
    _db.execute('DELETE FROM pre_key WHERE id = ?', [id]);
  }
}

class SignedPreKeyDao {
  SignedPreKeyDao(this._db);
  final Database _db;

  Future<Uint8List?> get(int id) async {
    final rows = _db.select('SELECT record FROM signed_pre_key WHERE id = ?', [id]);
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  Future<List<Uint8List>> getAll() async {
    final rows = _db.select('SELECT record FROM signed_pre_key');
    return rows.map((r) => r['record'] as Uint8List).toList();
  }

  Future<void> put(int id, Uint8List record) async {
    _db.execute(
      'INSERT INTO signed_pre_key (id, record) VALUES (?, ?) '
      'ON CONFLICT(id) DO UPDATE SET record = excluded.record',
      [id, record],
    );
  }

  Future<bool> contains(int id) async {
    final rows = _db.select('SELECT 1 FROM signed_pre_key WHERE id = ?', [id]);
    return rows.isNotEmpty;
  }

  Future<void> remove(int id) async {
    _db.execute('DELETE FROM signed_pre_key WHERE id = ?', [id]);
  }
}

class SessionDao {
  SessionDao(this._db);
  final Database _db;

  Future<Uint8List?> get(String name, int deviceId) async {
    final rows = _db.select(
      'SELECT record FROM session WHERE name = ? AND device_id = ?',
      [name, deviceId],
    );
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  Future<List<int>> deviceIdsFor(String name) async {
    final rows = _db.select('SELECT device_id FROM session WHERE name = ?', [name]);
    return rows.map((r) => r['device_id'] as int).toList();
  }

  Future<void> put(String name, int deviceId, Uint8List record) async {
    _db.execute(
      'INSERT INTO session (name, device_id, record) VALUES (?, ?, ?) '
      'ON CONFLICT(name, device_id) DO UPDATE SET record = excluded.record',
      [name, deviceId, record],
    );
  }

  Future<bool> contains(String name, int deviceId) async {
    final rows = _db.select(
      'SELECT 1 FROM session WHERE name = ? AND device_id = ?',
      [name, deviceId],
    );
    return rows.isNotEmpty;
  }

  Future<void> remove(String name, int deviceId) async {
    _db.execute('DELETE FROM session WHERE name = ? AND device_id = ?', [name, deviceId]);
  }

  Future<void> removeAllFor(String name) async {
    _db.execute('DELETE FROM session WHERE name = ?', [name]);
  }
}

class SenderKeyDao {
  SenderKeyDao(this._db);
  final Database _db;

  Future<Uint8List?> get(String groupId, String sender, int deviceId) async {
    final rows = _db.select(
      'SELECT record FROM sender_key WHERE group_id = ? AND sender = ? AND device_id = ?',
      [groupId, sender, deviceId],
    );
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  Future<void> put(String groupId, String sender, int deviceId, Uint8List record) async {
    _db.execute(
      'INSERT INTO sender_key (group_id, sender, device_id, record) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(group_id, sender, device_id) DO UPDATE SET record = excluded.record',
      [groupId, sender, deviceId, record],
    );
  }

  Future<void> removeAllForGroup(String groupId) async {
    _db.execute('DELETE FROM sender_key WHERE group_id = ?', [groupId]);
  }
}

class ChatDao {
  ChatDao(this._db);
  final Database _db;

  Future<void> insert({
    required String chatId,
    required String chatType,
    required String displayName,
    required int defaultTtlSec,
    String? peerName,
    int? peerDeviceId,
  }) async {
    _db.execute(
      'INSERT INTO chat '
      '(chat_id, chat_type, display_name, default_ttl_sec, created_at, peer_name, peer_device_id) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        chatId,
        chatType,
        displayName,
        defaultTtlSec,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        peerName,
        peerDeviceId,
      ],
    );
  }

  Future<List<Map<String, Object?>>> all({
    String? localNickname,
  }) async {
    return _db.select('''
      SELECT
        c.*,
        (
          SELECT CASE
            WHEN m.is_deleted = 1 THEN 'STELLAR_DELETED_MESSAGE'
            WHEN m.body_plaintext LIKE 'STELLAR_CALL_EVENT_V1:%' THEN 'Call'
            ELSE m.body_plaintext
          END
          FROM message m
          WHERE m.chat_id = c.chat_id
            AND m.expires_at > ?
          ORDER BY m.sent_at DESC, m.rowid DESC
          LIMIT 1
        ) AS last_message_preview,
        (
          SELECT m.sent_at
          FROM message m
          WHERE m.chat_id = c.chat_id
            AND m.expires_at > ?
          ORDER BY m.sent_at DESC, m.rowid DESC
          LIMIT 1
        ) AS last_message_at,
        (
          SELECT COUNT(*)
          FROM message m
          WHERE m.chat_id = c.chat_id
            AND m.expires_at > ?
            AND m.is_deleted = 0
            AND m.read_at IS NULL
            AND (? IS NULL OR LOWER(m.sender_id) != LOWER(?))
        ) AS unread_count,
        (
          SELECT COUNT(*)
          FROM message m
          WHERE m.chat_id = c.chat_id
            AND m.expires_at > ?
            AND m.read_at IS NULL
            AND m.is_deleted = 0
            AND m.is_mention = 1
            AND (? IS NULL OR LOWER(m.sender_id) != LOWER(?))
        ) AS unread_mention_count,
        (
          SELECT COUNT(*)
          FROM message m
          WHERE m.chat_id = c.chat_id
            AND m.expires_at > ?
            AND m.read_at IS NULL
            AND m.is_deleted = 0
            AND m.is_reply_to_me = 1
            AND (? IS NULL OR LOWER(m.sender_id) != LOWER(?))
        ) AS unread_reply_count
      FROM chat c
      WHERE COALESCE(c.is_hidden, 0) = 0
      ORDER BY (c.pinned_at IS NULL) ASC, c.pinned_at ASC, COALESCE(last_message_at, c.created_at) DESC
    ''', [
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      localNickname,
      localNickname,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      localNickname,
      localNickname,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      localNickname,
      localNickname,
    ]);
  }

  Future<String?> directIdForDevice(String peer, int device) async {
    // Common case: no preview, history or unread counts. For old duplicate
    // chats preserve the original pinned/recency selection.
    final rows = _db.select(
      "SELECT chat_id FROM chat WHERE chat_type = 'direct' "
      "AND peer_name = ? AND peer_device_id = ? "
      "AND COALESCE(is_hidden, 0) = 0 LIMIT 2",
      [peer, device],
    );
    if (rows.length < 2) {
      return rows.isEmpty ? null : rows.first['chat_id'] as String;
    }
    final matches = await all();
    return matches.firstWhere((row) =>
        row['chat_type'] == 'direct' &&
        row['peer_name'] == peer &&
        row['peer_device_id'] == device)['chat_id'] as String;
  }

  Future<Map<String, Object?>?> directByPeer(String peerName) async {
    final normalizedPeer = peerName.trim().toLowerCase();
    if (normalizedPeer.isEmpty) return null;

    final rows = _db.select(
      "SELECT * FROM chat "
      "WHERE chat_type = 'direct' AND lower(trim(peer_name)) = ? "
      "ORDER BY created_at DESC LIMIT 1",
      [normalizedPeer],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<Map<String, Object?>?> byId(String chatId) async {
    final rows = _db.select(
      'SELECT * FROM chat WHERE chat_id = ? LIMIT 1',
      [chatId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> addGroupMember(String groupId, String nickname, {String role = 'member'}) async {
    _db.execute(
      'INSERT OR REPLACE INTO group_member (group_id, nickname, role, joined_at) VALUES (?, ?, ?, ?)',
      [groupId, nickname, role, DateTime.now().millisecondsSinceEpoch ~/ 1000],
    );
  }

  Future<List<Map<String, Object?>>> groupMembers(String groupId) async {
    return _db.select(
      'SELECT * FROM group_member WHERE group_id = ? ORDER BY joined_at',
      [groupId],
    );
  }

  Future<void> removeGroupMember(String groupId, String nickname) async {
    _db.execute(
      'DELETE FROM group_member WHERE group_id = ? AND nickname = ?',
      [groupId, nickname],
    );
  }

  Future<void> setGroupMemberRole(
    String groupId,
    String nickname,
    String role,
  ) async {
    if (!const {'owner', 'admin', 'member'}.contains(role)) {
      throw ArgumentError.value(role, 'role', 'Unsupported group role');
    }
    _db.execute(
      'UPDATE group_member SET role = ? '
      'WHERE group_id = ? AND lower(nickname) = lower(?)',
      [role, groupId, nickname.trim()],
    );
  }

  Future<Map<String, Object?>> groupPolicy(String groupId) async {
    final rows = _db.select(
      'SELECT * FROM group_policy WHERE group_id = ? LIMIT 1',
      [groupId],
    );
    return rows.isEmpty
        ? <String, Object?>{
            'group_id': groupId,
            'members_can_send': 1,
            'members_can_send_media': 1,
            'slow_mode_seconds': 0,
            'updated_by': '',
          }
        : Map<String, Object?>.from(rows.first);
  }

  Future<void> setGroupPolicy({
    required String groupId,
    required bool membersCanSend,
    required bool membersCanSendMedia,
    required int slowModeSeconds,
    required String updatedBy,
  }) async {
    if (slowModeSeconds < 0 || slowModeSeconds > 3600) {
      throw ArgumentError.value(slowModeSeconds, 'slowModeSeconds');
    }
    _db.execute(
      'INSERT INTO group_policy '
      '(group_id, members_can_send, members_can_send_media, slow_mode_seconds, updated_by) '
      'VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(group_id) DO UPDATE SET '
      'members_can_send = excluded.members_can_send, '
      'members_can_send_media = excluded.members_can_send_media, '
      'slow_mode_seconds = excluded.slow_mode_seconds, '
      'updated_by = excluded.updated_by',
      [
        groupId,
        membersCanSend ? 1 : 0,
        membersCanSendMedia ? 1 : 0,
        slowModeSeconds,
        updatedBy,
      ],
    );
  }

  Future<Map<String, Object?>?> groupMembershipState(String groupId) async {
    final rows = _db.select(
      'SELECT * FROM group_membership_state WHERE group_id = ? LIMIT 1',
      [groupId],
    );
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  /// Replaces the authoritative roster and membership epoch atomically.
  /// Existing join timestamps are preserved for members that remain.
  Future<void> saveGroupRoster({
    required String groupId,
    required String ownerNickname,
    required int membershipEpoch,
    required List<String> members,
    bool active = true,
    int? localKeyEpoch,
  }) async {
    if (membershipEpoch < 1 || ownerNickname.trim().isEmpty) {
      throw ArgumentError('Invalid group membership state');
    }
    final currentState = await groupMembershipState(groupId);
    final effectiveLocalKeyEpoch =
        localKeyEpoch ?? (currentState?['local_key_epoch'] as int? ?? 0);
    final currentMembers = await groupMembers(groupId);
    final oldByNickname = <String, Map<String, Object?>>{
      for (final row in currentMembers)
        (row['nickname'] as String).trim().toLowerCase(): row,
    };
    final normalizedMembers = <String, String>{};
    for (final nickname in members) {
      final value = nickname.trim();
      if (value.isNotEmpty) {
        normalizedMembers.putIfAbsent(value.toLowerCase(), () => value);
      }
    }
    final ownerKey = ownerNickname.trim().toLowerCase();
    if (!normalizedMembers.containsKey(ownerKey)) {
      throw ArgumentError('Group owner must be a member');
    }

    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute('DELETE FROM group_member WHERE group_id = ?', [groupId]);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final entry in normalizedMembers.entries) {
        final old = oldByNickname[entry.key];
        _db.execute(
          'INSERT INTO group_member (group_id, nickname, role, joined_at) '
          'VALUES (?, ?, ?, ?)',
          [
            groupId,
            entry.value,
            entry.key == ownerKey
                ? 'owner'
                : ((old?['role'] as String?) == 'admin'
                    ? 'admin'
                    : 'member'),
            old?['joined_at'] as int? ?? now,
          ],
        );
      }
      _db.execute(
        'INSERT INTO group_membership_state '
        '(group_id, owner_nickname, membership_epoch, local_key_epoch, active) '
        'VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(group_id) DO UPDATE SET '
        'owner_nickname = excluded.owner_nickname, '
        'membership_epoch = excluded.membership_epoch, '
        'local_key_epoch = excluded.local_key_epoch, '
        'active = excluded.active',
        [
          groupId,
          ownerNickname.trim(),
          membershipEpoch,
          effectiveLocalKeyEpoch,
          active ? 1 : 0,
        ],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> setGroupLocalKeyEpoch(String groupId, int epoch) async {
    _db.execute(
      'UPDATE group_membership_state SET local_key_epoch = ? WHERE group_id = ?',
      [epoch, groupId],
    );
  }

  Future<bool> isGroupMember(String groupId, String nickname) async {
    final rows = _db.select(
      'SELECT 1 FROM group_member WHERE group_id = ? AND lower(nickname) = ? LIMIT 1',
      [groupId, nickname.trim().toLowerCase()],
    );
    return rows.isNotEmpty;
  }

  Future<void> updateDefaultTtl(String chatId, int ttlSec) async {
    _db.execute('UPDATE chat SET default_ttl_sec = ? WHERE chat_id = ?', [ttlSec, chatId]);
  }

  Future<void> setHidden(String chatId, bool hidden) async {
    _db.execute(
      'UPDATE chat SET is_hidden = ? WHERE chat_id = ?',
      [hidden ? 1 : 0, chatId],
    );
  }

  Future<void> setPinned(String chatId, bool pinned) async {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final row = _db.select('SELECT pinned_at FROM chat WHERE chat_id = ?', [chatId]);
      if (row.isEmpty) throw StateError('Chat not found');
      if (pinned && row.first['pinned_at'] == null) {
        final count = _db.select('SELECT COUNT(*) AS n FROM chat WHERE pinned_at IS NOT NULL').first['n'] as int;
        if (count >= 5) throw StateError('Maximum 5 pinned chats');
      }
      _db.execute('UPDATE chat SET pinned_at = ? WHERE chat_id = ?',
        [pinned ? (row.first['pinned_at'] ?? DateTime.now().microsecondsSinceEpoch) : null, chatId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Clears a conversation locally. Groups retain roster and Sender Key state so
  /// new messages can recreate the row in the chat list without re-inviting.
  Future<List<Map<String, Object?>>> deleteLocalChat(String chatId) async {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final chat = _db.select('SELECT chat_type FROM chat WHERE chat_id = ?', [chatId]);
      if (chat.isEmpty) {
        throw StateError('Chat not found');
      }
      final pending = _db.select('''
        SELECT 1 FROM transport_outbox
        WHERE message_id IN (SELECT message_id FROM message WHERE chat_id = ?)
        LIMIT 1
      ''', [chatId]);
      if (pending.isNotEmpty) throw StateError('Wait for pending messages to finish sending');
      final media = _db.select('''
        SELECT blob_id, file_path FROM media_blob
        WHERE message_id IN (SELECT message_id FROM message WHERE chat_id = ?)
      ''', [chatId]).map((row) => Map<String, Object?>.from(row)).toList();
      if (chat.first['chat_type'] == 'group') {
        _db.execute('DELETE FROM message WHERE chat_id = ?', [chatId]);
        _db.execute('UPDATE chat SET is_hidden = 1 WHERE chat_id = ?', [chatId]);
      } else {
        _db.execute('DELETE FROM chat WHERE chat_id = ?', [chatId]);
      }
      _db.execute('COMMIT');
      return media;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<List<Map<String, Object?>>> deleteLocalDirectChat(String chatId) =>
      deleteLocalChat(chatId);

  Future<void> delete(String chatId) async {
    // ON DELETE CASCADE removes messages/reactions/media rows too.
    _db.execute('DELETE FROM chat WHERE chat_id = ?', [chatId]);
  }
}

class MessageDao {
  MessageDao(this._db);
  final Database _db;
  static const neverExpiresAt = 253402300799;

  String? activeReplyId(String chatId, String? target) {
    if (target == null || target.isEmpty) return null;
    final rows = _db.select(
      'SELECT 1 FROM message WHERE message_id = ? AND chat_id = ? '
      'AND is_deleted = 0 AND expires_at > ?',
      [target, chatId, DateTime.now().millisecondsSinceEpoch ~/ 1000],
    );
    return rows.isEmpty ? null : target;
  }

  // Both checks run inside the INSERT. An expiry sweep between creating a
  // draft and writing it cannot leave a dangling foreign key. Only incoming
  // group messages can defer an unknown reference for later reconciliation.
  static const _replyValues = '''
    (SELECT message_id FROM message WHERE message_id = ? AND chat_id = ?
      AND is_deleted = 0 AND expires_at > ?),
    CASE WHEN NOT EXISTS (SELECT 1 FROM message WHERE message_id = ?)
      THEN ? END
  ''';

  Future<void> insert({
    required String messageId,
    required String chatId,
    required String senderId,
    required String plaintext,
    required int ttlSeconds,
    String? replyToId,
    bool deferMissingReply = false,
    Uint8List? deliveryToken,
    String attachmentViewMode = 'normal',
    int attachmentViewSeconds = 0,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _db.execute(
      'INSERT INTO message '
      '(message_id, chat_id, sender_id, body_plaintext, sent_at, expires_at, '
      'reply_to_id, pending_reply_to_id, status, delivery_token, '
      'attachment_view_mode, attachment_view_seconds) '
      'VALUES (?, ?, ?, ?, ?, ?, $_replyValues, ?, ?, ?, ?)',
      [
        messageId,
        chatId,
        senderId,
        plaintext,
        now,
        ttlSeconds <= 0 ? neverExpiresAt : now + ttlSeconds,
        replyToId, chatId, now, replyToId,
        deferMissingReply && replyToId != messageId ? replyToId : null,
        'sending',
        deliveryToken,
        attachmentViewMode,
        attachmentViewSeconds,
      ],
    );
  }

  /// Inserts a message copied from an authenticated group-history response.
  /// The original send and expiry timestamps are kept so sync never extends TTL.
  Future<bool> insertHistoryMessage({
    required String messageId,
    required String chatId,
    required String senderId,
    required String plaintext,
    required int sentAt,
    required int expiresAt,
    String? replyToId,
    int? editedAt,
    int editRevision = 0,
    bool isDeleted = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expiresAt <= now) return false;
    _db.execute(
      'INSERT OR IGNORE INTO message '
      '(message_id, chat_id, sender_id, body_plaintext, sent_at, expires_at, '
      'reply_to_id, pending_reply_to_id, status, read_at, delivery_token, '
      'attachment_view_mode, attachment_view_seconds, edited_at, edit_revision, is_deleted) '
      'VALUES (?, ?, ?, ?, ?, ?, $_replyValues, ?, ?, NULL, ?, 0, ?, ?, ?)',
      [
        messageId,
        chatId,
        senderId,
        plaintext,
        sentAt,
        expiresAt,
        replyToId, chatId, now, replyToId,
        isDeleted || replyToId == messageId ? null : replyToId,
        'read',
        now,
        'normal',
        editedAt,
        editRevision,
        isDeleted ? 1 : 0,
      ],
    );
    return _db.updatedRows == 1;
  }

  /// Atomically starts an attachment viewing session. A view-once item can
  /// be opened only once on this device. Timed items remain reopenable until
  /// their first-open deadline (or the original message TTL, if earlier).
  Future<bool> beginAttachmentView(String messageId) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _db.execute('BEGIN IMMEDIATE');
    try {
      final rows = _db.select(
        'SELECT attachment_view_mode, attachment_view_seconds, '
        'attachment_view_opened_at, expires_at FROM message WHERE message_id = ?',
        [messageId],
      );
      if (rows.isEmpty) {
        _db.execute('ROLLBACK');
        return false;
      }
      final row = rows.first;
      final mode = row['attachment_view_mode'] as String? ?? 'normal';
      final expiresAt = row['expires_at'] as int;
      final openedAt = row['attachment_view_opened_at'] as int?;
      if (mode == 'normal' || expiresAt <= now) {
        _db.execute('ROLLBACK');
        return false;
      }
      if (mode == 'view_once' && openedAt != null) {
        _db.execute('ROLLBACK');
        return false;
      }
      if (mode == 'timed' && openedAt == null) {
        final seconds = row['attachment_view_seconds'] as int? ?? 0;
        if (!const {10, 30, 60}.contains(seconds)) {
          _db.execute('ROLLBACK');
          return false;
        }
        final deadline = (now + seconds < expiresAt) ? now + seconds : expiresAt;
        _db.execute(
          'UPDATE message SET attachment_view_opened_at = ?, expires_at = ? '
          'WHERE message_id = ?',
          [now, deadline, messageId],
        );
      } else if (mode == 'view_once') {
        _db.execute(
          'UPDATE message SET attachment_view_opened_at = ? WHERE message_id = ?',
          [now, messageId],
        );
      }
      _db.execute('COMMIT');
      return true;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> consumeViewOnce(String messageId) async {
    _db.execute(
      "UPDATE message SET expires_at = 0 WHERE message_id = ? "
      "AND attachment_view_mode = 'view_once'",
      [messageId],
    );
  }

  Future<void> expireInterruptedViewOnce() async {
    _db.execute('BEGIN IMMEDIATE');
    try {
    _db.execute(
      "UPDATE message SET expires_at = 0 WHERE attachment_view_mode = 'view_once' "
      'AND attachment_view_opened_at IS NOT NULL',
    );
    _db.execute(
      "UPDATE media_blob SET expires_at = 0 WHERE message_id IN ("
      "SELECT message_id FROM message WHERE attachment_view_mode = 'view_once' "
      'AND attachment_view_opened_at IS NOT NULL)',
    );
    _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> setMessageFlags({
    required String messageId,
    required bool isMention,
    required bool isReplyToMe,
  }) async {
    _db.execute(
      'UPDATE message SET is_mention = ?, is_reply_to_me = ? WHERE message_id = ?',
      [isMention ? 1 : 0, isReplyToMe ? 1 : 0, messageId],
    );
  }

  Future<Map<String, Object?>?> byId(String messageId) async {
    final rows = _db.select(
      'SELECT * FROM message WHERE message_id = ? LIMIT 1',
      [messageId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  // Revalidate a mounted page without reloading bodies or attachments.
  Future<Map<String, (int, String?)>> visibleRevisions(
    String chatId, Iterable<String> ids,
  ) async {
    final keys = ids.toList(growable: false);
    final revisions = <String, (int, String?)>{};
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (var start = 0; start < keys.length; start += 400) {
      final batch = keys.sublist(start, (start + 400).clamp(0, keys.length));
      final placeholders = List.filled(batch.length, '?').join(',');
      final rows = _db.select(
        'SELECT message_id, edit_revision, reply_to_id FROM message '
        'WHERE chat_id = ? AND expires_at > ? AND is_deleted = 0 '
        'AND message_id IN ($placeholders)',
        [chatId, now, ...batch],
      );
      for (final row in rows) {
        revisions[row['message_id'] as String] =
            (row['edit_revision'] as int, row['reply_to_id'] as String?);
      }
    }
    return revisions;
  }

  bool canSendReadReceipt(String messageId) => _db.select(
    'SELECT 1 FROM message WHERE message_id = ? AND is_deleted = 0 '
    'AND expires_at > ? AND read_at IS NOT NULL',
    [messageId, DateTime.now().millisecondsSinceEpoch ~/ 1000],
  ).isNotEmpty;

  Future<Map<String, Object?>?> displayRow(String chatId, String messageId) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final rows = _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (
               SELECT blob_id
               FROM media_blob mb
               WHERE mb.message_id = m.message_id
               LIMIT 1
             ) AS media_blob_id,
             (
               SELECT mime_type
               FROM media_blob mb
               WHERE mb.message_id = m.message_id
               LIMIT 1
             ) AS media_mime_type,
             EXISTS(
               SELECT 1 FROM pinned_message pm
               WHERE pm.chat_id = m.chat_id AND pm.message_id = m.message_id
             ) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.message_id = ? AND m.expires_at > ?
      LIMIT 1
      ''',
      [chatId, messageId, now],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> forChat(String chatId) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (
               SELECT blob_id
               FROM media_blob mb
               WHERE mb.message_id = m.message_id
               LIMIT 1
             ) AS media_blob_id,
             (
               SELECT mime_type
               FROM media_blob mb
               WHERE mb.message_id = m.message_id
               LIMIT 1
             ) AS media_mime_type,
             EXISTS(
               SELECT 1 FROM pinned_message pm
               WHERE pm.chat_id = m.chat_id AND pm.message_id = m.message_id
             ) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.expires_at > ?
      ORDER BY m.sent_at ASC, m.rowid ASC
      ''',
      [chatId, now],
    );
  }

  Future<List<Map<String, Object?>>> recentForChat(
    String chatId, {
    int limit = 60,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final rows = _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (SELECT blob_id FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_blob_id,
             (SELECT mime_type FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_mime_type,
             EXISTS(SELECT 1 FROM pinned_message pm
               WHERE pm.chat_id = m.chat_id AND pm.message_id = m.message_id) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.expires_at > ?
      ORDER BY m.sent_at DESC, m.rowid DESC
      LIMIT ?
      ''',
      [chatId, now, limit.clamp(1, 200)],
    );
    return rows.reversed.toList(growable: false);
  }

  Future<List<Map<String, Object?>>> olderForChat(
    String chatId, {
    required int beforeSentAt,
    required String beforeMessageId,
    int? beforeLocalSequence,
    int limit = 60,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final rows = _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (SELECT blob_id FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_blob_id,
             (SELECT mime_type FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_mime_type,
             EXISTS(SELECT 1 FROM pinned_message pm
               WHERE pm.chat_id = m.chat_id AND pm.message_id = m.message_id) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.expires_at > ?
        AND (m.sent_at, m.rowid) < (?, COALESCE(?,
          (SELECT rowid FROM message WHERE message_id = ? AND chat_id = ?), 0))
      ORDER BY m.sent_at DESC, m.rowid DESC
      LIMIT ?
      ''',
      [
        chatId,
        now,
        beforeSentAt,
        beforeLocalSequence,
        beforeMessageId,
        chatId,
        limit.clamp(1, 200),
      ],
    );
    return rows.reversed.toList(growable: false);
  }

  Future<int?> lastMessageSentAt(String chatId, String senderId) async {
    final rows = _db.select(
      'SELECT MAX(sent_at) AS sent_at FROM message '
      'WHERE chat_id = ? AND lower(sender_id) = lower(?)',
      [chatId, senderId],
    );
    return rows.isEmpty ? null : rows.first['sent_at'] as int?;
  }

  Future<List<String>> sendersInChat(String chatId) async {
    final rows = _db.select(
      'SELECT DISTINCT sender_id FROM message '
      'WHERE chat_id = ? AND trim(sender_id) != \'\' '
      'ORDER BY lower(sender_id)',
      [chatId],
    );
    return rows
        .map((row) => row['sender_id'] as String)
        .toList(growable: false);
  }

  Future<List<Map<String, Object?>>> searchChat(
    String chatId,
    String query, {
    String? senderNickname,
    int limit = 200,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final rows = _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (SELECT blob_id FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_blob_id,
             (SELECT mime_type FROM media_blob mb
               WHERE mb.message_id = m.message_id LIMIT 1) AS media_mime_type,
             EXISTS(SELECT 1 FROM pinned_message pm
               WHERE pm.chat_id = m.chat_id AND pm.message_id = m.message_id) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.expires_at > ? AND m.is_deleted = 0
        AND (? = '' OR instr(stellar_lower(m.body_plaintext), ?) > 0)
        AND (? IS NULL OR lower(m.sender_id) = lower(?))
      ORDER BY m.sent_at DESC, m.rowid DESC
      LIMIT ?
      ''',
      [chatId, now, query, query.toLowerCase(), senderNickname, senderNickname, limit.clamp(1, 500)],
    );
    return rows.reversed.toList(growable: false);
  }

  Future<List<Map<String, Object?>>> expired() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _db.select('SELECT message_id FROM message WHERE expires_at <= ?', [now]);
  }

  // The uploader skips deleted messages, but an offline client might not
  // flush for a long time. Retire matching unsent payloads in the same
  // transaction. Keep independent controls and committed relay receipts.
  void _retirePendingPayloads(String messageId) {
    _db.execute('''
      DELETE FROM transport_outbox WHERE message_id = ? AND state = 'pending'
        AND transport_type IN ('message', 'message_receipt')
    ''', [messageId]);
  }

  /// Secure erase: overwrite the plaintext column with random garbage before
  /// the row delete, so freed SQLite pages don't retain recoverable content
  /// (belt-and-suspenders alongside PRAGMA secure_delete).
  Future<void> secureDelete(String messageId) async {
    final garbage = _randomGarbage(128);
    _db.execute('BEGIN IMMEDIATE');
    try {
      // Existing databases have a self-reference without ON DELETE SET NULL.
      // Keep each reply and its own expiry, even if its parent expires first.
      _retirePendingPayloads(messageId);
      _db.execute(
        'UPDATE message SET reply_to_id = NULL WHERE reply_to_id = ?',
        [messageId],
      );
      _db.execute(
        'UPDATE message SET body_plaintext = ? WHERE message_id = ?',
        [garbage, messageId],
      );
      _db.execute('DELETE FROM message WHERE message_id = ?', [messageId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> updateEditedMessage({
    required String messageId,
    required String plaintext,
    required int revision,
  }) async {
    _db.execute(
      'UPDATE message SET body_plaintext = ?, edited_at = ?, edit_revision = ? '
      'WHERE message_id = ? AND is_deleted = 0 AND edit_revision < ?',
      [
        plaintext,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        revision,
        messageId,
        revision,
      ],
    );
  }

  Future<void> markDeletedForEveryone(String messageId) async {
    final garbage = _randomGarbage(128);
    _db.execute('BEGIN IMMEDIATE');
    try {
      _retirePendingPayloads(messageId);
      _db.execute(
        'UPDATE message SET body_plaintext = ?, is_deleted = 1, pending_reply_to_id = NULL '
        'WHERE message_id = ?',
        [garbage, messageId],
      );
      _db.execute('DELETE FROM reaction WHERE message_id = ?', [messageId]);
      _db.execute('DELETE FROM pinned_message WHERE message_id = ?', [messageId]);
      _db.execute(
        'UPDATE message SET body_plaintext = ? WHERE message_id = ?',
        ['', messageId],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<List<Map<String, Object?>>> searchInChat({
    required String chatId,
    required String query,
  }) async {
    final term = query.trim();
    if (term.isEmpty) return const [];
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _db.select(
      '''
      SELECT m.*, m.rowid AS local_sequence,
             (SELECT blob_id FROM media_blob mb
              WHERE mb.message_id = m.message_id LIMIT 1) AS media_blob_id,
             (SELECT mime_type FROM media_blob mb
              WHERE mb.message_id = m.message_id LIMIT 1) AS media_mime_type,
             EXISTS(SELECT 1 FROM pinned_message pm
                    WHERE pm.chat_id = m.chat_id
                      AND pm.message_id = m.message_id) AS is_pinned
      FROM message m
      WHERE m.chat_id = ? AND m.expires_at > ?
        AND m.is_deleted = 0
        AND instr(stellar_lower(m.body_plaintext), ?) > 0
      ORDER BY m.sent_at DESC, m.rowid DESC
      LIMIT 100
      ''',
      [chatId, now, term.toLowerCase()],
    );
  }

  Future<void> setMessagePinned({
    required String chatId,
    required String messageId,
    required String pinnedBy,
    required bool pinned,
  }) async {
    _db.execute('BEGIN IMMEDIATE');
    try {
      if (pinned) {
        final target = _db.select(
          'SELECT is_deleted, expires_at FROM message '
          'WHERE message_id = ? AND chat_id = ?',
          [messageId, chatId],
        );
        if (target.isEmpty ||
            (target.first['is_deleted'] as int? ?? 0) == 1 ||
            (target.first['expires_at'] as int) <=
                DateTime.now().millisecondsSinceEpoch ~/ 1000) {
          throw StateError('Cannot pin an expired or deleted message');
        }
        final existing = _db.select(
          'SELECT 1 FROM pinned_message WHERE chat_id = ? AND message_id = ?',
          [chatId, messageId],
        );
        final count = _db.select(
          'SELECT COUNT(*) AS n FROM pinned_message pm '
          'JOIN message m ON m.message_id = pm.message_id AND m.chat_id = pm.chat_id '
          'WHERE pm.chat_id = ? AND m.is_deleted = 0 AND m.expires_at > ?',
          [chatId, DateTime.now().millisecondsSinceEpoch ~/ 1000],
        ).first['n'] as int;
        if (existing.isEmpty && count >= 5) {
          throw StateError('Maximum 5 pinned messages per chat');
        }
        _db.execute(
          'INSERT OR REPLACE INTO pinned_message '
          '(chat_id, message_id, pinned_by, pinned_at) VALUES (?, ?, ?, ?)',
          [
            chatId,
            messageId,
            pinnedBy,
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ],
        );
      } else {
        _db.execute(
          'DELETE FROM pinned_message WHERE chat_id = ? AND message_id = ?',
          [chatId, messageId],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> updateStatus(String messageId, String status) async {
    _db.execute('UPDATE message SET status = ? WHERE message_id = ?', [status, messageId]);
  }

  /// Mark transport submission without downgrading an acknowledged message.
  Future<void> markSent(String messageId) async {
    _db.execute(
      "UPDATE message SET status = 'sent' "
      "WHERE message_id = ? AND status IN ('sending', 'sent')",
      [messageId],
    );
  }

  Future<void> markDelivered(String messageId) async {
    _db.execute(
      "UPDATE message SET status = 'delivered', "
      "delivered_at = COALESCE(delivered_at, ?) "
      "WHERE message_id = ? "
      "AND status IN ('sending', 'sent', 'delivered', 'keyChanged')",
      [DateTime.now().millisecondsSinceEpoch ~/ 1000, messageId],
    );
  }

  Future<bool> markDeliveredByToken(Uint8List deliveryToken) async {
    final rows = _db.select(
      'SELECT message_id FROM message WHERE delivery_token = ? LIMIT 1',
      [deliveryToken],
    );

    if (rows.isEmpty) {
      return false;
    }

    await markDelivered(rows.first['message_id'] as String);
    return true;
  }

  Future<void> trackRecipients(
    String messageId,
    List<String> recipients,
  ) async {
    final seen = <String>{};
    for (final recipient in recipients) {
      final name = recipient.trim();
      if (name.isEmpty || !seen.add(name.toLowerCase())) continue;
      _db.execute(
        'INSERT OR IGNORE INTO message_recipient_status '
        '(message_id, recipient_nickname) VALUES (?, ?)',
        [messageId, name],
      );
    }
  }

  Future<bool> _recordRecipientReceipt(
    Uint8List deliveryToken,
    String authenticatedNickname, {
    required bool isRead,
  }) async {
    final nickname = authenticatedNickname.trim();
    if (nickname.isEmpty) return false;

    final messages = _db.select(
      'SELECT message_id FROM message WHERE delivery_token = ? LIMIT 1',
      [deliveryToken],
    );
    if (messages.isEmpty) return false;

    final messageId = messages.first['message_id'] as String;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // A receipt is accepted only for a recipient recorded when sending.
    final recipientRows = _db.select(
      'SELECT recipient_nickname FROM message_recipient_status '
      'WHERE message_id = ? AND LOWER(recipient_nickname) = LOWER(?) LIMIT 1',
      [messageId, nickname],
    );
    if (recipientRows.isEmpty) return false;

    if (isRead) {
      _db.execute(
        'UPDATE message_recipient_status '
        'SET delivered_at = COALESCE(delivered_at, ?), '
        'read_at = COALESCE(read_at, ?) '
        'WHERE message_id = ? AND LOWER(recipient_nickname) = LOWER(?)',
        [now, now, messageId, nickname],
      );
    } else {
      _db.execute(
        'UPDATE message_recipient_status '
        'SET delivered_at = COALESCE(delivered_at, ?) '
        'WHERE message_id = ? AND LOWER(recipient_nickname) = LOWER(?)',
        [now, messageId, nickname],
      );
    }

    final counts = _db.select(
      'SELECT COUNT(*) AS total, '
      'SUM(CASE WHEN delivered_at IS NOT NULL THEN 1 ELSE 0 END) AS delivered, '
      'SUM(CASE WHEN read_at IS NOT NULL THEN 1 ELSE 0 END) AS unread '
      'FROM message_recipient_status WHERE message_id = ?',
      [messageId],
    ).first;

    final total = counts['total'] as int? ?? 0;
    final delivered = counts['delivered'] as int? ?? 0;
    final unread = counts['unread'] as int? ?? 0;

    if (total > 0 && unread == total) {
      _db.execute(
        "UPDATE message SET status = 'read', "
        'delivered_at = COALESCE(delivered_at, ?), '
        'read_at = COALESCE(read_at, ?) WHERE message_id = ?',
        [now, now, messageId],
      );
    } else if (total > 0 && delivered == total) {
      _db.execute(
        "UPDATE message SET status = 'delivered', "
        'delivered_at = COALESCE(delivered_at, ?) '
        "WHERE message_id = ? AND status IN ('sending', 'sent', 'delivered', 'keyChanged')",
        [now, messageId],
      );
    }
    return true;
  }

  Future<bool> markRecipientDeliveredByToken(
    Uint8List deliveryToken,
    String authenticatedNickname,
  ) {
    return _recordRecipientReceipt(
      deliveryToken,
      authenticatedNickname,
      isRead: false,
    );
  }

  Future<bool> markRecipientReadByToken(
    Uint8List deliveryToken,
    String authenticatedNickname,
  ) {
    return _recordRecipientReceipt(
      deliveryToken,
      authenticatedNickname,
      isRead: true,
    );
  }

  // Foreground and headless Flutter engines open separate connections to
  // the same SQLCipher database. Reserve a token atomically before decrypt.
  static void createDeliveryClaims(Database db) {
    db.execute('''CREATE TABLE IF NOT EXISTS delivery_claim (
      token BLOB PRIMARY KEY, owner TEXT NOT NULL, expires INTEGER NOT NULL
    )''');
    db.execute('DELETE FROM delivery_claim WHERE expires <= ?',
        [DateTime.now().millisecondsSinceEpoch]);
  }

  Future<void> processDeliveryOnce(
    Uint8List token,
    Future<void> Function() apply, {
    bool deferForForeground = false,
  }) async {
    final owner = _db.select('SELECT hex(randomblob(16)) AS id').single['id'] as String;
    final timer = Stopwatch()..start();
    while (true) {
      final now = DateTime.now().millisecondsSinceEpoch;
      _db.execute('''
        INSERT INTO delivery_claim(token, owner, expires)
        SELECT ?, ?, ? WHERE NOT EXISTS
          (SELECT 1 FROM processed_envelope WHERE delivery_token = ?)
        ON CONFLICT(token) DO UPDATE SET owner=excluded.owner, expires=excluded.expires
        WHERE delivery_claim.expires <= ?
      ''', [token, owner, now + 60000, token, now]);
      if (_db.select('SELECT changes() AS n').single['n'] == 1) break;
      if (await isProcessedEnvelope(token)) return;
      if (timer.elapsedMilliseconds >= 3000) {
        throw StateError('Delivery is still being processed by another engine');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    try {
      await apply();
      if (!deferForForeground && !await isProcessedEnvelope(token)) {
        throw StateError('Delivery not committed');
      }
    } finally {
      _db.execute('DELETE FROM delivery_claim WHERE token=? AND owner=?', [token, owner]);
    }
  }

  Future<bool> isProcessedEnvelope(Uint8List deliveryToken) async {
    final rows = _db.select(
      'SELECT 1 FROM processed_envelope '
      'WHERE delivery_token = ? LIMIT 1',
      [deliveryToken],
    );
    return rows.isNotEmpty;
  }

  Future<void> markEnvelopeProcessed(Uint8List deliveryToken) async {
    _db.execute(
      'INSERT OR IGNORE INTO processed_envelope '
      '(delivery_token, processed_at) VALUES (?, ?)',
      [
        deliveryToken,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ],
    );
  }

  Future<void> purgeProcessedEnvelopes({
    int maxAgeSeconds = 7 * 24 * 60 * 60,
  }) async {
    final cutoff =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 -
        maxAgeSeconds;

    _db.execute(
      'DELETE FROM processed_envelope WHERE processed_at < ?',
      [cutoff],
    );
  }

  Future<void> markRead(String messageId) async {
    _db.execute(
      'UPDATE message SET status = ?, read_at = ? WHERE message_id = ?',
      ['read', DateTime.now().millisecondsSinceEpoch ~/ 1000, messageId],
    );
  }

  Future<Map<String, Object?>?> markMessageReadAndGetReceipt(
    String messageId,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final rows = _db.select(
      "UPDATE message SET status = 'read', read_at = ? "
      'WHERE message_id = ? AND read_at IS NULL AND is_deleted = 0 '
      'AND expires_at > ? RETURNING message_id, sender_id, delivery_token',
      [now, messageId, now],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> markChatRead({
    required String chatId,
    required String localNickname,
  }) async {
    // Select exactly the rows we changed. A second reader cannot claim them
    // between SELECT and UPDATE. Keep tokenless messages locally read.
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final changed = _db.select(
      '''
      UPDATE message SET status = 'read', read_at = ?
      WHERE chat_id = ? AND read_at IS NULL AND is_deleted = 0
        AND expires_at > ? AND LOWER(sender_id) != LOWER(?)
      RETURNING message_id, sender_id, delivery_token
      ''',
      [now, chatId, now, localNickname],
    );
    return changed.where((row) => row['delivery_token'] != null).toList();
  }

  String _randomGarbage(int length) {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final buf = StringBuffer();
    final rand = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < length; i++) {
      buf.write(chars[(rand + i * 31) % chars.length]);
    }
    return buf.toString();
  }
}

class ReactionDao {
  ReactionDao(this._db);
  final Database _db;

  Future<void> add(String messageId, String senderId, String emoji) async {
    _db.execute(
      'INSERT INTO reaction (message_id, sender_id, emoji) VALUES (?, ?, ?) '
      'ON CONFLICT(message_id, sender_id) DO UPDATE SET emoji = excluded.emoji',
      [messageId, senderId, emoji],
    );
  }

  Future<List<Map<String, Object?>>> forMessage(String messageId) async {
    return _db.select('SELECT * FROM reaction WHERE message_id = ?', [messageId]);
  }

  Future<Map<String, List<Map<String, Object?>>>> forMessages(
    Iterable<String> messageIds,
  ) async {
    final ids = messageIds.toList(growable: false);
    if (ids.isEmpty) return const {};
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = _db.select(
      'SELECT * FROM reaction WHERE message_id IN ($placeholders)',
      ids,
    );
    final grouped = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      final messageId = row['message_id'] as String;
      grouped.putIfAbsent(messageId, () => <Map<String, Object?>>[]).add(row);
    }
    return grouped;
  }
}

class MediaBlobDao {
  MediaBlobDao(this._db);
  final Database _db;

  Future<void> insert({
    required String blobId,
    required String messageId,
    required String mimeType,
    required String filePath,
    required int expiresAt,
  }) async {
    _db.execute(
      'INSERT INTO media_blob (blob_id, message_id, mime_type, file_path, expires_at) '
      'SELECT ?, message_id, ?, ?, MIN(?, expires_at) FROM message '
      'WHERE message_id = ? AND is_deleted = 0',
      [blobId, mimeType, filePath, expiresAt, messageId],
    );
    if (_db.updatedRows != 1) throw StateError('Attachment message unavailable');
  }

  // An earlier Windows build could have queued an alias before shutdown.
  // Check again when draining those orphan jobs after an upgrade.
  List<Map<String, Object?>> pendingCleanup({String? messageId}) {
    final rows = messageId == null
        ? _db.select('SELECT * FROM media_cleanup')
        : _db.select('SELECT * FROM media_cleanup WHERE message_id = ?', [messageId]);
    if (p.style != p.Style.windows) return rows;
    return rows.where((row) =>
        row['message_id'] != '' ||
        _db.select('SELECT 1 FROM media_blob WHERE blob_id = ? OR $_windowsPath LIMIT 1',
            [row['blob_id'], row['file_path']]).isEmpty).toList(growable: false);
  }

  static const _windowsPath = "replace(file_path, char(92), '/') = "
      "replace(?, char(92), '/') COLLATE NOCASE";

  // Older app versions could cascade the metadata before removing the
  // file. Do not enqueue a path or ID still referenced by any message.
  void enqueueIfUnreferenced(String blobId, String filePath) {
    // A legacy path may use forward slashes. Folder enumeration uses
    // backslashes on Windows. Never queue a live attachment under its alias.
    final samePath = p.style == p.Style.windows ? _windowsPath : 'file_path = ?';
    _db.execute('''
      INSERT OR IGNORE INTO media_cleanup (blob_id, message_id, file_path)
      SELECT ?, '', ? WHERE NOT EXISTS (
        SELECT 1 FROM media_blob WHERE blob_id = ? OR $samePath
      )
    ''', [blobId, filePath, blobId, filePath]);
  }

  void finishCleanup(String blobId) {
    _db.execute('DELETE FROM media_cleanup WHERE blob_id = ?', [blobId]);
  }

  Future<Map<String, Object?>?> byId(String blobId) async {
    final rows = _db.select(
      'SELECT * FROM media_blob WHERE blob_id = ? LIMIT 1',
      [blobId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<Map<String, Object?>?> byMessageId(String messageId) async {
    final rows = _db.select(
      'SELECT * FROM media_blob WHERE message_id = ? LIMIT 1',
      [messageId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> expired() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _db.select('SELECT * FROM media_blob WHERE expires_at <= ?', [now]);
  }

  Future<void> delete(String blobId) async {
    _db.execute('DELETE FROM media_blob WHERE blob_id = ?', [blobId]);
  }

  Future<void> setExpiryForMessage(String messageId, int expiresAt) async {
    _db.execute(
      'UPDATE media_blob SET expires_at = ? WHERE message_id = ?',
      [expiresAt, messageId],
    );
  }
}

class ModerationOutboxDao {
  ModerationOutboxDao(this._db);

  final Database _db;

  Future<void> enqueue({
    required String messageId,
    required String direction,
    required String sender,
    required String recipient,
    String? chatId,
    required String contentType,
    required String plaintext,
    String? attachmentMimeType,
    String? attachmentBlobId,
    required int createdAt,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    _db.execute(
      '''
      INSERT INTO moderation_outbox (
        message_id, direction, sender, recipient, chat_id,
        content_type, plaintext, attachment_mime_type,
        attachment_blob_id, created_at, attempt_count,
        next_attempt_at, last_error
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, NULL)
      ON CONFLICT(message_id) DO UPDATE SET
        direction = excluded.direction,
        sender = excluded.sender,
        recipient = excluded.recipient,
        chat_id = excluded.chat_id,
        content_type = excluded.content_type,
        plaintext = excluded.plaintext,
        attachment_mime_type = excluded.attachment_mime_type,
        attachment_blob_id = excluded.attachment_blob_id,
        created_at = excluded.created_at
      ''',
      [
        messageId,
        direction,
        sender,
        recipient,
        chatId,
        contentType,
        plaintext,
        attachmentMimeType,
        attachmentBlobId,
        createdAt,
        now,
      ],
    );
  }

  Future<List<Map<String, Object?>>> due({int limit = 10}) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    return _db.select(
      '''
      SELECT *
      FROM moderation_outbox
      WHERE next_attempt_at <= ?
      ORDER BY next_attempt_at ASC, created_at ASC
      LIMIT ?
      ''',
      [now, limit],
    );
  }

  Future<void> retry({
    required String messageId,
    required int attemptCount,
    required int nextAttemptAt,
    String? lastError,
  }) async {
    _db.execute(
      '''
      UPDATE moderation_outbox
      SET attempt_count = ?,
          next_attempt_at = ?,
          last_error = ?
      WHERE message_id = ?
      ''',
      [
        attemptCount,
        nextAttemptAt,
        lastError,
        messageId,
      ],
    );
  }

  Future<void> delete(String messageId) async {
    _db.execute(
      'DELETE FROM moderation_outbox WHERE message_id = ?',
      [messageId],
    );
  }
}


class OutboxIdentityChanged implements Exception {
  const OutboxIdentityChanged();
}

class TransportOutboxDao {
  TransportOutboxDao(this._db);

  final Database _db;

  /// Runs inside the pin replacement transaction, even for a legacy queue,
  /// a paused upload, or a row whose next attempt is still hours away.
  /// Sender-key group messages have a separate delivery lifecycle.
  static void installIdentityGuard(Database db) {
    db.execute('''
      CREATE TRIGGER IF NOT EXISTS retire_old_identity_transport
      AFTER UPDATE OF key_bytes ON trusted_identity
      WHEN OLD.key_bytes <> NEW.key_bytes
      BEGIN
        UPDATE message SET status='keyChanged'
        WHERE status='sending' AND is_deleted=0 AND message_id IN (
          SELECT q.message_id FROM transport_outbox q
          JOIN message m ON m.message_id=q.message_id
          JOIN chat c ON c.chat_id=m.chat_id
          WHERE q.state='pending' AND q.transport_type IN ('message','message_receipt')
            AND lower(trim(q.recipient_route))=lower(trim(OLD.name))
            AND c.chat_type='direct' AND coalesce(c.peer_device_id,1)=OLD.device_id
        );
        DELETE FROM transport_outbox
        WHERE state='pending' AND lower(trim(recipient_route))=lower(trim(OLD.name))
          AND (transport_type IN ('ack','control','group_distribution')
            OR NOT EXISTS (
              SELECT 1 FROM message m JOIN chat c ON c.chat_id=m.chat_id
              WHERE m.message_id=transport_outbox.message_id
                AND (c.chat_type='group' OR coalesce(c.peer_device_id,1)<>OLD.device_id)
            ));
      END
    ''');
  }

  // Only an explicitly identified shared group is exempt from direct blocks.
  bool isGroupMessage(String messageId) => _db.select('''
        SELECT 1 FROM message m JOIN chat c ON c.chat_id=m.chat_id
        WHERE m.message_id=? AND c.chat_type='group'
      ''', [messageId]).isNotEmpty;

  /// A batch already returned by due() may have been retired by another
  /// connection. Retry uses a fresh transport ID, including for large uploads.
  bool stillPending(String id, {required bool message}) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (message) {
      return _db.select('''
        SELECT 1 FROM transport_outbox q JOIN message m USING(message_id)
        WHERE q.transport_id=? AND q.state='pending'
          AND m.is_deleted=0 AND m.expires_at>?
      ''', [id, now]).isNotEmpty;
    }
    return _db.select(
        "SELECT 1 FROM transport_outbox WHERE transport_id=? AND state='pending'",
        [id]).isNotEmpty;
  }

  Future<void> enqueue({
    required String messageId,
    String? transportId,
    String transportType = 'message',
    required Uint8List deliveryToken,
    required String recipientRoute,
    required Uint8List envelopeBytes,
    required int createdAt,
    ContactTrustSnapshot? encryptedFor,
    Uint8List? retryLocalKey,
    Uint8List? previousToken,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = transportId ?? messageId;
    if (retryLocalKey != null && (encryptedFor == null || previousToken == null)) {
      throw StateError('Missing retry identity');
    }
    // Compare and insert under the same writer lock. A confirmation racing
    // encryption either retires this row or prevents it from being committed.
    if (encryptedFor != null) _db.execute('BEGIN IMMEDIATE');
    try {
      if (encryptedFor != null) {
        final current = ContactTrust(_db).read(encryptedFor.name, encryptedFor.deviceId);
        if (current == null || encryptedFor.name != recipientRoute.trim().toLowerCase() ||
            !listEquals(current.pinned, encryptedFor.pinned)) {
          throw const OutboxIdentityChanged();
        }
        if (retryLocalKey != null) {
          if (!current.verifiedFor(retryLocalKey)) {
            throw const OutboxIdentityChanged();
          }
          _db.execute('''
            UPDATE message SET status='sending', delivery_token=?
            WHERE message_id=? AND status='keyChanged' AND delivery_token=?
              AND is_deleted=0 AND expires_at>? AND attachment_view_opened_at IS NULL
              AND chat_id IN (SELECT chat_id FROM chat WHERE chat_type='direct'
                AND lower(trim(peer_name))=? AND peer_device_id=?)
              AND NOT EXISTS (SELECT 1 FROM transport_outbox WHERE message_id=?)
              AND NOT EXISTS (SELECT 1 FROM message_recipient_status
                WHERE message_id=? AND (delivered_at IS NOT NULL OR read_at IS NOT NULL))
          ''', [deliveryToken, messageId, previousToken, now, current.name,
                current.deviceId, messageId, messageId]);
          if (_db.updatedRows != 1) throw StateError('Message no longer retryable');
        }
      }
      _db.execute(
        '''
        INSERT INTO transport_outbox (
          transport_id, message_id, transport_type, delivery_token,
          recipient_route, envelope_bytes, created_at, state,
          attempt_count, next_attempt_at, last_error
        ) VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', 0, ?, NULL)
        ON CONFLICT(transport_id) DO UPDATE SET
          message_id = excluded.message_id,
          transport_type = excluded.transport_type,
          delivery_token = excluded.delivery_token,
          recipient_route = excluded.recipient_route,
          envelope_bytes = excluded.envelope_bytes,
          created_at = excluded.created_at
        ''',
        [
          id, messageId, transportType, deliveryToken, recipientRoute,
          envelopeBytes, createdAt, now,
        ],
      );
      if (encryptedFor != null) _db.execute('COMMIT');
    } catch (_) {
      if (encryptedFor != null) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<List<Map<String, Object?>>> forMessageId(String messageId) async {
    return _db.select(
      'SELECT * FROM transport_outbox WHERE message_id = ?',
      [messageId],
    );
  }

  Future<Map<String, Object?>?> byId(String transportId) async {
    final rows = _db.select(
      'SELECT * FROM transport_outbox WHERE transport_id = ? LIMIT 1',
      [transportId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> due({
    int limit = 10,
    bool? uploads,
    int directLimit = 512 * 1024,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return _db.select(
      '''
      SELECT *
      FROM transport_outbox
      WHERE next_attempt_at <= ?
        AND state IN ('pending', 'relay_sent')
        AND (? IS NULL OR (length(envelope_bytes) > ?) = ?)
      ORDER BY next_attempt_at ASC, created_at ASC, rowid ASC
      LIMIT ?
      ''',
      [now, uploads == null ? null : 1, directLimit, uploads == true ? 1 : 0, limit],
    );
  }

  Future<void> markRelaySent(String transportId) async {
    _db.execute(
      '''
      UPDATE transport_outbox
      SET state = 'relay_sent', last_error = NULL
      WHERE transport_id = ?
      ''',
      [transportId],
    );
  }

  Future<void> defer(
    String transportId, {
    int delaySeconds = 30,
  }) async {
    final nextAttemptAt =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 + delaySeconds;

    _db.execute(
      '''
      UPDATE transport_outbox
      SET next_attempt_at = ?
      WHERE transport_id = ? AND state = 'relay_sent'
      ''',
      [nextAttemptAt, transportId],
    );
  }

  Future<void> retry({
    required String transportId,
    required int attemptCount,
    required int nextAttemptAt,
    String? lastError,
  }) async {
    _db.execute(
      '''
      UPDATE transport_outbox
      SET attempt_count = ?, next_attempt_at = ?, last_error = ?
      WHERE transport_id = ?
      ''',
      [attemptCount, nextAttemptAt, lastError, transportId],
    );
  }

  /// A successful relay authentication makes queued sends eligible again,
  /// even if their previous backoff had not expired yet.
  Future<void> wakeRetries() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _db.execute(
      '''
      UPDATE transport_outbox
      SET next_attempt_at = ?
      WHERE state = 'pending'
      ''',
      [now],
    );
  }

  Future<void> delete(String transportId) async {
    _db.execute(
      'DELETE FROM transport_outbox WHERE transport_id = ?',
      [transportId],
    );
  }
}
