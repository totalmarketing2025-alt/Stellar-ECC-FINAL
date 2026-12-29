import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/crypto/contact_code.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/directory_user_bundle.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/providers.dart';
import 'package:stellar_ecc/presentation/screens/security/contact_verification_screen.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';

class _Database extends Fake implements StellarDatabase {
  _Database(this.contactTrust);
  @override
  final ContactTrust contactTrust;
}

class _Keys extends Fake implements PlatformKeyStore {
  final identity = generateIdentityKeyPair();
  @override
  Future<Uint8List?> readSecret(String key) async => identity.serialize();
}

class _Relay extends Fake implements RelayClient {}

class _Directory extends Fake implements DirectoryClient {
  int requests = 0;
  @override
  Future<DirectoryUserBundle> lookupBundle(String nickname) async {
    requests++;
    throw StateError('internal test diagnostic');
  }
}

// ContactCode is computed in a real isolate. Give it wall-clock time to
// return while keeping animations under the control of the widget tester.
Future<void> _waitForCode(WidgetTester tester) async {
  final elapsed = Stopwatch()..start();
  while (find.byType(QrImageView).evaluate().isEmpty &&
      elapsed.elapsed < const Duration(seconds: 8)) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(find.byType(QrImageView), findsOneWidget);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String text) async {
  final target = find.text(text);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  late ContactTrust trust;
  late _Keys keys;
  late _Directory directory;
  late Uint8List peer;
  void prepare(Database sql) {
    addTearDown(sql.dispose);
    sql.execute('CREATE TABLE trusted_identity (name TEXT, device_id INTEGER, '
        'key_bytes BLOB, PRIMARY KEY(name,device_id))');
    ContactTrust.migrate(sql);
    trust = ContactTrust(sql);
  }

  setUp(() {
    prepare(sqlite3.openInMemory());
    keys = _Keys();
    directory = _Directory();
    peer = generateIdentityKeyPair().getPublicKey().serialize();
  });

  Future<void> open(WidgetTester tester,
      {bool unlocked = true, bool allowCamera = false}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(_Database(trust)),
        platformKeyStoreProvider.overrideWithValue(keys),
        directoryClientProvider.overrideWithValue(directory),
        localNicknameProvider.overrideWith((ref) =>
            LocalNicknameController(keys, _Relay())
              ..restoreBackgroundIdentity('alice')),
        isUnlockedProvider.overrideWith((ref) => unlocked),
      ],
      child: MaterialApp(
        home: ContactVerificationScreen(
            peer: 'bob', device: 1, allowCamera: allowCamera),
      ),
    ));
    await tester.pump();
  }

  testWidgets('manual comparison is local and requires explicit confirmation',
      (tester) async {
    trust.pin('bob', 1, peer);
    await open(tester);
    await _waitForCode(tester);
    final digits =
        tester.widget<SelectableText>(find.byType(SelectableText)).data!;
    expect(digits.replaceAll(RegExp(r'\s'), ''), matches(RegExp(r'^\d{60}$')));
    expect(find.text('Scan contact QR'), findsNothing);
    expect(find.text('Verified on this device'), findsNothing);
    await _tap(tester, 'Both numbers match');
    expect(
        find.text('I compared all 60 digits and they match.'), findsOneWidget);
    await _tap(tester, 'Cancel');
    expect(trust.read('bob', 1)!.verifiedLocal, isNull);
    await _tap(tester, 'Both numbers match');
    await tester.tap(find.widgetWithText(FilledButton, 'Confirm verification'));
    await tester.pump();
    await _waitForCode(tester);
    expect(
        trust
            .read('bob', 1)!
            .verifiedFor(keys.identity.getPublicKey().serialize()),
        isTrue);
    expect(find.text('Verified on this device'), findsWidgets);
    expect(find.text('Both numbers match'), findsNothing);
    expect(directory.requests, 0);
  });

  testWidgets('a key change during confirmation keeps sending paused',
      (tester) async {
    trust.pin('bob', 1, peer);
    await open(tester);
    await _waitForCode(tester);
    await _tap(tester, 'Both numbers match');
    final replacement = generateIdentityKeyPair().getPublicKey().serialize();
    trust.recordDirectoryKey('bob', 1, replacement);
    await tester.tap(find.widgetWithText(FilledButton, 'Confirm verification'));
    await tester.pump();
    await _waitForCode(tester);
    expect(
        find.text('The keys changed. Compare the new code.'), findsOneWidget);
    expect(
        find.text('The key changed. Sending is paused until you verify again.'),
        findsOneWidget);
    expect(find.text('Verified on this device'), findsNothing);
    expect(trust.read('bob', 1)!.pinned, peer);
    expect(trust.read('bob', 1)!.candidate, replacement);
    expect(trust.allows('bob', 1, peer, sending: true), isFalse);
  });

  String digits(WidgetTester tester) =>
      tester.widget<SelectableText>(find.byType(SelectableText)).data!;

  Future<void> openVerified(WidgetTester tester) async {
    trust.pin('bob', 1, peer);
    expect(
        trust.confirm(
            trust.read('bob', 1)!, keys.identity.getPublicKey().serialize()),
        isTrue);
    await open(tester);
    await _waitForCode(tester);
    expect(find.text('Verified on this device'), findsOneWidget);
  }

  testWidgets(
      'a local change removes the old verified label and QR immediately',
      (tester) async {
    await openVerified(tester);
    final previous = digits(tester);
    final qr = tester.element(find.byType(QrImageView));
    trust.recordDirectoryKey('carol', 1, peer);
    await tester.pump();
    await tester.pump();
    expect(tester.element(find.byType(QrImageView)), same(qr));
    final replacement = generateIdentityKeyPair().getPublicKey().serialize();
    trust.recordDirectoryKey('bob', 1, replacement);
    await tester.pump();
    await tester.pump();
    expect(find.text('Verified on this device'), findsNothing);
    expect(qr.mounted, isFalse);
    await _waitForCode(tester);
    expect(find.textContaining('The key changed.'), findsOneWidget);
    expect(digits(tester), isNot(previous));
    expect(find.text('Both numbers match'), findsOneWidget);
    expect(trust.read('bob', 1)!.pinned, peer);
    expect(directory.requests, 0);
  });

  testWidgets('a second connection refreshes on resume and while visible',
      (tester) async {
    final dir = Directory.systemTemp.createTempSync('stellar-public-keys-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/contacts.db';
    prepare(sqlite3.open(file));
    final second = sqlite3.open(file);
    addTearDown(second.dispose);
    final background = ContactTrust(second);
    await openVerified(tester);
    final previous = digits(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    background.recordDirectoryKey(
        'bob', 1, generateIdentityKeyPair().getPublicKey().serialize());
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.text('Verified on this device'), findsNothing);
    await _waitForCode(tester);
    final firstChange = digits(tester);
    expect(firstChange, isNot(previous));
    background.recordDirectoryKey(
        'bob', 1, generateIdentityKeyPair().getPublicKey().serialize());
    await tester.pump(const Duration(seconds: 3));
    await _waitForCode(tester);
    expect(digits(tester), isNot(firstChange));
    expect(find.textContaining('The key changed.'), findsOneWidget);
    expect(trust.allows('bob', 1, peer, sending: true), isFalse);
    expect(directory.requests, 0);
  });

  testWidgets(
      'a stale confirmation dialog closes without approving the new key',
      (tester) async {
    trust.pin('bob', 1, peer);
    await open(tester);
    await _waitForCode(tester);
    await _tap(tester, 'Both numbers match');
    trust.recordDirectoryKey(
        'bob', 1, generateIdentityKeyPair().getPublicKey().serialize());
    await tester.pump();
    await tester.pump();
    await _waitForCode(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Verified on this device'), findsNothing);
    expect(trust.read('bob', 1)!.pinned, peer);
    expect(trust.read('bob', 1)!.verifiedLocal, isNull);
    expect(directory.requests, 0);
  });

  testWidgets('switching local identity invalidates an open confirmation',
      (tester) async {
    trust.pin('bob', 1, peer);
    await open(tester);
    await _waitForCode(tester);
    final previous = digits(tester);
    await _tap(tester, 'Both numbers match');
    final scope = ProviderScope.containerOf(
        tester.element(find.byType(ContactVerificationScreen)),
        listen: false);
    scope
        .read(localNicknameProvider.notifier)
        .restoreBackgroundIdentity('charlie');
    await tester.pump();
    await _waitForCode(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(digits(tester), isNot(previous));
    expect(trust.read('bob', 1)!.verifiedLocal, isNull);
    expect(directory.requests, 0);
  });

  testWidgets('no pin or failed directory check cannot show a verified code',
      (tester) async {
    await open(tester);
    await tester.pumpAndSettle();
    expect(find.text('Exchange an encrypted message first.'), findsOneWidget);
    expect(directory.requests, 0);
    await _tap(tester, 'Check the current key');
    expect(directory.requests, 1);
    expect(find.textContaining('internal test diagnostic'), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text('Both numbers match'), findsNothing);
    expect(trust.read('bob', 1), isNull);
  });

  testWidgets('a locked account hides contact details and all actions',
      (tester) async {
    await open(tester, unlocked: false);
    expect(find.text('@bob'), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text('Check the current key'), findsNothing);
    expect(directory.requests, 0);
  });

  testWidgets('scanning verifies only the selected contact’s matching code',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = 'dev.steenbakker.mobile_scanner/scanner';
    messenger.setMockMethodCallHandler(
        const MethodChannel('$channel/event'), (call) async => null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('$channel/method'),
        (call) async => switch (call.method) {
              'state' => 1,
              'start' => {
                  'textureId': 1,
                  'size': {'width': 640.0, 'height': 480.0},
                },
              _ => null,
            });
    trust.pin('bob', 1, peer);
    await open(tester, allowCamera: true);
    await _waitForCode(tester);
    final local = keys.identity.getPublicKey().serialize();
    Future<void> scan(String name) async {
      final code = ContactCode.create(
          localName: name,
          localKey: peer,
          peerName: 'alice',
          peerKey: local,
          peerDevice: 1);
      await _tap(tester, 'Scan contact QR');
      final camera = tester.widget<MobileScanner>(find.byType(MobileScanner));
      camera.onDetect!(BarcodeCapture(barcodes: [
        Barcode(format: BarcodeFormat.qrCode, rawValue: code.qr),
      ]));
      await tester.pump();
    }

    await scan('other');
    await tester.pumpAndSettle();
    expect(find.textContaining('Numbers do not match.'), findsOneWidget);
    expect(trust.read('bob', 1)!.verifiedLocal, isNull);
    await scan('bob');
    await _waitForCode(tester);
    expect(trust.read('bob', 1)!.verifiedFor(local), isTrue);
    expect(find.text('Both numbers match'), findsNothing);

    // A key change while the camera is waiting invalidates the scan.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await _tap(tester, 'Scan contact QR');
    expect(find.byType(MobileScanner), findsOneWidget);
    trust.recordDirectoryKey(
        'bob', 1, generateIdentityKeyPair().getPublicKey().serialize());
    await tester.pump();
    await tester.pump();
    await _waitForCode(tester);
    expect(find.byType(MobileScanner), findsNothing);
    expect(find.text('Verified on this device'), findsNothing);
    expect(find.textContaining('The key changed.'), findsOneWidget);
    expect(trust.read('bob', 1)!.verifiedLocal, isNull);
    expect(directory.requests, 0);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));
}
