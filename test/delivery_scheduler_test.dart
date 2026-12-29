import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/network/delivery_scheduler.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/network/outgoing_transport_outbox_service.dart';
import 'package:sqlite3/sqlite3.dart';

class _Db extends Fake implements StellarDatabase {
  _Db(this.transportOutboxDao, this.contactTrust);
  @override
  final ContactTrust contactTrust;
  @override
  final TransportOutboxDao transportOutboxDao;
}

class _Relay extends Fake implements RelayClient {
  final started = Completer<void>();
  final unblock = Completer<void>();
  final sent = <String>[];

  @override
  bool supportsSendReceipt(Uint8List envelopeBytes) =>
      envelopeBytes.length <= RelayClient.directEnvelopeMaxBytes;

  @override
  Future<void> sendWithReceipt({
    required String receiptId,
    required Uint8List envelopeBytes,
    void Function(int, int)? onUploadProgress,
    String wakeKind = 'message',
    FutureOr<bool> Function()? canContinue,
  }) async {
    if (receiptId == 'photo') {
      started.complete();
      await unblock.future;
    }
    sent.add(receiptId);
  }
}

void main() {
  test('a text enqueued during an upload completes before the photo', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    StellarDatabase.migrateTestSchema(db);
    db.execute("INSERT INTO chat(chat_id,chat_type,display_name,created_at,peer_name,peer_device_id) VALUES('test','direct','Bob',1,'bob',1)");
    void enqueue(String id, int size) {
      db.execute("INSERT INTO message(message_id,chat_id,sender_id,sent_at,expires_at,status) VALUES(?,'test','alice',0,253402300799,'sending')",[id]);
      db.execute("INSERT INTO transport_outbox (transport_id,message_id,transport_type,delivery_token,recipient_route,envelope_bytes,next_attempt_at,state,created_at) VALUES(?,?,'message_receipt',?,'bob',?,0,'pending',0)",
          [id, id, Uint8List(16), Uint8List(size)]);
    }
    final dao = TransportOutboxDao(db);
    final relay = _Relay();
    final textSent = Completer<void>();
    final service = OutgoingTransportOutboxService(
      db: _Db(dao, ContactTrust(db)),
      relayClient: relay,
      onRelaySent: (id) async {
        await dao.delete(id);
        if (id == 'text') textSent.complete();
      },
    );
    addTearDown(service.dispose);
    enqueue('photo', RelayClient.directEnvelopeMaxBytes + 1);
    final first = service.flush();
    await relay.started.future.timeout(const Duration(seconds: 3));
    enqueue('text', 64);
    final next = service.flush();
    try {
      await textSent.future.timeout(const Duration(seconds: 3));
      expect(relay.sent, ['text']);
    } finally {
      relay.unblock.complete();
      await Future.wait([first, next]);
    }
    expect(relay.sent, ['text', 'photo']);
    expect(await dao.due(), isEmpty);
  });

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

  test('sender lookup stays scoped to the correct device and visible chat', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);
    db.execute('CREATE TABLE chat (chat_id TEXT, chat_type TEXT, '
        'peer_name TEXT, peer_device_id INTEGER, is_hidden INTEGER)');
    db.execute("INSERT INTO chat VALUES ('first','direct','alice',1,0),"
        "('other','direct','alice',2,0), ('hidden','direct','alice',1,1),"
        "('group','group','alice',1,0)");
    final dao = ChatDao(db);
    expect(await dao.directIdForDevice('alice', 1), 'first');
    expect(await dao.directIdForDevice('alice', 2), 'other');
    expect(await dao.directIdForDevice('alice', 3), isNull);
  });
}
