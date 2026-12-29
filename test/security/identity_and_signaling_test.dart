import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/calls/call_signal_authenticator.dart';
import 'package:stellar_ecc/core/calls/call_signal_cipher.dart';
import 'package:stellar_ecc/core/crypto/contact_code.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/delivery_scheduler.dart';
import 'package:stellar_ecc/core/network/directory_user_bundle.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/call_invite_cache.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/storage/database.dart';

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
  final db = sqlite3.openInMemory();
  _Db() {
    addTearDown(db.dispose);
    db.execute('PRAGMA foreign_keys=ON');
    db.execute(
        'CREATE TABLE trusted_identity (name TEXT,device_id INTEGER,key_bytes BLOB,PRIMARY KEY(name,device_id))');
    db.execute(
        'CREATE TABLE session (name TEXT,device_id INTEGER,record BLOB,PRIMARY KEY(name,device_id))');
    db.execute('CREATE TABLE pre_key(id INTEGER PRIMARY KEY,record BLOB)');
    db.execute(
        'CREATE TABLE signed_pre_key(id INTEGER PRIMARY KEY,record BLOB)');
    db.execute(
        'CREATE TABLE processed_envelope(delivery_token BLOB PRIMARY KEY,processed_at INTEGER)');
    MessageDao.createDeliveryClaims(db);
    ContactTrust.migrate(db);
    CallInviteCache.migrate(db);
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
  late final CallInviteCache callInvites = CallInviteCache(db);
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
        'bundle': await manager.buildLocalDirectoryBundle()
      });
  Uint8List signed(String type, String to) {
    final payload = <String, dynamic>{
      'type': type,
      'recipient': to,
      'sentAt': DateTime.now().millisecondsSinceEpoch,
      'callId': '0123456789abcdef0123456789abcdef',
      'kind': 'voice',
      'chatId': 'hidden-chat',
      if (type == 'group-invite') ...{
        'roomId': '0123456789abcdef0123456789abcdef',
        'membersDigest': 'a' * 64
      } else
        'sdp': 'private-session-description'
    };
    final signature = CallSignalAuthenticator.sign(
        identityKeyPair: pair, recipient: to, payload: payload);
    return utf8.encode(DeliveryScheduler.prefix +
        jsonEncode({...payload, 'signature': base64Encode(signature)}));
  }
}

class _Capture extends RelayClient {
  _Capture(_User user, CallSignalCipher? cipher)
      : super(
            relayUrl: 'wss://test.invalid',
            identityStore: user.identity,
            callCipher: cipher);
  final sent = <Uint8List>[];
  @override
  Future<void> sendWithReceipt(
      {required String receiptId,
      required Uint8List envelopeBytes,
      void Function(int, int)? onUploadProgress,
      String wakeKind = 'message'}) async {
    expect(wakeKind, 'receipt');
    sent.add(envelopeBytes);
  }
}

void main() {
  test(
      '60 digits agree across devices, QR requires the opposite participant and expected keys',
      () {
    final a = generateIdentityKeyPair().getPublicKey().serialize();
    final b = generateIdentityKeyPair().getPublicKey().serialize();
    ContactCode code(String local, Uint8List key, String peer, Uint8List remote,
            {int device = 1}) =>
        ContactCode.create(
            localName: local,
            localKey: key,
            peerName: peer,
            peerKey: remote,
            peerDevice: device);
    final ab = code('Alice ', a, 'bob', b);
    final ba = code('bob', b, 'alice', a);
    expect(ab.digits, matches(RegExp(r'^\d{60}$')));
    expect(ab.digits, ba.digits);
    expect(ab.matches(ba.qr), isTrue);
    expect(ba.matches(ab.qr), isTrue);
    for (final wrong in [
      ab.qr,
      'stellar-ecc://verify/bob',
      'https://test.invalid',
      '${ba.qr}!',
      ba.qr.replaceFirst(':', ':!').substring(0, ba.qr.length),
      code('bob', b, 'carol', a).qr,
      code('bob', b, 'alice', a, device: 2).qr,
      code('bob', generateIdentityKeyPair().getPublicKey().serialize(), 'alice',
              a)
          .qr
    ]) {
      expect(ab.matches(wrong), isFalse);
    }
  });

  test(
      'existing identity survives migration, verification follows both keys, stale confirmation rejected',
      () async {
    final db = _Db();
    final a = generateIdentityKeyPair().getPublicKey().serialize();
    final b = generateIdentityKeyPair().getPublicKey().serialize();
    final c = generateIdentityKeyPair().getPublicKey().serialize();
    db.db.execute('INSERT INTO trusted_identity VALUES(?,?,?)', ['bob', 1, b]);
    ContactTrust.migrate(db.db);
    final trust = db.contactTrust;
    final shown = trust.read('bob', 1)!;
    expect(shown.verifiedFor(a), isFalse);
    expect(trust.confirm(shown, a), isTrue);
    expect(trust.read('bob', 1)!.verifiedFor(a), isTrue);
    expect(trust.read('bob', 1)!.verifiedFor(c), isFalse);
    expect(trust.read('bob', 2), isNull);
    await db.sessionDao.put('bob', 1, Uint8List(2));
    expect(trust.allows('bob', 1, c, sending: false), isFalse);
    expect(trust.read('bob', 1)!.verifiedFor(a), isFalse);
    expect(trust.confirm(shown, a), isFalse);
    expect(trust.read('bob', 1)!.pinned, b);
    expect(trust.allows('bob', 1, b, sending: true), isFalse);
    expect(trust.confirm(trust.read('bob', 1)!, a), isTrue);
    expect(await db.sessionDao.contains('bob', 1), isFalse);
    expect(trust.read('bob', 1)!.pinned, c);
    db.db.execute('DELETE FROM trusted_identity');
    expect(db.db.select('SELECT * FROM contact_trust'), isEmpty);
  });

  group('two isolated Signal clients', () {
    late _User a, b;
    late CallSignalCipher ab, ba;
    setUp(() async {
      a = _User('alice');
      b = _User('bob');
      await Future.wait([a.setup(), b.setup()]);
      ab = CallSignalCipher(a.manager, b.bundle);
      ba = CallSignalCipher(b.manager, a.bundle);
    });
    test(
        'relay sees encrypted offer, answer and group signaling, and chat still works afterwards',
        () async {
      final relay = _Capture(a, ab);
      for (final type in [
        'offer',
        'ice-candidate',
        'group-invite',
        'group-offer'
      ]) {
        final signed = a.signed(type, 'bob');
        await relay.sendCallSignal(recipient: 'bob', plaintext: signed);
        final bytes = relay.sent.last;
        expect(DeliveryScheduler.isCall(bytes), isTrue);
        final frame = Envelope.decode(bytes).ciphertext;
        expect(
            CallSignalCipher.backgroundInvite(frame), type == 'group-invite');
        final raw = latin1.decode(bytes);
        expect(raw, isNot(contains('hidden-chat')));
        expect(raw, isNot(contains('private-session-description')));
        final decoded = await ba.open('alice', frame);
        expect(decoded, utf8.decode(signed));
        final body =
            jsonDecode(decoded.substring(DeliveryScheduler.prefix.length))
                as Map<String, dynamic>;
        final sig = base64Decode(body.remove('signature'));
        final remote = await b.identity
            .getIdentity(const SignalProtocolAddress('alice', 1));
        expect(
            CallSignalAuthenticator.verify(
                identityKey: remote!,
                recipient: 'bob',
                payload: body,
                signature: sig),
            isTrue);
        final answer = b.signed('answer', 'alice');
        expect(await ab.open('bob', await ba.seal('alice', answer)),
            utf8.decode(answer));
      }
      final msg = await a.manager.encryptForSend(
          const SignalProtocolAddress('bob', 1), utf8.encode('after call'));
      final plain = await b.manager.decryptReceived(
          const SignalProtocolAddress('alice', 1),
          SignalMessage.fromSerialized(msg.serialize()));
      expect(utf8.decode(plain), 'after call');
    });
    test('concurrent first frames use one directory lookup', () async {
      var lookups = 0;
      final cipher = CallSignalCipher(a.manager, (name) {
        lookups++;
        return b.bundle(name);
      });
      final frames = await Future.wait([
        for (final type in ['offer', 'ice-candidate', 'media-state'])
          cipher.seal('bob', a.signed(type, 'bob'))
      ]);
      expect(lookups, 1);
      for (final frame in frames) {
        expect(await ba.open('alice', frame),
            startsWith(DeliveryScheduler.prefix));
      }
    });
    test(
        'unavailable cipher, invalid directory, and unencrypted frames fail closed',
        () async {
      final offer = a.signed('offer', 'bob');
      for (final cipher in [null, CallSignalCipher(a.manager, a.bundle)]) {
        final relay = _Capture(a, cipher);
        await expectLater(
            relay.sendCallSignal(recipient: 'bob', plaintext: offer),
            throwsA(anything));
        expect(relay.sent, isEmpty);
      }
      await expectLater(ba.open('alice', offer), throwsFormatException);
      final frame = await ab.seal('bob', offer);
      await expectLater(ba.open('another', frame), throwsFormatException);
      frame[frame.length - 1] ^= 1;
      await expectLater(ba.open('alice', frame), throwsA(anything));
    });
    test(
        'observed change stops verified contact messages and call signaling until confirmed',
        () async {
      await ba.open('alice', await ab.seal('bob', a.signed('offer', 'bob')));
      const bob = SignalProtocolAddress('bob', 1);
      final trust = a.storage.contactTrust;
      final original = trust.read('bob', 1)!;
      expect(await a.manager.confirmContact(original, a.public, () => true),
          isTrue);
      final replacement = generateIdentityKeyPair().getPublicKey();
      expect(
          await a.identity
              .isTrustedIdentity(bob, replacement, Direction.receiving),
          isFalse);
      await expectLater(a.manager.encryptForSend(bob, utf8.encode('hold')),
          throwsA(isA<UntrustedIdentityException>()));
      await expectLater(ab.seal('bob', a.signed('offer', 'bob')),
          throwsA(isA<UntrustedIdentityException>()));
      final pending = trust.read('bob', 1)!;
      expect(await a.manager.confirmContact(pending, a.public, () => false),
          isFalse);
      expect(await a.manager.confirmContact(pending, b.public, () => true),
          isFalse);
      expect(trust.read('bob', 1)!.pinned, b.public);
      expect(await a.manager.confirmContact(pending, a.public, () => true),
          isTrue);
      expect(await a.manager.hasSession(bob), isFalse);
      expect(trust.read('bob', 1)!.pinned, replacement.serialize());
    });
    test(
        'background invitation handoff is scoped to sender and frame, expires and consumes only once',
        () async {
      final db = b.storage;
      final token = Uint8List(16);
      final frame = await ab.seal('bob', a.signed('group-invite', 'bob'));
      await db.messageDao.processDeliveryOnce(token, () async {
        final signed = await ba.open('alice', frame);
        db.callInvites.store(token, 'alice', frame, signed);
      }, deferForForeground: true);
      expect(await db.messageDao.isProcessedEnvelope(token), isFalse);
      expect(db.callInvites.read(token, 'other', frame), isNull);
      expect(db.callInvites.read(token, 'alice', Uint8List(10)), isNull);
      await db.messageDao.processDeliveryOnce(token, () async {
        expect(db.callInvites.read(token, 'alice', frame),
            contains('group-invite'));
        await db.messageDao.markEnvelopeProcessed(token);
        db.callInvites.remove(token);
      });
      expect(db.callInvites.read(token, 'alice', frame), isNull);
      await db.messageDao
          .processDeliveryOnce(token, () async => fail('double processing'));
      db.callInvites.store(token, 'alice', frame, 'old');
      db.db.execute('UPDATE call_invite_cache SET expires=0');
      expect(db.callInvites.read(token, 'alice', frame), isNull);
      db.callInvites.sweep();
      expect(db.db.select('SELECT * FROM call_invite_cache'), isEmpty);
    });
  });
}
