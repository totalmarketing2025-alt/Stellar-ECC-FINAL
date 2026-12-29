import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/calls/call_signal_authenticator.dart';
import 'package:stellar_ecc/core/calls/call_signal_cipher.dart';
import 'package:stellar_ecc/core/calls/call_compatibility.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/calls/group_call_coordinator.dart';
import 'package:stellar_ecc/core/calls/group_invite_handoff.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';
import 'package:stellar_ecc/core/calls/group_call_protocol.dart';
import 'package:stellar_ecc/core/crypto/call_capability.dart';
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
import 'package:stellar_ecc/core/storage/providers.dart';
import 'package:stellar_ecc/data/repositories/chat_repository.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/state/relay_listener.dart';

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
    db.execute('CREATE TABLE chat(chat_id TEXT PRIMARY KEY,chat_type TEXT)');
    db.execute(
        'CREATE TABLE group_member(group_id TEXT,nickname TEXT,role TEXT,joined_at INTEGER)');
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
  @override
  late final ChatDao chatDao = ChatDao(db);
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
  Uint8List signed(String type, String to,
      {int? sentAt, List<String> members = const ['alice', 'bob']}) {
    final payload = <String, dynamic>{
      'type': type,
      'recipient': to,
      'sentAt': sentAt ?? DateTime.now().millisecondsSinceEpoch,
      'callId': '0123456789abcdef0123456789abcdef',
      'kind': 'voice',
      'chatId': 'hidden-chat',
      if (type == 'group-invite') ...{
        'roomId': '0123456789abcdef0123456789abcdef',
        'membersDigest': GroupCallProtocol.membershipDigest(members)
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
      FutureOr<bool> Function()? canContinue,
      String wakeKind = 'message'}) async {
    expect(wakeKind, 'receipt');
    sent.add(envelopeBytes);
  }
}

class _NoChat extends Fake implements ChatRepository {}

class _NoDirectory extends Fake implements DirectoryClient {}

class _DeliveryRelay extends _Capture {
  _DeliveryRelay(super.user, super.cipher);
  final deliveries = StreamController<RelayDelivery>();
  final acknowledged = Completer<int>();
  @override
  Stream<RelayDelivery> get incomingDelivery => deliveries.stream;
  @override
  Future<void> acknowledgeDelivery(int deliveryId) async {
    acknowledged.complete(deliveryId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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
    CallCompatibility check(Future<DirectoryUserBundle> Function(String) lookup,
            {Set<String> denied = const {}}) =>
        CallCompatibility(
            lookup: lookup,
            trust: a.storage.contactTrust,
            blocked: () async => denied,
            timeout: const Duration(seconds: 2));

    test(
        'V2 support on both endpoints allows encrypted setup without conferring verified status',
        () async {
      final gate = check(b.bundle);
      await gate.requireAll(['Bob', '@bob']);
      expect(a.storage.contactTrust.read('bob', 1)!.verifiedFor(a.public),
          isFalse);
      await CallCompatibility(
          lookup: a.bundle,
          trust: b.storage.contactTrust,
          blocked: () async => {}).requireAll(['alice']);
      final offer = a.signed('offer', 'bob');
      expect(await ba.open('alice', await ab.seal('bob', offer)),
          utf8.decode(offer));
      final answer = b.signed('answer', 'alice');
      expect(await ab.open('bob', await ba.seal('alice', answer)),
          utf8.decode(answer));
      await expectLater(ba.open('alice', offer), throwsFormatException);
    });

    test(
        'verified peer changing to a legacy bundle blocks calls even with an open chat session',
        () async {
      final offer = a.signed('offer', 'bob');
      await ba.open('alice', await ab.seal('bob', offer));
      final trust = a.storage.contactTrust;
      expect(trust.confirm(trust.read('bob', 1)!, a.public), isTrue);
      final legacy = await b.manager.buildLocalDirectoryBundle(nickname: 'bob');
      legacy.remove('callCapability');
      final parsed =
          DirectoryUserBundle.fromJson({'nickname': 'bob', 'bundle': legacy});
      final gate = check((_) async => parsed);
      await expectLater(
          gate.requireAll(['bob']), throwsA(CallSetupIssue.update));
      expect(trust.read('bob', 1)!.verifiedFor(a.public), isTrue);
      final chat = await a.manager.encryptForSend(
          const SignalProtocolAddress('bob', 1), utf8.encode('hello'));
      expect(
          utf8.decode(await b.manager
              .decryptReceived(const SignalProtocolAddress('alice', 1), chat)),
          'hello');
      await check(b.bundle).requireAll(['bob']);
    });

    test(
        'signed capability is scoped to nickname, registration, device and identity, and expires',
        () async {
      final now = DateTime.utc(2026, 12, 29);
      final record = CallCapability.issue(
          nickname: 'Bob',
          deviceId: 1,
          registrationId: 42,
          identity: b.pair,
          now: now);
      bool supports(
              {String name = 'bob',
              int id = 1,
              int registration = 42,
              IdentityKey? key,
              int days = 0,
              Object? data}) =>
          CallCapability.supportsEncryptedCalls(data ?? record,
              nickname: name,
              deviceId: id,
              registrationId: registration,
              identity: key ?? b.pair.getPublicKey(),
              now: now.add(Duration(days: days)));
      expect(supports(), isTrue);
      expect(supports(name: 'alice'), isFalse);
      expect(supports(id: 2), isFalse);
      expect(supports(registration: 41), isFalse);
      expect(supports(key: a.pair.getPublicKey()), isFalse);
      expect(supports(days: 29), isTrue);
      expect(supports(days: 30), isFalse);
      expect(supports(days: -2), isFalse);
      expect(supports(data: {...record, 'version': 1}), isFalse);
      expect(supports(data: {...record, 'signature': 'bad'}), isFalse);
      expect(supports(data: {...record, 'day': (record['day'] as int) + 1}),
          isFalse);
    });

    test(
        'invalid capability, wrong lookup or directory failure never becomes permission to call',
        () async {
      final raw = await b.manager.buildLocalDirectoryBundle(nickname: 'bob');
      raw['callCapability'] = {'version': 2};
      final bad =
          DirectoryUserBundle.fromJson({'nickname': 'bob', 'bundle': raw});
      for (final gate in [
        check((_) async => bad),
        check(a.bundle),
        check((_) async => throw StateError('offline'))
      ]) {
        await expectLater(
            gate.requireAll(['bob']), throwsA(CallSetupIssue.retry));
      }
      expect(a.storage.contactTrust.read('bob', 1), isNull);
      expect(await a.manager.hasSession(const SignalProtocolAddress('bob', 1)),
          isFalse);
    });

    test(
        'group check covers all peers, stops for one legacy member and does not query blocked users',
        () async {
      final carol = _User('carol');
      final dana = _User('dana');
      await Future.wait([carol.setup(), dana.setup()]);
      final legacy =
          await carol.manager.buildLocalDirectoryBundle(nickname: 'carol');
      legacy.remove('callCapability');
      final calls = <String>[];
      final peers = {'bob': b, 'carol': carol, 'dana': dana};
      var useLegacy = true;
      Future<DirectoryUserBundle> lookup(String name) async {
        calls.add(name);
        if (name == 'carol' && useLegacy) {
          return DirectoryUserBundle.fromJson(
              {'nickname': 'carol', 'bundle': legacy});
        }
        return peers[name]!.bundle(name);
      }

      await expectLater(check(lookup, denied: {'bob'}).requireAll(peers.keys),
          throwsA(CallSetupIssue.blocked));
      expect(calls, isEmpty);
      await expectLater(
          check(lookup).requireAll(peers.keys), throwsA(CallSetupIssue.update));
      expect(calls, unorderedEquals(peers.keys));
      useLegacy = false;
      await check(lookup).requireAll(peers.keys);
      expect(calls, hasLength(6));
    });

    test(
        'identity change suspends new calls, original session is preserved until re-verification',
        () async {
      await check(b.bundle).requireAll(['bob']);
      final trust = a.storage.contactTrust;
      expect(trust.confirm(trust.read('bob', 1)!, a.public), isTrue);
      final other = _User('bob');
      await other.setup();
      await expectLater(check(other.bundle).requireAll(['bob']),
          throwsA(CallSetupIssue.verify));
      final changed = trust.read('bob', 1)!;
      expect(changed.pinned, b.public);
      expect(changed.candidate, other.public);
      expect(changed.verifiedFor(a.public), isFalse);
      await expectLater(
          check(b.bundle).requireAll(['bob']), throwsA(CallSetupIssue.verify));
      expect(await a.manager.confirmContact(changed, a.public, () => true),
          isTrue);
      await check(other.bundle).requireAll(['bob']);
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
        db.callInvites.store(token, 'alice', frame, signed,
            sentAt: DateTime.now().millisecondsSinceEpoch);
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
      db.callInvites.store(token, 'alice', frame, 'old',
          sentAt: DateTime.now().millisecondsSinceEpoch);
      db.db.execute('UPDATE call_invite_cache SET expires=0');
      expect(db.callInvites.read(token, 'alice', frame), isNull);
      db.callInvites.sweep();
      expect(db.db.select('SELECT * FROM call_invite_cache'), isEmpty);
    });

    group('group invitation handoff', () {
      late Envelope envelope;
      late List<String> received;
      late bool blocked;
      late Set<String> otherBlocks;
      Future<void> roster() async {
        b.storage.db.execute("INSERT INTO chat VALUES('hidden-chat','group')");
        await b.storage.chatDao.addGroupMember('hidden-chat', 'bob');
        await b.storage.chatDao.addGroupMember('hidden-chat', 'alice');
      }

      Future<GroupInviteStatus> process(
              {required bool background, bool failDispatch = false}) =>
          GroupInviteHandoff.process(
            db: b.storage,
            cipher: ba,
            envelope: envelope,
            sender: 'alice',
            recipient: 'bob',
            background: background,
            readBlocked: () async => {if (blocked) 'alice', ...otherBlocks},
            onReady: (signed, room) async {
              if (failDispatch) throw StateError('Transient routing error');
              expect(signed, contains('group-invite'));
              expect(room, '0123456789abcdef0123456789abcdef');
              received.add(background ? 'native' : 'foreground');
            },
          );
      Future<bool> ackEligible() =>
          b.storage.messageDao.isProcessedEnvelope(envelope.deliveryToken);
      Future<void> prepare(Uint8List signed) async {
        envelope = Envelope(
            deliveryToken: Uint8List(16),
            recipientRoute: 'bob',
            ciphertext: await ab.seal('bob', signed),
            relayTtlSeconds: 120);
      }

      setUp(() async {
        received = [];
        blocked = false;
        otherBlocks = {};
        await prepare(a.signed('group-invite', 'bob'));
      });

      const mesh = ['alice', 'bob', 'carol'];
      Future<void> meshRoster() async {
        await prepare(a.signed('group-invite', 'bob', members: mesh));
        await roster();
        await b.storage.chatDao.addGroupMember('hidden-chat', 'carol');
      }

      test('a roster change during a delayed block check defers ringing',
          () async {
        await meshRoster();
        var checks = 0;
        final status = await GroupInviteHandoff.process(
            db: b.storage,
            cipher: ba,
            envelope: envelope,
            sender: 'alice',
            recipient: 'bob',
            background: true,
            readBlocked: () async {
              if (++checks == 2) {
                await b.storage.chatDao
                    .removeGroupMember('hidden-chat', 'carol');
              }
              return <String>{};
            },
            onReady: (_, __) async => fail('Stale native ring'));
        expect(status, GroupInviteStatus.waitingForMembers);
        expect(await ackEligible(), isFalse);
        await b.storage.chatDao.addGroupMember('hidden-chat', 'carol');
        expect(await process(background: false), GroupInviteStatus.processed);
        expect(received, ['foreground']);
      });

      void changeThirdIdentity() {
        final trust = b.storage.contactTrust;
        trust.pin(
            'carol', 1, generateIdentityKeyPair().getPublicKey().serialize());
        trust.allows(
            'carol', 1, generateIdentityKeyPair().getPublicKey().serialize(),
            sending: false);
      }

      for (final reason in ['blocked', 'changed identity']) {
        for (final background in [true, false]) {
          test(
              'third participant $reason suppresses the whole invitation '
              '(background=$background)', () async {
            await meshRoster();
            if (!background) {
              expect(await process(background: true),
                  GroupInviteStatus.awaitingForeground);
              expect(received, ['native']);
              received.clear();
            }
            if (reason == 'blocked') {
              otherBlocks.add('carol');
            } else {
              changeThirdIdentity();
            }
            expect(await process(background: background),
                GroupInviteStatus.processed);
            expect(received, isEmpty);
            expect(await ackEligible(), isTrue);
            expect(b.storage.callInvites.contains(envelope.deliveryToken),
                isFalse);
          });
        }
      }

      for (final when in ['ringing', 'permissions', 'before send', 'allowed']) {
        test('coordinator rechecks the full roster ($when)', () async {
          await meshRoster();
          final router = CallSignalRouter();
          final relay = _Capture(b, ba);
          var permissions = 0;
          final coordinator = GroupCallCoordinator(
              checkCallPeers: (_) async => fail('Unexpected discovery'),
              readBlocked: () async => otherBlocks,
              db: b.storage,
              relay: relay,
              directory: _NoDirectory(),
              sessionManager: b.manager,
              signalRouter: router,
              localNickname: 'bob',
              hasDirectCall: () => false,
              activeDirectPeer: () => null,
              prepareDirectMedia: ({required video}) async => null,
              onDirectUpgradeComplete: (_) async => false,
              onGroupCallHistoryEvent: (_) async {},
              requestCallPermissions: ({required video}) async {
                permissions++;
                if (when == 'permissions') changeThirdIdentity();
                return true;
              });
          addTearDown(() async {
            await coordinator.dispose();
            await router.dispose();
            await relay.dispose();
          });
          coordinator.start();
          final ringing = coordinator.roomStream.first;
          router.dispatchPlaintext(
              session: const CallSession(
                  callId: '0123456789abcdef0123456789abcdef',
                  chatId: 'hidden-chat',
                  remoteNickname: 'alice',
                  kind: CallKind.voice,
                  state: CallState.ringing),
              plaintextBytes: a.signed('group-invite', 'bob', members: mesh));
          expect(
              (await ringing.timeout(const Duration(seconds: 2)))!.isIncoming,
              isTrue);
          if (when == 'ringing' || when == 'before send') {
            otherBlocks.add('carol');
          }
          if (when == 'ringing' || when == 'permissions') {
            await coordinator.acceptInvitation();
          } else {
            await coordinator.declineInvitation();
          }
          expect(coordinator.activeRoom, isNull);
          expect(permissions, when == 'permissions' ? 1 : 0);
          expect(relay.sent.length, when == 'allowed' ? 1 : 0);
        });
      }

      test('a policy change during session setup stops transport', () async {
        final relay = _Capture(
            b,
            CallSignalCipher(b.manager, (peer) async {
              otherBlocks.add('carol');
              return a.bundle(peer);
            }));
        addTearDown(relay.dispose);
        await expectLater(
            relay.sendCallSignal(
                recipient: 'alice',
                plaintext: b.signed('group-invite', 'alice', members: mesh),
                stillAllowed: () async => otherBlocks.isEmpty),
            throwsStateError);
        expect(otherBlocks, contains('carol'));
        expect(relay.sent, isEmpty);
      });

      test(
          'missing and stale rosters defer without losing the consumed message; one dispatch',
          () async {
        expect(await process(background: true),
            GroupInviteStatus.waitingForMembers);
        expect(await ackEligible(), isFalse);
        expect(b.storage.callInvites.contains(envelope.deliveryToken), isTrue);
        await roster();
        await b.storage.chatDao.addGroupMember('hidden-chat', 'eve');
        expect(await process(background: false),
            GroupInviteStatus.waitingForMembers);
        expect(received, isEmpty);
        expect(await ackEligible(), isFalse);
        await b.storage.chatDao.removeGroupMember('hidden-chat', 'eve');
        expect(await process(background: true),
            GroupInviteStatus.awaitingForeground);
        expect(await ackEligible(), isFalse);
        expect(await process(background: false), GroupInviteStatus.processed);
        expect(await ackEligible(), isTrue);
        expect(b.storage.callInvites.contains(envelope.deliveryToken), isFalse);
        await process(background: false);
        expect(received, ['native', 'foreground']);
        final next = await ab.seal('bob', a.signed('offer', 'bob'));
        expect(await ba.open('alice', next), contains('offer'));
      });
      test(
          'listener retries after roster update and only acknowledges after dispatch',
          () async {
        expect(await process(background: true),
            GroupInviteStatus.waitingForMembers);
        final relay = _DeliveryRelay(b, ba);
        final container = ProviderContainer(overrides: [
          databaseProvider.overrideWithValue(b.storage),
          localNicknameProvider.overrideWith((ref) =>
              LocalNicknameController(_Keys(), relay)
                ..restoreBackgroundIdentity('bob')),
          blockedUsersProvider.overrideWith((ref) async => <String>{}),
          chatRepositoryProvider.overrideWithValue(_NoChat()),
          relayClientProvider.overrideWithValue(relay),
        ]);
        addTearDown(() async {
          container.dispose();
          await relay.deliveries.close();
          await relay.dispose();
        });
        final signals = container.read(callSignalRouterProvider).incoming;
        final routed = signals.first.timeout(const Duration(seconds: 6));
        container.read(relayListenerProvider);
        relay.deliveries.add(RelayDelivery(
            bytes: envelope.encode(), deliveryId: 19, senderNickname: 'alice'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(relay.acknowledged.isCompleted, isFalse);
        expect(await ackEligible(), isFalse);
        await roster();
        final signal = await routed;
        expect(signal.type, 'group-invite');
        expect(signal.payload['signature'], isNotEmpty);
        expect(
            await relay.acknowledged.future.timeout(const Duration(seconds: 2)),
            19);
        expect(await ackEligible(), isTrue);
        expect(b.storage.callInvites.contains(envelope.deliveryToken), isFalse);
      });
      for (final swept in [false, true]) {
        test(
            'expired handoff is terminal with no reopen or ring (swept=$swept)',
            () async {
          expect(await process(background: true),
              GroupInviteStatus.waitingForMembers);
          b.storage.db.execute('UPDATE call_invite_cache SET expires=0');
          if (swept) b.storage.callInvites.sweep();
          await roster();
          expect(await process(background: false), GroupInviteStatus.processed);
          expect(await ackEligible(), isTrue);
          expect(received, isEmpty);
          expect(
              b.storage.db.select('SELECT * FROM call_invite_cache'), isEmpty);
        });
      }
      test('foreground routing error keeps signed copy until successful retry',
          () async {
        await roster();
        await expectLater(
            process(background: false, failDispatch: true), throwsStateError);
        expect(await ackEligible(), isFalse);
        expect(await process(background: false), GroupInviteStatus.processed);
        expect(received, ['foreground']);
      });
      for (final deny in [
        'blocked',
        'changed key',
        'wrong recipient',
        'expired',
        'bad signature'
      ]) {
        test('reject $deny without presenting or retaining an invitation',
            () async {
          if (deny == 'wrong recipient') {
            await prepare(a.signed('group-invite', 'eve'));
          }
          if (deny == 'expired') {
            await prepare(a.signed('group-invite', 'bob',
                sentAt: DateTime.now().millisecondsSinceEpoch - 46000));
          }
          if (deny == 'bad signature') {
            final signed = a.signed('group-invite', 'bob');
            await prepare(utf8.encode(utf8
                .decode(signed)
                .replaceFirst('"kind":"voice"', '"kind":"video"')));
          }
          if (deny == 'blocked' || deny == 'changed key') {
            expect(await process(background: true),
                GroupInviteStatus.waitingForMembers);
            blocked = deny == 'blocked';
            if (!blocked) {
              b.storage.contactTrust.allows('alice', 1,
                  generateIdentityKeyPair().getPublicKey().serialize(),
                  sending: false);
            }
          }
          await roster();
          expect(await process(background: false), GroupInviteStatus.processed);
          expect(received, isEmpty);
          expect(await ackEligible(), isTrue);
          expect(
              b.storage.db.select('SELECT * FROM call_invite_cache'), isEmpty);
        });
      }
    });
  });
}
