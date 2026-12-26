import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';

class _SessionIdentity extends Fake implements StellarIdentityKeyStore {
  final _pair = generateIdentityKeyPair();

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _pair;

  @override
  Future<int> getLocalRegistrationId() async => 42;
}

void main() {
  const peer = 'local_test';
  const timeout = Duration(seconds: 5);
  late HttpServer server;
  late RelayClient client;
  final sockets = <WebSocket>[];
  final connectedPeers = <String?>[];
  var readyCount = 0;

  Future<void> wake({bool power = true, String account = peer}) =>
      client.resumeWindowsRelay(peer: account, powerResume: power);

  setUp(() async {
    readyCount = 0;
    sockets.clear();
    connectedPeers.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      connectedPeers.add(request.uri.queryParameters['peer']);
      final challenge = 'local-session-${sockets.length}';
      socket.listen((frame) {
        const prefix = 'STELLAR_RELAY_AUTH_RESPONSE_V1:';
        if (frame is! String || !frame.startsWith(prefix)) return;
        final response = jsonDecode(frame.substring(prefix.length)) as Map;
        expect(response['challenge'], challenge);
        expect(response['registrationId'], 42);
        expect(response['signature'], isNotEmpty);
        socket.add('STELLAR_RELAY_AUTH_OK_V1');
      });
      socket.add('STELLAR_RELAY_AUTH_CHALLENGE_V1:$challenge');
    });
    client = RelayClient(
      relayUrl: 'ws://127.0.0.1:${server.port}/v1/connect',
      identityStore: _SessionIdentity(),
    )..onReady = () async {
        readyCount++;
      };
  });

  tearDown(() async {
    await client.dispose();
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  });

  Future<RelayDelivery> receive(int id) {
    final next = client.incomingDelivery.first.timeout(timeout);
    sockets.last
      ..add('STELLAR_RELAY_DELIVERY_V1:$id')
      ..add(<int>[id]);
    return next;
  }

  test('power wake renews one socket and preserves the delivery account', () async {
    await client.connect(peer: peer);
    final before = await receive(1);
    await wake(power: false);
    await wake(account: 'other_account');
    expect(connectedPeers, [peer]);

    await Future.wait([wake(), wake(), wake(power: false)]);
    await wake();
    await wake(power: false);
    final after = await receive(2);
    expect(after.deliveryId, 2);
    expect(after.bytes, [2]);
    expect(client.ownsDelivery(before), isTrue);
    expect(client.ownsDelivery(after), isTrue);
    expect(client.isConnected, isTrue);
    expect(connectedPeers, [peer, peer]);
    expect(readyCount, 2);
  });

  test('neither tray restore nor wake reopens a logged-out session', () async {
    await wake();
    expect(connectedPeers, isEmpty);
    await client.connect(peer: peer);
    final old = await receive(1);
    await client.disconnect();
    await wake();
    await wake(power: false);
    // Include the first reconnect timer interval in the observation.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(client.isConnected, isFalse);
    expect(client.ownsDelivery(old), isFalse);
    expect(connectedPeers, [peer]);
    expect(readyCount, 1);
  });
}
