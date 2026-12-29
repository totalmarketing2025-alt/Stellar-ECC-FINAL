import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/network/outgoing_transport_outbox_service.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/security/blocked_users.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';

class _Keys extends Fake implements PlatformKeyStore {
  final keys = <String, Uint8List>{};
  @override
  Future<Uint8List?> readSecret(String key) async {
    await Future<void>.delayed(Duration.zero);
    return keys[key];
  }

  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    keys[key] = value;
  }
}

class _Db extends Fake implements StellarDatabase {
  _Db() {
    StellarDatabase.migrateTestSchema(raw);
    addTearDown(raw.dispose);
  }
  final raw = sqlite3.openInMemory();
  @override
  late final ContactTrust contactTrust = ContactTrust(raw);
  @override
  late final TransportOutboxDao transportOutboxDao = TransportOutboxDao(raw);
}

class _Identity extends Fake implements StellarIdentityKeyStore {
  final _pair = generateIdentityKeyPair();
  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _pair;
  @override
  Future<int> getLocalRegistrationId() async => 42;
}

// Loopback only. Exercise the actual chunk sender with a synthetic payload
// and withdraw permission at each boundary. A retired upload must never send
// STELLAR_UPLOAD_DONE, even if all chunks are already acknowledged.
void main() {
  for (final stop in [
    'beforeStart',
    'beforeFirstChunk',
    'afterFirstChunk',
    'beforeCommit',
    'normal'
  ]) {
    test('Loopback upload guard $stop', () async {
      final keys = _Keys();
      // Separate engines share the secure store, without a provider cache.
      final mainEngine = BlockedUsers(keys, 'alice');
      final bgEngine = BlockedUsers(keys, 'alice');
      if (stop == 'beforeStart') await mainEngine.change('Bob', true);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      WebSocket? socket;
      final client = RelayClient(
          relayUrl: 'ws://127.0.0.1:${server.port}/v1/connect',
          identityStore: _Identity());
      addTearDown(() async {
        await client.dispose();
        await socket?.close();
        await server.close(force: true);
      });
      final bytes = Envelope(
              deliveryToken: Uint8List(16),
              recipientRoute: 'bob',
              ciphertext: Uint8List(650000),
              envelopeVersion: 2,
              ciphertextType: 3)
          .encode();
      var starts = 0, commits = 0, chunks = 0, total = 0;
      String id = '';
      server.listen((request) async {
        final ws = await WebSocketTransformer.upgrade(request);
        socket = ws;
        void ack(String type, Map<String, dynamic> fields) {
          final ackData = jsonEncode(
              <String, dynamic>{'uploadId': id, 'type': type, ...fields});
          ws.add('STELLAR_UPLOAD_ACK_V1:$ackData');
        }

        ws.listen((m) async {
          if (m is String) {
            if (m.startsWith('STELLAR_RELAY_AUTH_RESPONSE_V1:')) {
              ws.add('STELLAR_RELAY_AUTH_OK_V1');
            } else if (m.startsWith('STELLAR_UPLOAD_START_V1:')) {
              starts++;
              final info =
                  jsonDecode(m.substring('STELLAR_UPLOAD_START_V1:'.length));
              id = info['uploadId'];
              expect(info['recipient'], 'bob');
              expect(info['chunkCount'], 5);
              if (stop == 'beforeFirstChunk') {
                await mainEngine.change('Bob', true);
              }
              ack('started', {});
            } else if (m.startsWith('STELLAR_UPLOAD_DONE_V1:')) {
              commits++;
              ack('done', {'totalBytes': total});
            }
          } else if (m is Uint8List) {
            final index = ByteData.sublistView(m).getUint32(41, Endian.big);
            chunks++;
            total += m.length - 53;
            if ((stop == 'afterFirstChunk' && chunks == 1) ||
                (stop == 'beforeCommit' && total == bytes.length)) {
              await mainEngine.change('Bob', true);
            }
            ack('chunk', {'index': index, 'receivedBytes': total});
          }
        });
        ws.add('STELLAR_RELAY_AUTH_CHALLENGE_V1:synthetic-session');
      });
      await client.connect(peer: 'local_test');

      final db = _Db();
      final dao = db.transportOutboxDao;
      db.raw.execute(
          "INSERT INTO chat(chat_id,chat_type,display_name,created_at,peer_name,peer_device_id) VALUES('test','direct','Bob',1,'bob',1)");
      db.raw.execute(
          "INSERT INTO message(message_id,chat_id,sender_id,sent_at,expires_at,status) VALUES('x','test','alice',0,253402300799,'sending')");
      await dao.enqueue(
          messageId: 'x',
          transportType: 'message_receipt',
          deliveryToken: Uint8List(16),
          recipientRoute: 'bob',
          envelopeBytes: bytes,
          createdAt: 1);
      final service = OutgoingTransportOutboxService(
          db: db,
          relayClient: client,
          onRelaySent: (id) async {
            await dao.delete(id);
          },
          isBlocked: (peer) async => (await bgEngine.read()).contains(peer));
      addTearDown(service.dispose);
      await service.flush();
      if (stop == 'normal') {
        expect(total, bytes.length);
        expect(commits, 1);
        expect(await dao.byId('x'), isNull);
      } else {
        expect(commits, 0);
        final held = await dao.byId('x');
        expect(held?['state'], 'pending');
        expect(held?['envelope_bytes'], bytes);
        // A reconnect while still blocked must not resume the transfer.
        await dao.wakeRetries();
        await service.flush();
        expect(commits, 0);
      }
      expect(starts, stop == 'beforeStart' ? 0 : 1);
      expect(
          chunks,
          {
            'beforeStart': 0,
            'beforeFirstChunk': 0,
            'afterFirstChunk': 1,
            'beforeCommit': 5,
            'normal': 5
          }[stop]);
    }, timeout: const Timeout(Duration(seconds: 15)));
  }
}
