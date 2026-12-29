import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/network/envelope.dart';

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
      var allowed = stop != 'beforeStart';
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

        ws.listen((m) {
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
              if (stop == 'beforeFirstChunk') allowed = false;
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
              allowed = false;
            }
            ack('chunk', {'index': index, 'receivedBytes': total});
          }
        });
        ws.add('STELLAR_RELAY_AUTH_CHALLENGE_V1:synthetic-session');
      });
      await client.connect(peer: 'local_test');
      final send = client.sendWithReceipt(
          receiptId: 'test-receipt',
          envelopeBytes: bytes,
          canContinue: () async {
            await Future<void>.delayed(Duration.zero);
            return allowed;
          });
      if (stop == 'normal') {
        await send;
        expect(total, bytes.length);
        expect(commits, 1);
      } else {
        await expectLater(send, throwsStateError);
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
