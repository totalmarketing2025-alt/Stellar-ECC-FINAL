import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';

class _FixtureStore extends Fake implements StellarIdentityKeyStore {}

void main() {
  late Database first;
  late Database second;
  late Directory dir;
  final token = Uint8List.fromList([9, 8, 7]);
  setUp(() {
    dir = Directory.systemTemp.createTempSync('stellar_delivery_');
    final path = '${dir.path}/test.sqlite';
    first = sqlite3.open(path);
    second = sqlite3.open(path);
    first.execute('CREATE TABLE processed_envelope (delivery_token BLOB PRIMARY KEY, processed_at INTEGER)');
    MessageDao.createDeliveryClaims(first);
    MessageDao.createDeliveryClaims(second);
  });
  tearDown(() {
    first.dispose();
    second.dispose();
    dir.deleteSync(recursive: true);
  });

  test('two engines sharing an inbox apply a token exactly once', () async {
    final a = MessageDao(first);
    final b = MessageDao(second);
    final gate = Completer<void>();
    var count = 0;
    final foreground = a.processDeliveryOnce(token, () async {
      count++;
      await gate.future;
      await a.markEnvelopeProcessed(token);
    });
    final background = b.processDeliveryOnce(token, () async {
      count++;
      await b.markEnvelopeProcessed(token);
    });
    gate.complete();
    await Future.wait([foreground, background]);
    expect(count, 1);
    expect(await b.isProcessedEnvelope(token), isTrue);
    expect(first.select('SELECT * FROM delivery_claim'), isEmpty);
  });

  test('failed processing releases the token and cannot authorize ACK', () async {
    final a = MessageDao(first);
    final b = MessageDao(second);
    await expectLater(a.processDeliveryOnce(token, () async {}), throwsStateError);
    expect(await b.isProcessedEnvelope(token), isFalse);
    await b.processDeliveryOnce(token, () => b.markEnvelopeProcessed(token));
    expect(await a.isProcessedEnvelope(token), isTrue);
  });

  test('expired claim after process death does not block replay', () async {
    first.execute("INSERT INTO delivery_claim VALUES (?, 'old', 1)", [token]);
    final b = MessageDao(second);
    await b.processDeliveryOnce(token, () => b.markEnvelopeProcessed(token));
    expect(await b.isProcessedEnvelope(token), isTrue);
  });
  test('relay preserves legacy and inbox IDs, joins ACKs and fences logout', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <String>[];
    const largeId = (1 << 42) + 1;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((frame) {
        if (frame is! String || !frame.startsWith('STELLAR_RELAY_ACK_V1:')) return;
        seen.add(frame);
        socket.add(frame.replaceFirst('ACK_V1:', 'ACK_OK_V1:'));
      });
      socket.add('STELLAR_RELAY_AUTH_OK_V1');
      socket.add('STELLAR_RELAY_DELIVERY_V1:1');
      socket.add('STELLAR_RELAY_SENDER_V1:alice');
      socket.add(Uint8List.fromList([8]));
      socket.add('STELLAR_RELAY_DELIVERY_V1:$largeId');
      socket.add('STELLAR_RELAY_SENDER_V1:bob');
      for (var i = 0; i < 2; i++) {
        socket.add('STELLAR_RELAY_CHUNK_V1:$largeId:$i:2');
        socket.add(Uint8List.fromList([i]));
      }
    });
    final client = RelayClient(
      relayUrl: 'ws://127.0.0.1:${server.port}/v1/connect',
      identityStore: _FixtureStore(),
    );
    addTearDown(() async {
      await client.dispose();
      await server.close(force: true);
    });
    final incoming = client.incomingDelivery.take(2).toList();
    await client.connect(peer: 'reader');
    final frames = await incoming.timeout(const Duration(seconds: 5));
    expect(frames.first.deliveryId, 1);
    expect(frames.last.deliveryId, largeId);
    expect(frames.last.senderNickname, 'bob');
    expect(frames.last.bytes, [0, 1]);
    await client.acknowledgeDelivery(1);
    await Future.wait([
      client.acknowledgeDelivery(largeId),
      client.acknowledgeDelivery(largeId),
    ]);
    expect(seen, ['STELLAR_RELAY_ACK_V1:1', 'STELLAR_RELAY_ACK_V1:$largeId']);
    expect(client.ownsDelivery(frames.last), isTrue);
    await client.disconnect();
    expect(client.ownsDelivery(frames.last), isFalse);
  });
}
