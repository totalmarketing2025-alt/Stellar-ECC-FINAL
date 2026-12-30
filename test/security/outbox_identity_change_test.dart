import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/crypto/group_crypto.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/media/media_attachment_service.dart';
import 'package:stellar_ecc/core/moderation/moderation_client.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/directory_user_bundle.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/data/repositories/chat_repository.dart';
import 'package:stellar_ecc/domain/models/message.dart';

class _Keys extends Fake implements PlatformKeyStore {
  final _keys = <String, Uint8List>{};
  @override
  Future<Uint8List?> readSecret(String key) async => _keys[key];
  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    _keys[key] = value;
  }
}

class _Db extends Fake implements StellarDatabase {
  @override
  late final transportOutboxDao = TransportOutboxDao(db);
  final db = sqlite3.openInMemory();
  _Db() {
    addTearDown(db.dispose);
    db.execute('PRAGMA foreign_keys=ON');
    StellarDatabase.migrateTestSchema(db);
    db.execute(
        "INSERT INTO chat(chat_id,chat_type,display_name,created_at,peer_name,peer_device_id) VALUES('chat','direct','Bob',1,'bob',1)");
  }
  @override
  late final ContactTrust contactTrust = ContactTrust(db);
  @override
  late final TrustedIdentityDao trustedIdentityDao = TrustedIdentityDao(db);
  @override
  late final SessionDao sessionDao = SessionDao(db);
  @override
  late final PreKeyDao preKeyDao = PreKeyDao(db);
  @override
  late final SignedPreKeyDao signedPreKeyDao = SignedPreKeyDao(db);
  @override
  late final chatDao = ChatDao(db);
  @override
  late final MessageDao messageDao = MessageDao(db);
}

class _User {
  _User(this.name);
  final String name;
  final storage = _Db();
  late final identity = StellarIdentityKeyStore(storage, _Keys());
  late final manager = SessionManager(
      identityStore: identity,
      preKeyStore: StellarPreKeyStore(storage),
      signedPreKeyStore: StellarSignedPreKeyStore(storage),
      sessionStore: StellarSessionStore(storage));
  late final pair = generateIdentityKeyPair();
  Uint8List get public => pair.getPublicKey().serialize();
  Future<void> setup() async {
    await identity.restoreRecoveryIdentity(
        serializedIdentity: pair.serialize(),
        registrationId: generateRegistrationId(false));
    await manager.ensureMinimumPreKeys();
    await manager.signedPreKeyStore
        .storeSignedPreKey(0, generateSignedPreKey(pair, 0));
  }

  Future<DirectoryUserBundle> bundle(String _) async =>
      DirectoryUserBundle.fromJson({
        'nickname': name,
        'bundle': await manager.buildLocalDirectoryBundle(nickname: name)
      });
}

class _Directory extends Fake implements DirectoryClient {
  _Directory(this.user);
  _User user;
  @override
  Future<DirectoryUserBundle> lookupBundle(String nickname) =>
      user.bundle(nickname);
}

class _Groups extends Fake implements GroupCrypto {}

class _Moderation extends Fake implements ModerationClient {}

class _Media extends Fake implements MediaAttachmentService {
  final storedTtls = <String, int>{};

  @override
  Future<String> storeAttachment({
    required Uint8List rawBytes,
    required String messageId,
    required String mimeType,
    required int ttlSeconds,
  }) async {
    storedTtls[messageId] = ttlSeconds;
    return 'blob-$messageId';
  }
}

class _Relay extends RelayClient {
  _Relay(_User sender)
      : super(relayUrl: 'wss://test.invalid', identityStore: sender.identity);
  final sent = <Uint8List>[];
  final receipts = <String>[];
  bool offline = true;
  Future<void> Function(FutureOr<bool> Function())? duringSend;
  @override
  Future<void> sendWithReceipt({
    required String receiptId,
    required Uint8List envelopeBytes,
    void Function(int, int)? onUploadProgress,
    String wakeKind = 'message',
    FutureOr<bool> Function()? canContinue,
  }) async {
    if (offline) throw StateError('offline');
    await duringSend?.call(canContinue!);
    if (!await canContinue!()) throw StateError('retired');
    receipts.add(receiptId);
    sent.add(envelopeBytes);
  }
}

void main() {
  late _User a, b, replacement;
  late _Db storage;
  late _Relay relay;
  late ChatRepository repo;
  late _Directory directory;
  late Message queued;
  late TransportOutboxDao dao;
  late ContactTrust trust;
  late bool blocked;
  var blockReadError = false;
  const body = 'private queued text';
  setUp(() async {
    a = _User('alice');
    b = _User('bob');
    replacement = _User('bob');
    await Future.wait([a.setup(), b.setup(), replacement.setup()]);
    storage = a.storage;
    dao = storage.transportOutboxDao;
    trust = storage.contactTrust;
    relay = _Relay(a);
    directory = _Directory(b);
    blocked = false;
    blockReadError = false;
    repo = ChatRepository(
      db: storage,
      sessionManager: a.manager,
      groupCrypto: _Groups(),
      relayClient: relay,
      directoryClient: directory,
      localNickname: 'alice',
      mediaService: _Media(),
      isBlocked: (peer) async {
        if (blockReadError) throw StateError('Store unavailable');
        return peer == 'bob' && blocked;
      },
      moderationClient: _Moderation(),
    );
    addTearDown(repo.dispose);
    queued = await repo.sendDirectMessage(
        chatId: 'chat', plaintext: body, ttlSeconds: 3600);
    await repo.transportOutbox.flush();
    expect(await dao.byId(queued.messageId), isNotNull);
    expect(trust.confirm(trust.read('bob', 1)!, a.public), isTrue);
  });

  Future<void> drain() async {
    relay.offline = false;
    await dao.wakeRetries();
    await repo.transportOutbox.flush();
  }

  void replaceKey() {
    directory.user = replacement;
    trust.recordDirectoryKey('bob', 1, replacement.public);
    expect(trust.confirm(trust.read('bob', 1)!, a.public), isTrue);
  }

  Future<void> retry() => repo.retryAfterKeyChange('chat', queued.messageId);

  test('direct text and attachments keep the shorter active timer', () async {
    b.storage.db.execute("UPDATE chat SET peer_name='alice'");
    final media = _Media();
    final receiver = ChatRepository(
      db: b.storage,
      sessionManager: b.manager,
      groupCrypto: _Groups(),
      relayClient: _Relay(b),
      directoryClient: _Directory(a),
      localNickname: 'bob',
      mediaService: media,
      moderationClient: _Moderation(),
    );
    addTearDown(receiver.dispose);

    Future<void> receive(Message sent, int local, int expected) async {
      await b.storage.chatDao.updateDefaultTtl('chat', local);
      await drain();
      final decoded = await receiver.decryptEnvelope(
          rawEnvelope: relay.sent.last, senderNickname: 'alice');
      final message = (await receiver.receiveDecryptedEnvelope(
          decrypted: decoded))!;
      expect(message.messageId, sent.messageId);
      if (expected == 0) {
        expect(message.expiresAt.millisecondsSinceEpoch ~/ 1000,
            MessageDao.neverExpiresAt);
      } else {
        expect(message.expiresAt.difference(message.sentAt).inSeconds, expected);
      }
      expect((await b.storage.chatDao.byId('chat'))!['default_ttl_sec'], local);
      await receiver.transportOutbox.flush();
    }

    // The fixture's first outgoing message has a one-hour lifetime.
    await receive(queued, 30, 30);
    final text = await repo.sendDirectMessage(
        chatId: 'chat', plaintext: body, ttlSeconds: 30);
    await receive(text, 3600, 30);
    final attachment = await repo.sendDirectMessage(
        chatId: 'chat',
        plaintext: 'Attachment',
        ttlSeconds: 30,
        attachmentBytes: Uint8List.fromList([1, 2, 3]),
        attachmentMimeType: 'application/octet-stream');
    await receive(attachment, 0, 30);
    expect(media.storedTtls[attachment.messageId], 30);
    for (final local in [30, 0]) {
      final untimed = await repo.sendDirectMessage(
          chatId: 'chat', plaintext: body, ttlSeconds: 0);
      await receive(untimed, local, local);
    }
  });

  test(
      'confirmed replacement retires queued bytes, explicit retry reaches only new session once',
      () async {
    final before = (await dao.byId(queued.messageId))!;
    final bytes = before['envelope_bytes'] as Uint8List;
    expect(utf8.decode(bytes, allowMalformed: true), isNot(contains(body)));
    trust.recordDirectoryKey('bob', 1, replacement.public);
    await drain();
    expect(relay.sent, isEmpty);
    expect((await dao.byId(queued.messageId))!['last_error'], 'CONTACT_REVIEW');
    replaceKey();
    expect(await a.manager.hasSession(const SignalProtocolAddress('bob', 1)),
        isFalse);
    await drain();
    expect(relay.sent, isEmpty);
    expect(await dao.byId(queued.messageId), isNull);
    final held =
        Message.fromRow((await storage.messageDao.byId(queued.messageId))!);
    expect(held.status, MessageStatus.keyChanged);
    expect(held.expiresAt, queued.expiresAt);
    await Future.wait([retry(), retry()]);
    await drain();
    await expectLater(retry(), throwsStateError);
    expect(relay.receipts.single, isNot(queued.messageId));
    expect(relay.sent.single, isNot(bytes));
    final packet = Envelope.decode(relay.sent.single);
    expect(packet.deliveryToken, isNot(before['delivery_token']));
    expect(packet.ciphertextType, CiphertextMessage.prekeyType);
    final plain = await replacement.manager.decryptReceived(
        const SignalProtocolAddress('alice', 1),
        PreKeySignalMessage(packet.ciphertext));
    final data =
        jsonDecode(utf8.decode(plain).substring('STELLAR_MESSAGE_V1:'.length));
    expect(data['messageId'], queued.messageId);
    expect(data['ttlSeconds'], 3600);
    expect(utf8.decode(base64Decode(data['payload'] as String)), body);
    expect(storage.db.select('SELECT * FROM message').single['status'], 'sent');
    expect((await storage.messageDao.byId(queued.messageId))!['expires_at'],
        queued.expiresAt.millisecondsSinceEpoch ~/ 1000);
    expect(await dao.forMessageId(queued.messageId), isEmpty);
  });

  test(
      'delayed retry reaches the receiving repository without extending expiry or duplicating history',
      () async {
    storage.db.execute(
        'UPDATE message SET sent_at=sent_at-37, expires_at=expires_at-37');
    final deadline =
        (await storage.messageDao.byId(queued.messageId))!['expires_at'] as int;
    replaceKey();
    await retry();
    await drain();
    final other = replacement.storage;
    other.db
        .execute("UPDATE chat SET peer_name='alice', default_ttl_sec=86400");
    final receiver = ChatRepository(
        db: other,
        sessionManager: replacement.manager,
        groupCrypto: _Groups(),
        relayClient: _Relay(replacement),
        directoryClient: _Directory(a),
        localNickname: 'bob',
        moderationClient: _Moderation());
    addTearDown(receiver.dispose);
    final decoded = await receiver.decryptEnvelope(
        rawEnvelope: relay.sent.single, senderNickname: 'alice');
    final message = await receiver.receiveDecryptedEnvelope(decrypted: decoded);
    expect(message!.bodyPlaintext, body);
    expect(message.messageId, queued.messageId);
    expect(message.expiresAt.millisecondsSinceEpoch ~/ 1000,
        lessThanOrEqualTo(deadline));
    expect(await receiver.receiveDecryptedEnvelope(decrypted: decoded), isNull);
    expect(other.db.select('SELECT * FROM message'), hasLength(1));
    await receiver.transportOutbox.flush();
  });

  test('comparing the original pin resumes identical ciphertext exactly once',
      () async {
    final row = (await dao.byId(queued.messageId))!;
    trust.recordDirectoryKey('bob', 1, replacement.public);
    await drain();
    trust.recordDirectoryKey('bob', 1, b.public);
    expect(trust.confirm(trust.read('bob', 1)!, a.public), isTrue);
    await drain();
    await drain();
    expect(relay.sent.single, row['envelope_bytes']);
    expect(relay.receipts.single, queued.messageId);
  });

  test(
      'replacement retires an in-flight upload and an already selected second row',
      () async {
    final next = await repo.sendDirectMessage(
        chatId: 'chat', plaintext: 'another', ttlSeconds: 300);
    await repo.transportOutbox.flush();
    var checks = 0;
    relay.duringSend = (canContinue) async {
      checks++;
      expect(await canContinue(), isTrue);
      replaceKey();
      expect(await canContinue(), isFalse);
    };
    await drain();
    expect(checks, 1);
    expect(relay.sent, isEmpty);
    for (final id in [queued.messageId, next.messageId]) {
      expect(await dao.byId(id), isNull);
      expect((await storage.messageDao.byId(id))!['status'], 'keyChanged');
    }
  });

  test(
      'late old-key enqueue is refused, sidecars retired, other peer and relay_sent preserved',
      () async {
    final pin = trust.forSending('bob', 1);
    Future<void> enqueue(String id, String peer,
            {ContactTrustSnapshot? snapshot}) =>
        dao.enqueue(
            messageId: id,
            deliveryToken: Uint8List(16),
            recipientRoute: peer,
            transportType: 'ack',
            envelopeBytes: Uint8List(2),
            createdAt: 1,
            encryptedFor: snapshot);
    await enqueue('old', 'Bob');
    await enqueue('other', 'carol');
    await enqueue('accepted', 'bob');
    await dao.markRelaySent('accepted');
    replaceKey();
    await expectLater(enqueue('late', 'bob', snapshot: pin),
        throwsA(isA<OutboxIdentityChanged>()));
    expect(await dao.byId('old'), isNull);
    expect(await dao.byId('late'), isNull);
    expect(await dao.byId('other'), isNotNull);
    expect((await dao.byId('accepted'))!['state'], 'relay_sent');
  });

  test('no resend while blocked, expired, or key review reopens', () async {
    replaceKey();
    blocked = true;
    await expectLater(retry(), throwsStateError);
    blocked = false;
    trust.recordDirectoryKey('bob', 1, b.public);
    await expectLater(retry(), throwsStateError);
    replaceKey();
    storage.db.execute('UPDATE message SET expires_at=0');
    await expectLater(retry(), throwsStateError);
    await drain();
    expect(relay.sent, isEmpty);
  });

  for (final afterKeyChange in [false, true]) {
    test('block before reconnect holds direct bytes (retry: $afterKeyChange)',
        () async {
      if (afterKeyChange) {
        replaceKey();
        await retry();
        await repo.transportOutbox.flush();
      }
      final row = (await dao.forMessageId(queued.messageId)).single;
      blocked = true;
      await drain();
      expect(relay.sent, isEmpty);
      final held = (await dao.forMessageId(queued.messageId)).single;
      expect(held['state'], 'pending');
      expect(held['envelope_bytes'], row['envelope_bytes']);
      expect(held['delivery_token'], row['delivery_token']);
      blocked = false;
      await drain();
      await drain();
      expect(relay.sent.single, row['envelope_bytes']);
      expect(relay.receipts.single, row['transport_id']);
    });
  }

  test('block during upload cancels future chunks and commit', () async {
    var checks = 0;
    relay.duringSend = (allowed) async {
      checks++;
      expect(await allowed(), isTrue);
      blocked = true;
      expect(await allowed(), isFalse);
    };
    await drain();
    expect(checks, 1);
    expect(relay.sent, isEmpty);
    expect(await dao.byId(queued.messageId), isNotNull);
    storage.db.execute('UPDATE message SET expires_at=0');
    blocked = false;
    await drain();
    expect(relay.sent, isEmpty);
    expect(await dao.byId(queued.messageId), isNull);
  });

  test('unavailable block storage defers rather than losing a message',
      () async {
    blockReadError = true;
    await drain();
    expect(relay.sent, isEmpty);
    expect(await dao.byId(queued.messageId), isNotNull);
    blockReadError = false;
    await drain();
    expect(relay.sent, hasLength(1));
  });

  test('block holds direct sidecars, not shared groups or other contacts',
      () async {
    blocked = true;
    storage.db.execute(
        "INSERT INTO chat(chat_id,chat_type,display_name,created_at) VALUES('grp','group','Friends',0)");
    storage.db.execute(
        "INSERT INTO message(message_id,chat_id,sender_id,sent_at,expires_at,status) VALUES('shared','grp','alice',0,253402300799,'sending')");
    for (final type in [
      'ack',
      'control',
      'group_control',
      'group_distribution',
      'message_receipt',
      'other'
    ]) {
      await dao.enqueue(
          messageId: type == 'message_receipt' ? 'shared' : type,
          transportId: type,
          transportType: type == 'other' ? 'ack' : type,
          recipientRoute: type == 'other' ? 'carol' : 'bob',
          deliveryToken: Uint8List(16),
          envelopeBytes: Uint8List(4),
          createdAt: 1);
    }
    await drain();
    expect(
        relay.receipts,
        unorderedEquals([
          'other',
          'group_control',
          'group_distribution',
          'message_receipt'
        ]));
    expect(await dao.byId('ack'), isNotNull);
    expect(await dao.byId('control'), isNotNull);
    replaceKey();
    blocked = false;
    await drain();
    expect(relay.sent, hasLength(4));
    expect(await dao.byId('ack'), isNull);
    expect(await dao.byId('control'), isNull);
  });

  test('expiry during normal retry also retires the pending envelope',
      () async {
    storage.db.execute('UPDATE message SET expires_at=0');
    await drain();
    expect(relay.sent, isEmpty);
    expect(await dao.byId(queued.messageId), isNull);
  });
}
