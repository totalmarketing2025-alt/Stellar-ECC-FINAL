import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/storage/database.dart';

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
}
