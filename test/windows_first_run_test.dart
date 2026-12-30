import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/theme/stellar_theme.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/app_lock_setup_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/choose_nickname_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/identity_creation_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/recovery_setup_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/welcome_screen.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';

class _Store extends Fake implements PlatformKeyStore {
  final secrets = <String, Uint8List>{};
  int writes = 0;
  @override
  Future<Uint8List?> readSecret(String key) async => secrets[key];
  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    secrets[key] = value;
  }
  @override
  Future<void> setPin(String pin) async {
    if (++writes == 1) throw StateError('Transient storage error');
  }
}

class _Identity extends Fake implements StellarIdentityKeyStore {
  @override
  Future<void> initializeIfAbsent() async {}
}

class _Session extends Fake implements SessionManager {
  @override
  Future<Map<String, dynamic>> buildLocalDirectoryBundle({required String nickname}) async =>
      {'qa': nickname};
  @override
  void markBundlePublished(String nickname) {}
}

class _Directory extends Fake implements DirectoryClient {
  final registrations = <String>[];
  @override
  Future<bool> checkAvailability(String nickname) async => nickname != 'taken';
  @override
  Future<Map<String, dynamic>> register({
    required String nickname,
    required Map<String, dynamic> preKeyBundle,
  }) async {
    registrations.add(nickname);
    return {};
  }
}

class _OfflineRelay extends Fake implements RelayClient {
  final peers = <String>[];
  @override
  Future<void> connect({required String peer}) async {
    peers.add(peer);
    throw StateError('Simulated connection loss after registration');
  }
}

void main() {
  testWidgets('Registration survives relay outage and PIN storage retry', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final directory = _Directory();
    final relay = _OfflineRelay();
    final keys = _Store();
    final values = ProviderContainer(overrides: [
      platformKeyStoreProvider.overrideWithValue(keys),
      identityKeyStoreProvider.overrideWithValue(_Identity()),
      sessionManagerProvider.overrideWithValue(_Session()),
      directoryClientProvider.overrideWithValue(directory),
      relayClientProvider.overrideWithValue(relay),
    ]);
    addTearDown(values.dispose);
    final router = GoRouter(initialLocation: '/welcome', routes: [
      GoRoute(path: '/welcome', builder: (_, __) => const WelcomeScreen()),
      GoRoute(path: '/onboarding/identity', builder: (_, __) => const IdentityCreationScreen()),
      GoRoute(path: '/onboarding/nickname', builder: (_, __) => const ChooseNicknameScreen()),
      GoRoute(path: '/onboarding/recovery', builder: (_, __) => const RecoverySetupScreen()),
      GoRoute(path: '/onboarding/app-lock', builder: (_, __) => const AppLockSetupScreen()),
      GoRoute(path: '/chats', builder: (_, __) => const Scaffold(body: Text('QA inbox'))),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: values,
      child: MaterialApp.router(
        routerConfig: router,
        locale: const Locale('en'),
        theme: StellarTheme.dark(),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
      ),
    ));
    Future<void> tap(Type type) async {
      final button = find.byType(type).last;
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump();
    }
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tap(ElevatedButton);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.byType(ChooseNicknameScreen), findsOneWidget);
    for (final name in ['ab', 'taken']) {
      await tester.enterText(find.byType(TextField), name);
      await tap(ElevatedButton);
      expect(directory.registrations, isEmpty);
      expect(values.read(localNicknameProvider), isNull);
    }
    await tester.enterText(find.byType(TextField), 'qa_name');
    await tap(ElevatedButton);
    expect(directory.registrations, ['qa_name']);
    expect(relay.peers, ['qa_name']);
    expect(values.read(localNicknameProvider), 'qa_name');
    expect(values.read(isUnlockedProvider), isFalse);
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    await tap(TextButton);
    expect(find.byType(AppLockSetupScreen), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '3851');
    await tester.enterText(find.byType(TextField).last, '3852');
    await tap(ElevatedButton);
    expect(keys.writes, 0);
    await tester.enterText(find.byType(TextField).last, '3851');
    await tap(ElevatedButton);
    expect(keys.writes, 1);
    expect(values.read(isUnlockedProvider), isFalse);
    expect(values.read(pinSetupRequiredProvider), isTrue);
    await tap(ElevatedButton);
    expect(keys.writes, 2);
    expect(values.read(isUnlockedProvider), isTrue);
    expect(values.read(pinSetupRequiredProvider), isFalse);
    expect(find.text('QA inbox'), findsOneWidget);
    expect(directory.registrations, hasLength(1));
  });
}
