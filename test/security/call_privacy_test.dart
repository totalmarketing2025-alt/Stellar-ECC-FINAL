import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_privacy.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/presentation/widgets/call_privacy_settings.dart';

class _MemoryStore extends PlatformKeyStore {
  Uint8List? data;
  bool unavailable = false;
  bool ignoreWrites = false;

  @override
  Future<Uint8List?> readSecret(String key) async {
    if (unavailable) throw StateError('Unavailable');
    return data;
  }

  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    if (!ignoreWrites) data = value;
  }
}

void main() {
  const servers = [
    {'urls': 'stun:example.test:3478'},
    {
      'urls': [
        'stun:example.test:3478',
        'turn:example.test:3478?transport=udp',
        'turns:example.test:443?transport=tcp',
      ],
      'url': 'stun:example.test',
      'username': 'temporary',
      'credential': 'test',
    },
    {'urls': 'turn:invalid.test:3478'},
  ];
  const relay = 'candidate:1 1 udp 10 192.0.2.8 12345 typ relay '
      'raddr 198.51.100.1 rport 34567 generation 0 ufrag abcd';
  const initial = 'v=0\r\no=- 4 2 IN IP4 127.0.0.1\r\nc=IN IP4 0.0.0.0\r\n';

  test('new installs opt in, settings persist and storage errors propagate',
      () async {
    final store = _MemoryStore();
    final privacy = CallPrivacy(store: store);
    expect(await privacy.readEnabled(), isFalse);
    await privacy.setEnabled(true);
    expect(await CallPrivacy(store: store).readEnabled(), isTrue);
    store.ignoreWrites = true;
    await expectLater(privacy.setEnabled(false), throwsStateError);
    expect(await privacy.readEnabled(), isTrue);
    store.data = Uint8List.fromList([2]);
    await expectLater(privacy.readEnabled(), throwsStateError);
    store.unavailable = true;
    await expectLater(privacy.readEnabled(), throwsStateError);
  });

  test(
      'open mode preserves ICE servers, private mode uses only authenticated relays',
      () {
    final standard = CallPrivacy.iceConfiguration(servers, relayOnly: false);
    expect(standard, {'iceServers': servers});
    final config = CallPrivacy.iceConfiguration(servers, relayOnly: true);
    expect(config['iceTransportPolicy'], 'relay');
    final many = CallPrivacy.iceConfiguration(
      List.filled(12, servers[1]),
      relayOnly: true,
    );
    expect(many['iceServers'], hasLength(8));
    expect(config['iceServers'], [
      for (final url in [
        'turn:example.test:3478?transport=udp',
        'turns:example.test:443?transport=tcp',
      ])
        {'urls': url, 'username': 'temporary', 'credential': 'test'},
    ]);
  });

  test('private mode never falls back to STUN or uncredentialed relays', () {
    for (final bad in [
      [],
      [servers.first, servers.last],
      [
        {'urls': 'turn:example.test:0', 'username': 'a', 'credential': 'b'}
      ],
      [
        {'urls': 'turn:example.test', 'username': 'a', 'credential': ' '}
      ],
      [
        {'urls': 'https://example.test', 'username': 'a', 'credential': 'b'}
      ],
    ]) {
      expect(() => CallPrivacy.iceConfiguration(bad, relayOnly: true),
          throwsStateError);
    }
  });

  test('drops host, server-reflexive, peer-reflexive and malformed candidates',
      () {
    expect(
        () => CallPrivacy.protectOutgoing({
              'sdp': initial,
              'candidate': {'candidate': relay},
            }),
        throwsFormatException);
    for (final type in [
      'host',
      'srflx',
      'prflx',
      'unknown',
      'host typ relay'
    ]) {
      final candidate = 'candidate:1 1 udp 11 192.0.2.4 4567 typ $type';
      expect(
          CallPrivacy.protectOutgoing({
            'candidate': {'candidate': candidate}
          }),
          isNull);
      expect(
          () => CallPrivacy.protectOutgoing(
              {'sdp': '${initial}a=$candidate\r\n'}),
          throwsFormatException);
    }
  });

  test('trickle, renegotiation and ICE restart retain only relay addresses',
      () {
    final safe = CallPrivacy.protectOutgoing({
      'candidate': {'candidate': relay, 'sdpMid': '0', 'sdpMLineIndex': 0},
      'restartId': 'restart1',
    })!;
    expect(safe['restartId'], 'restart1');
    expect(safe['candidate']['sdpMid'], '0');
    expect(safe['candidate']['candidate'],
        contains('typ relay raddr 0.0.0.0 rport 0'));
    expect(safe.toString(), isNot(contains('198.51.100.1')));
    expect(CallPrivacy.protectOutgoing({'sdp': initial})!['sdp'], initial);
    final description = CallPrivacy.protectOutgoing({
      'sdp': '${initial}c=IN IP4 192.0.2.8\r\na=$relay\r\n',
    })!;
    expect(description['sdp'], isNot(contains('198.51.100.1')));
    expect(description['sdp'], contains('192.0.2.8'));
    for (final unsafe in [
      'c=IN IP4 198.51.100.1',
      'a=rtcp:1234 IN IP6 2001:db8::1',
      'a=remote-candidates:1 192.0.2.2 1234',
    ]) {
      expect(() => CallPrivacy.protectOutgoing({'sdp': '$initial$unsafe\r\n'}),
          throwsFormatException);
    }
  });

  testWidgets('switch reflects saved state, not a failed write',
      (tester) async {
    final store = _MemoryStore();
    final privacy = CallPrivacy(store: store);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CallPrivacySettings(privacy: privacy))));
    await tester.pumpAndSettle();
    final toggle = find.byType(SwitchListTile);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(await privacy.readEnabled(), isTrue);
    store.ignoreWrites = true;
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(find.textContaining('Try again.'), findsOneWidget);
  });
}
