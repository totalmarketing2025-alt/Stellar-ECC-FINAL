import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../core/windows/windows_window_controller.dart';
import '../../state/app_providers.dart';
import '../../state/app_lock_controller.dart';
import '../../state/security_providers.dart';
import '../../../domain/models/call_session.dart';
import '../../../app/router.dart';

class SplashScreen extends ConsumerStatefulWidget {
  const SplashScreen({super.key});

  @override
  ConsumerState<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends ConsumerState<SplashScreen>
    with SingleTickerProviderStateMixin {
  AppLifecycleListener? _waitForWindow;
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 700),
  )..forward();

  @override
  void initState() {
    super.initState();
    _resolveDestination();
  }

  Future<void> _resolveDestination() async {
    await ref.read(localNicknameProvider.notifier).load();
    final nickname = ref.read(localNicknameProvider);

    if (!mounted) return;

    if (nickname == null) {
      context.go('/onboarding/welcome');
      return;
    }

    final identityStore = ref.read(identityKeyStoreProvider);
    await identityStore.initializeIfAbsent();

    final keyStore = ref.read(platformKeyStoreProvider);
    final hasPin = await keyStore.hasPin();
    if (!mounted) return;
    final lockController = ref.read(appLockControllerProvider);
    await lockController.loadEnabledState();
    if (!mounted) return;
    final biometricEnabled = ref.read(biometricLockEnabledProvider);
    // Windows Hello can be the only configured credential. This is a
    // returning account even when Stellar has no separate PIN on disk.
    ref.read(pinSetupRequiredProvider.notifier).state =
        !hasPin && !(lockController.usesWindowsHello && biometricEnabled);
    await lockController.loadPinRequirementState();
    if (!mounted) return;
    final pinRequiredOnOpen = ref.read(pinRequiredOnOpenProvider);

    // A call-only route does not unlock private application content.
    final currentUri = ref.read(appRouterProvider).routeInformationProvider.value.uri;
    final session = ref.read(callCoordinatorProvider).activeSession;
    if (session != null && session.state != CallState.ended &&
        session.state != CallState.failed &&
        currentUri.queryParameters['incoming'] == '1') {
      final kind = session.kind == CallKind.video ? 'video' : 'voice';
      if (currentUri.path == '/call/$kind/${Uri.encodeComponent(session.localChatId)}') return;
    }

    if (biometricEnabled) {
      if (Platform.isWindows && await WindowsWindowController.instance.isInTray()) {
        if (!mounted) return;
        // Login should start the relay silently. Defer Windows Hello until
        // the user opens the private window, including on a second launch.
        _waitForWindow = AppLifecycleListener(onResume: () {
          _waitForWindow?.dispose();
          _waitForWindow = null;
          unawaited(_authenticate(hasPin));
        });
        if (await WindowsWindowController.instance.isInTray() ||
            !mounted || _waitForWindow == null) return;
        _waitForWindow?.dispose();
        _waitForWindow = null;
      }
      await _authenticate(hasPin);
      return;
    }

    if (hasPin && pinRequiredOnOpen) {
      context.go('/unlock');
      return;
    }

    if (hasPin) {
      // The PIN is still configured and remains available for explicit
      // relocking; the user opted out of the cold-start PIN gate.
      ref.read(isUnlockedProvider.notifier).state = true;
      context.go('/chats');
      return;
    }

    // Never enter the private app when initial PIN setup is incomplete.
    context.go('/onboarding/app-lock');
  }

  Future<void> _authenticate(bool hasPin) async {
    if (!mounted) return;
    final lockController = ref.read(appLockControllerProvider);
    if (lockController.usesWindowsHello &&
        ref.read(callCoordinatorProvider).incomingOffer != null) {
      context.go('/unlock');
      return;
    }
    final authenticated = await lockController.authenticate();
    if (!mounted) return;
    if (authenticated) {
      context.go('/chats');
      return;
    }
    // A cancelled or failed prompt must not unlock the account.
    context.go(hasPin || lockController.usesWindowsHello
        ? '/unlock'
        : '/onboarding/app-lock');
  }

  @override
  void dispose() {
    _waitForWindow?.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: StellarColors.bgPrimary,
      body: Center(
        child: FadeTransition(
          opacity: _controller,
          child: ScaleTransition(
            scale: Tween(begin: 0.9, end: 1.0).animate(
              CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
            ),
            child: Container(
              width: 96,
              height: 96,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: StellarColors.stellarGradient,
              ),
              child: const Icon(Icons.auto_awesome, color: Colors.white, size: 40),
            ),
          ),
        ),
      ),
    );
  }
}
