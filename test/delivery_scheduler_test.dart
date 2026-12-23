import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/network/delivery_scheduler.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a blocked chat does not delay calls and both lanes stay ordered', () async {
    final scheduler = DeliveryScheduler();
    final gate = Completer<void>();
    final log = <int>[];
    final slow = scheduler.add(call: false, process: () async {
      await gate.future;
      log.add(1);
    });
    final text = scheduler.add(call: false, process: () async { log.add(2); });
    await Future.wait([
      for (final n in [3, 4])
        scheduler.add(call: true, process: () async { log.add(n); }),
    ]).timeout(const Duration(seconds: 2));
    expect(log, [3, 4]);
    gate.complete();
    await Future.wait([slow, text]);
    expect(log, [3, 4, 1, 2]);
  });

  test('failure does not poison later deliveries', () async {
    final scheduler = DeliveryScheduler();
    await expectLater(scheduler.add(call: true, process: () async {
      throw StateError('failed');
    }), throwsStateError);
    await scheduler.add(call: true, process: () async {});
  });

  test('only complete V1 call frames select the independent queue', () {
    Uint8List frame(int version) => Envelope(
      envelopeVersion: version,
      ciphertextType: version == 2 ? 2 : null,
      deliveryToken: Uint8List(16),
      recipientRoute: 'alice',
      ciphertext: Uint8List.fromList(utf8.encode('STELLAR_CALL_V1:{}')),
    ).encode();
    final bytes = frame(1);
    expect(DeliveryScheduler.isCall(bytes), isTrue);
    expect(DeliveryScheduler.isCall(frame(2)), isFalse);
    for (var i = 0; i < bytes.length; i++) {
      expect(DeliveryScheduler.isCall(bytes.sublist(0, i)), isFalse);
    }
    bytes[6] = 255;
    expect(DeliveryScheduler.isCall(bytes), isFalse);
  });

  test('SQLite transport partitions are disjoint at the upload boundary', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    db.execute('CREATE TABLE transport_outbox (transport_id TEXT, '
        'envelope_bytes BLOB, next_attempt_at INTEGER, state TEXT, created_at INTEGER)');
    for (final n in [7, 8, 9]) {
      db.execute("INSERT INTO transport_outbox VALUES(?,?,0,'pending',0)",
          [n.toString(), Uint8List(n)]);
    }
    final dao = TransportOutboxDao(db);
    final small = await dao.due(uploads: false, directLimit: 8);
    final big = await dao.due(uploads: true, directLimit: 8);
    expect(small.map((row) => row['transport_id']), ['7','8']);
    expect(big.single['transport_id'], '9');
    expect((await dao.due()).length, 3);
  });
}
