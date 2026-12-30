import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:local_auth/local_auth.dart';
import 'package:stellar_ecc/app/router.dart';
import 'package:stellar_ecc/core/calls/call_coordinator.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';
import 'package:stellar_ecc/presentation/state/app_lock_controller.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';

class _Keys extends Fake implements PlatformKeyStore {
  bool enabled = true;
  bool pin = false;

  @override
  Future<Uint8List?> readSecret(String key) async {
    if (key == 'stellar.local_nickname') return Uint8List.fromList('qa'.codeUnits);
    if (key == 'stellar.biometric_lock_enabled' && enabled) {
      return Uint8List.fromList([1]);
    }
    return null;
  }

  @override
  Future<bool> hasPin() async => pin;

  @override
  Future<bool> verifyPin(String value) async => pin && value == '4291';

  @override
  Future<void> resetPinFailedAttempts() async {}
}

class _Relay extends Fake implements RelayClient {
  @override
  Future<void> connect({required String peer}) async {}
}

class _Identity extends Fake implements StellarIdentityKeyStore {
  @override
  Future<void> initializeIfAbsent() async {}
}

class _Calls extends Fake implements CallCoordinator {
  @override
  CallSession? get activeSession => null;
  @override
  CallSignal? get incomingOffer => null;
  @override
  CallSignal? get lastSignal => null;
}

class _Prompt extends Fake implements LocalAuthentication {
  final requests = <Completer<bool>>[];

  @override
  Future<bool> authenticate({
    required String localizedReason,
    Iterable<Object> authMessages = const [],
    AuthenticationOptions options = const AuthenticationOptions(),
  }) {
    final result = Completer<bool>();
    requests.add(result);
    return result.future;
  }
}

// Exercise the production controller, including its secure-store checks.
// Only the OS prompt and the platform selection are simulated.
class _DesktopLock extends AppLockController {
  _DesktopLock(Ref ref, _Prompt prompt) : super(ref, localAuth: prompt);

  @override
  bool get usesWindowsHello => true;
}

class _Reopen {
  final keys = _Keys();
  final prompt = _Prompt();
  late final container = ProviderContainer(overrides: [
    platformKeyStoreProvider.overrideWithValue(keys),
    relayClientProvider.overrideWithValue(_Relay()),
    identityKeyStoreProvider.overrideWithValue(_Identity()),
    callCoordinatorProvider.overrideWithValue(_Calls()),
    appLockControllerProvider.overrideWith((ref) => _DesktopLock(ref, prompt)),
  ]);

  late final router = container.read(appRouterProvider);
  String get path => router.routerDelegate.currentConfiguration.uri.path;
  bool get unlocked => container.read(isUnlockedProvider);

  Future<void> start(WidgetTester tester) async {
    addTearDown(container.dispose);
    // A widget test has no native window. Respond as a visible desktop
    // rather than leaving a platform-channel request pending in FakeAsync.
    const window = MethodChannel('ecc.stellar.app/windows_window');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (call) async {
      if (call.method == 'isInTray') return false;
      throw MissingPluginException();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    // This provider container owns a fresh router and route list per test.
    // Substitute only the two terminal pages before mounting the Router.
    // All redirects, refresh listeners and lock pages remain the real ones.
    final routes = router.configuration.routes;
    for (final target in ['/chats', '/onboarding/app-lock']) {
      final index = routes.indexWhere((r) => r is GoRoute && r.path == target);
      expect(index, greaterThanOrEqualTo(0), reason: 'Missing destination $target');
      routes[index] = GoRoute(
        path: target,
        builder: (context, state) => Scaffold(body: Text(target)),
      );
    }
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        routerConfig: router,
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
      ),
    ));
    await tester.pumpAndSettle();
    if (keys.enabled) {
      expect(prompt.requests, hasLength(1),
          reason: 'The configured prompt should start on the foreground route $path');
    }
  }
}

void main() {
  testWidgets('Windows Hello alone reopens without asking to create a PIN',
      (tester) async {
    final app = _Reopen();
    await app.start(tester);
    expect(app.unlocked, isFalse);
    expect(app.path, '/splash');
    expect(app.container.read(pinSetupRequiredProvider), isFalse);
    app.prompt.requests.single.complete(true);
    await tester.pumpAndSettle();
    expect(app.path, '/chats');
    expect(app.unlocked, isTrue);
  });

  testWidgets('Cancel keeps both chats and setup locked until a verified retry',
      (tester) async {
    final app = _Reopen();
    await app.start(tester);
    app.prompt.requests.single.complete(false);
    await tester.pumpAndSettle();
    expect(app.path, '/unlock');
    expect(app.unlocked, isFalse);
    expect(find.byType(TextField), findsNothing);
    for (final route in ['/onboarding/app-lock', '/chats']) {
      app.router.go(route);
      await tester.pumpAndSettle();
      expect(app.path, '/unlock');
      expect(app.unlocked, isFalse);
    }
    final retry = find.textContaining('Windows Hello');
    await tester.tap(retry);
    await tester.pump();
    expect(app.prompt.requests, hasLength(2));
    expect(app.unlocked, isFalse);
    expect(find.byType(FilledButton), findsNothing);
    app.prompt.requests.last.completeError(StateError('prompt unavailable'));
    await tester.pumpAndSettle();
    expect(app.path, '/unlock');
    expect(app.unlocked, isFalse);
    await tester.tap(retry);
    await tester.pump();
    app.prompt.requests.last.complete(true);
    await tester.pumpAndSettle();
    expect(app.unlocked, isTrue);
    expect(app.path, '/chats');
  });

  testWidgets('A missing Hello setting on retry never grants access', (tester) async {
    final app = _Reopen();
    await app.start(tester);
    app.prompt.requests.single.complete(false);
    await tester.pumpAndSettle();
    app.keys.enabled = false;
    await tester.tap(find.textContaining('Windows Hello'));
    await tester.pumpAndSettle();
    expect(app.prompt.requests, hasLength(1));
    expect(app.unlocked, isFalse);
    expect(app.path, '/unlock');
  });

  testWidgets('Cancelled Hello still offers an existing app PIN', (tester) async {
    final app = _Reopen();
    app.keys.pin = true;
    await app.start(tester);
    app.prompt.requests.single.complete(false);
    await tester.pumpAndSettle();
    expect(app.path, '/unlock');
    expect(app.unlocked, isFalse);
    await tester.enterText(find.byType(TextField), '4291');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(app.unlocked, isTrue);
    expect(app.path, '/chats');
  });

  testWidgets('A genuinely incomplete setup still requires a lock', (tester) async {
    final app = _Reopen();
    app.keys.enabled = false;
    await app.start(tester);
    expect(app.prompt.requests, isEmpty);
    expect(app.unlocked, isFalse);
    expect(app.container.read(pinSetupRequiredProvider), isTrue);
    expect(app.path, '/onboarding/app-lock');
  });
}
