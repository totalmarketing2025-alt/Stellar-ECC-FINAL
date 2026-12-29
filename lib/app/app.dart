import 'dart:async';
import 'dart:io';
import 'dart:math' show cos;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import '../core/theme/stellar_theme.dart';
import '../core/security/reputation_service.dart';
import '../l10n/app_localizations.dart';
import 'router.dart';
import '../presentation/state/relay_listener.dart';
import '../presentation/state/incoming_message_pulse.dart';
import '../presentation/state/app_providers.dart';
import '../presentation/widgets/active_call_mini_overlay.dart';
import '../presentation/state/security_providers.dart';
import '../core/calls/call_coordinator.dart';
import '../core/calls/group_call_coordinator.dart';
import '../core/windows/windows_window_controller.dart';
import '../core/windows/windows_notifications.dart';
import '../core/calls/call_platform_bridge.dart';
import '../domain/models/call_session.dart';
import '../domain/models/group_call_room.dart';
import '../core/sharing/share_intent_bridge.dart';
import '../core/sharing/shared_content_item.dart';
import '../core/security/debug_event.dart';

class StellarEccApp extends ConsumerStatefulWidget {
  const StellarEccApp({super.key});

  @override
  ConsumerState<StellarEccApp> createState() => _StellarEccAppState();
}

class _StellarEccAppState extends ConsumerState<StellarEccApp>
    with WidgetsBindingObserver {
  Timer? _reputationTimer;

  void _refreshReputation() {
    unawaited(ReputationService.instance.refresh(scheduled: true));
  }

  void _startReputationUpdates() {
    _reputationTimer?.cancel();
    _refreshReputation();
    _reputationTimer = Timer.periodic(const Duration(minutes: 1), (_) => _refreshReputation());
  }

  Timer? _guardAccountTimer;
  bool _guardAccountCheckInProgress = false;
  StreamSubscription<CallPlatformAction>? _callActionSubscription;
  CallPlatformAction? _pendingNativeCallAction;
  bool _pendingNativeActionScheduled = false;
  StreamSubscription<CallSession?>? _callSessionSubscription;
  StreamSubscription<GroupCallRoom?>? _groupCallSubscription;
  WindowsNotifications? _windowsNotifications;
  String? _windowsAccount;
  WindowsIncomingCall? _pendingWindowsJoin;
  StreamSubscription<List<SharedContentItem>>? _sharedContentSubscription;
  List<SharedContentItem>? _pendingSharedContent;
  bool _sharedContentNavigationScheduled = false;
  final Set<String> _incomingNavigationPendingCallIds = <String>{};

  static const MethodChannel _wantedModeNavigationChannel =
      MethodChannel('ecc.stellar.app/wanted_mode_navigation');
  static const MethodChannel _wantedModeMonitorChannel =
      MethodChannel('ecc.stellar.app/wanted_mode_monitor');
  static const MethodChannel _androidNotificationPermissionChannel =
      MethodChannel('ecc.stellar.app/push_foreground');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _startReputationUpdates();
    }
    if (Platform.isWindows) {
      _windowsNotifications = WindowsNotifications()
        ..start(
          onResume: _resumeWindowsRelay,
          onCallAction: _handleWindowsCall,
        );
      unawaited(WindowsWindowController.instance.refresh());
    }
    _sharedContentSubscription =
        ShareIntentBridge.instance.sharedContent.listen(_onSharedContent);
    unawaited(ShareIntentBridge.instance.initialize());
    _guardAccountTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      unawaited(_checkGuardAccountRevocation());
    });

    _wantedModeNavigationChannel.setMethodCallHandler((call) async {
      if (call.method == 'openSecurity') {
        await _consumePendingWantedSecurityNavigation();
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_consumePendingWantedSecurityNavigation());
        unawaited(_checkGuardAccountRevocation());
      }
    });

    _callActionSubscription =
        ref.read(callPlatformBridgeProvider).actions.listen((action) {
      final nickname = ref.read(localNicknameProvider);
      if (nickname == null || nickname.isEmpty) {
        _pendingNativeCallAction = action;
        return;
      }
      _dispatchNativeCallAction(action);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _reputationTimer?.cancel();
    if (state == AppLifecycleState.resumed) {
      _startReputationUpdates();
      unawaited(_checkGuardAccountRevocation());
      _scheduleSharedContentNavigation();
    }
  }

  void _onSharedContent(List<SharedContentItem> items) {
    if (items.isEmpty) return;
    _pendingSharedContent = [...?_pendingSharedContent, ...items];
    _scheduleSharedContentNavigation();
  }

  void _scheduleSharedContentNavigation() {
    if (_pendingSharedContent == null || _sharedContentNavigationScheduled) {
      return;
    }
    _sharedContentNavigationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sharedContentNavigationScheduled = false;
      if (!mounted || !ref.read(isUnlockedProvider)) return;
      final items = _pendingSharedContent;
      if (items == null || items.isEmpty) return;
      _pendingSharedContent = null;
      ref.read(appRouterProvider).go('/share', extra: items);
    });
  }

  Future<void> _checkGuardAccountRevocation() async {
    if (!mounted || _guardAccountCheckInProgress) return;
    final nickname = ref.read(localNicknameProvider);
    if (nickname == null || nickname.isEmpty) return;
    _guardAccountCheckInProgress = true;
    try {
      var deletionStatus = 'unavailable';
      try {
        deletionStatus = await ref
            .read(accountDeletionServiceProvider)
            .getStatus(nickname)
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        // Older Directory deployments do not expose deletion status yet.
      }
      if (deletionStatus == 'pending') {
        try {
          await ref
              .read(accountDeletionServiceProvider)
              .deleteAccount(nickname)
              .timeout(const Duration(seconds: 10));
          deletionStatus = 'deleted';
        } catch (_) {
          // A failed cleanup never authorizes erasing the local account.
        }
      }
      if (deletionStatus == 'deleted') {
        try {
          await FirebaseMessaging.instance.deleteToken();
        } catch (_) {
          // Directory has already removed this account's push registrations.
        }
        await _armVerifiedAccountWipe();
        return;
      }

      final revoked = await ref.read(guardCaseServiceProvider)
          .isAccountRevoked(nickname)
          .timeout(const Duration(seconds: 15));
      if (!revoked || !mounted ||
          ref.read(localNicknameProvider) != nickname) return;
      await _armVerifiedAccountWipe();
    } catch (_) {
      // Offline devices retry on resume and at the periodic interval. A
      // network failure must never delete someone's local identity.
    } finally {
      _guardAccountCheckInProgress = false;
    }
  }

  Future<void> _armVerifiedAccountWipe() async {
    if (!mounted) return;
    try {
      final armed = await _wantedModeMonitorChannel.invokeMethod<bool>(
        'requestVerifiedGuardWipe',
      );
      if (armed != true) throw StateError('Verified wipe marker not persisted');
      ref.read(isUnlockedProvider.notifier).state = false;
      // main() performs the full wipe and restarts into the welcome screen.
    } on MissingPluginException {
      await ref.read(wantedModeControllerProvider).wipeAndLock();
      if (mounted) ref.read(appRouterProvider).go('/onboarding/welcome');
    }
  }

  Future<void> _consumePendingWantedSecurityNavigation() async {
    try {
      // Never consume the native request before authentication. The ordinary
      // PIN screen and the incoming-call flow must retain their own priority.
      if (!mounted || !ref.read(isUnlockedProvider)) return;
      final coordinator = ref.read(callCoordinatorProvider);
      final activeCall = coordinator.activeSession;
      if (activeCall != null &&
          activeCall.state == CallState.ringing &&
          coordinator.lastSignal?.type == 'offer') return;

      final navigation = await _wantedModeMonitorChannel
          .invokeMapMethod<String, dynamic>(
        'takePendingWantedSecurityNavigation',
      );

      if (!mounted || !ref.read(isUnlockedProvider) ||
          navigation?['pending'] != true) return;

      final id = navigation?['challengeId']?.toString() ?? '';
      final query = id.isEmpty
          ? '?wanted=1'
          : '?wanted=1&challengeId=${Uri.encodeQueryComponent(id)}';
      ref.read(appRouterProvider).go('/security$query');
    } catch (_) {
      // The pending native navigation can be retried on the next launch.
    }
  }

  Future<void> _resumeWindowsRelay(bool powerResume) async {
    if (!mounted) return;
    _syncWindowsCalls();
    final peer = ref.read(localNicknameProvider);
    if (peer == null || peer.isEmpty) return;
    await ref.read(relayClientProvider).resumeWindowsRelay(
      peer: peer,
      powerResume: powerResume,
    );
  }

  WindowsIncomingCall? _currentWindowsCall() {
    if (!mounted || _windowsAccount == null || _windowsAccount!.isEmpty ||
        _windowsAccount != ref.read(localNicknameProvider)) return null;
    final direct = ref.read(callCoordinatorProvider);
    return windowsIncomingCall(
      session: direct.activeSession,
      offer: direct.incomingOffer,
      room: ref.read(groupCallCoordinatorProvider).activeRoom,
    );
  }

  void _syncWindowsCalls() {
    if (_windowsNotifications == null) return;
    final current = _currentWindowsCall();
    if (_pendingWindowsJoin != current) _pendingWindowsJoin = null;
    _windowsNotifications!.sync(current);
  }

  Future<void> _handleWindowsCall(String action, WindowsIncomingCall call) async {
    // Never accept a peer, chat or route from a desktop notification.
    if (_currentWindowsCall() != call) return;
    if (call.group) {
      final groups = ref.read(groupCallCoordinatorProvider);
      if (action == 'reject') {
        await groups.declineInvitation();
        return;
      }
      // Group screens use the usual PIN gate. Revalidate before joining.
      if (!ref.read(isUnlockedProvider)) {
        if (action == 'answer') _pendingWindowsJoin = call;
        ref.read(appRouterProvider).go('/unlock');
        return;
      }
      final chat = Uri.encodeComponent(groups.activeRoom!.chatId);
      ref.read(appRouterProvider).go('/group/call/$chat?incoming=1');
      if (action == 'answer') {
        try {
          await groups.acceptInvitation();
        } catch (_) {
          // The coordinator records media/permission failures and closes.
        }
      }
      return;
    }

    final direct = ref.read(callCoordinatorProvider);
    if (action == 'reject') {
      await direct.rejectIncomingCall();
    } else if (action == 'answer') {
      await direct.answerIncomingCall();
    } else if (action == 'show') {
      final session = direct.activeSession!;
      final chat = Uri.encodeComponent(session.localChatId);
      ref.read(appRouterProvider).go('/call/${session.kind.name}/$chat?incoming=1');
    }
  }

  void _dispatchNativeCallAction(CallPlatformAction action) {
    final nickname = ref.read(localNicknameProvider);
    if (nickname == null || nickname.isEmpty) {
      _pendingNativeCallAction = action;
      return;
    }

    if (action.action == 'open_incoming_call') {
      if (action.callId.isEmpty) return;
      ref.read(pendingIncomingCallNavigationProvider.notifier).state =
          action.callId;
      _navigateToPendingIncomingCall();
      return;
    }

    // One owner handles the native action; the coordinator no longer
    // subscribes independently to the broadcast stream.
    unawaited(
      ref.read(callCoordinatorProvider).handlePlatformAction(action),
    );
  }

  // The Answer tap can arrive before the signed offer. Only the coordinator
  // knows when it has accepted the action against that exact offer.
  void _showAnsweredCall(CallCoordinator coordinator, CallSession event) {
    if ((!Platform.isAndroid && !Platform.isWindows) ||
        event.state != CallState.answering) return;
    final session = coordinator.activeSession;
    final offer = coordinator.incomingOffer;
    if (session == null || session.isTerminal || session.callId != event.callId ||
        offer?.type != 'offer' || offer?.session.callId != session.callId) return;
    final kind = session.kind == CallKind.video ? 'video' : 'voice';
    final path = '/call/$kind/${Uri.encodeComponent(session.localChatId)}';
    final router = ref.read(appRouterProvider);
    if (router.routeInformationProvider.value.uri.path != path) {
      router.go('$path?incoming=1');
    }
  }

  void _navigateToPendingIncomingCall() {
    if (!mounted || !ref.read(isUnlockedProvider)) return;
    final callId = ref.read(pendingIncomingCallNavigationProvider);
    if (callId == null) return;
    final coordinator = ref.read(callCoordinatorProvider);
    final session = coordinator.activeSession;
    final offer = coordinator.lastSignal;
    if (session == null || session.callId != callId ||
        session.state != CallState.ringing ||
        offer?.type != 'offer' || offer?.session.callId != callId) {
      return;
    }
    ref.read(pendingIncomingCallNavigationProvider.notifier).state = null;
    final kind = session.kind == CallKind.video ? 'video' : 'voice';
    ref.read(appRouterProvider).go(
      '/call/$kind/${Uri.encodeComponent(session.localChatId)}?incoming=1',
    );
  }

  void _schedulePendingNativeAction() {
    if (_pendingNativeCallAction == null ||
        _pendingNativeActionScheduled) {
      return;
    }

    _pendingNativeActionScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingNativeActionScheduled = false;
      if (!mounted) return;

      final nickname = ref.read(localNicknameProvider);
      if (nickname == null || nickname.isEmpty) return;

      final action = _pendingNativeCallAction;
      if (action == null) return;

      _pendingNativeCallAction = null;
      _dispatchNativeCallAction(action);
    });
  }

  void _ensureIncomingCallListener(CallCoordinator coordinator) {
    if (_callSessionSubscription != null) return;

    _callSessionSubscription = coordinator.sessionStream.listen((session) {
      if (!mounted) return;
      _syncWindowsCalls();
      if (session != null) _showAnsweredCall(coordinator, session);
      if (session == null || session.state == CallState.ended ||
          session.state == CallState.failed) {
        ref.read(pendingIncomingCallNavigationProvider.notifier).state = null;
      }
      _navigateToPendingIncomingCall();
      if (session == null || session.state == CallState.ended ||
          session.state == CallState.failed) {
        unawaited(_consumePendingWantedSecurityNavigation());
      }
      _scheduleIncomingCallNavigation(coordinator, session);
    });

    // Do not miss an offer that arrived before this listener was attached.
    _scheduleIncomingCallNavigation(coordinator, coordinator.activeSession);
  }

  void _ensureGroupCallListener(GroupCallCoordinator coordinator) {
    if (_groupCallSubscription != null) return;
    _groupCallSubscription = coordinator.roomStream.listen((room) {
      if (!mounted) return;
      _syncWindowsCalls();
      if (room?.isIncoming == true) _scheduleGroupInvitationNavigation(room!);
    });
    final existing = coordinator.activeRoom;
    if (existing?.isIncoming == true) {
      _scheduleGroupInvitationNavigation(existing!);
    }
  }

  void _scheduleGroupInvitationNavigation(GroupCallRoom room) {
    if (!mounted || !ref.read(isUnlockedProvider)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !ref.read(isUnlockedProvider)) return;
      final active = ref.read(groupCallCoordinatorProvider).activeRoom;
      if (active == null || active.roomId != room.roomId ||
          !active.isIncoming) return;
      final router = ref.read(appRouterProvider);
      final route = '/group/call/${Uri.encodeComponent(room.chatId)}';
      if (router.routeInformationProvider.value.uri.path != route) {
        router.go('$route?incoming=1');
      }
    });
  }

  void _scheduleIncomingCallNavigation(
    CallCoordinator coordinator,
    CallSession? session,
  ) {
    if (session == null ||
        session.state != CallState.ringing ||
        coordinator.lastSignal?.type != 'offer' ||
        _incomingNavigationPendingCallIds.contains(session.callId)) {
      return;
    }

    _incomingNavigationPendingCallIds.add(session.callId);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        _incomingNavigationPendingCallIds.remove(session.callId);
        return;
      }

      final active = coordinator.activeSession;
      if (active == null ||
          active.callId != session.callId ||
          active.state != CallState.ringing ||
          coordinator.lastSignal?.type != 'offer') {
        _incomingNavigationPendingCallIds.remove(session.callId);
        return;
      }

      if (!ref.read(isUnlockedProvider)) {
        _incomingNavigationPendingCallIds.remove(session.callId);
        return;
      }

      final encodedChatId = Uri.encodeComponent(session.localChatId);
      final route = session.kind == CallKind.video
          ? '/call/video/$encodedChatId?incoming=1'
          : '/call/voice/$encodedChatId?incoming=1';

      final router = ref.read(appRouterProvider);
      final currentPath = router.routeInformationProvider.value.uri.path;

      if (currentPath != route.split('?').first) {
        router.go(route);
      }
    });
  }

  @override
  void dispose() {
    _reputationTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _windowsNotifications?.dispose();
    _guardAccountTimer?.cancel();
    _callActionSubscription?.cancel();
    _callSessionSubscription?.cancel();
    _groupCallSubscription?.cancel();
    _sharedContentSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep incoming relay processing alive after the local nickname
    // has been restored by the splash screen.
    ref.watch(relayListenerProvider);

    // Call services require a restored local nickname. Do not create the
    // coordinator during the initial build while the splash is loading it.
    final nickname = ref.watch(localNicknameProvider);
    if (_windowsNotifications != null && _windowsAccount != nickname) {
      _windowsAccount = nickname;
      _pendingWindowsJoin = null;
      _windowsNotifications!.sync(null);
      _callSessionSubscription?.cancel();
      _callSessionSubscription = null;
      _groupCallSubscription?.cancel();
      _groupCallSubscription = null;
    }
    if (nickname != null && nickname.isNotEmpty) {
      final coordinator = ref.watch(callCoordinatorProvider);
      _ensureIncomingCallListener(coordinator);
      final groupCoordinator = ref.watch(groupCallCoordinatorProvider);
      _ensureGroupCallListener(groupCoordinator);
      _syncWindowsCalls();
      _schedulePendingNativeAction();
    }

    ref.listen<bool>(isUnlockedProvider, (previous, next) {
      if (next) {
        if (Platform.isAndroid && previous != true) {
          unawaited(_requestAndroidNotificationPermission());
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _navigateToPendingIncomingCall();
          final pendingJoin = _pendingWindowsJoin;
          if (pendingJoin != null) {
            _pendingWindowsJoin = null;
            unawaited(_handleWindowsCall('answer', pendingJoin));
          }
          final groupRoom = ref.read(groupCallCoordinatorProvider).activeRoom;
          if (groupRoom?.isIncoming == true) {
            _scheduleGroupInvitationNavigation(groupRoom!);
          }
          unawaited(_consumePendingWantedSecurityNavigation());
          _scheduleSharedContentNavigation();
        });
      }
    });

    final router = ref.watch(appRouterProvider);

    return MaterialApp.router(
      title: Platform.isAndroid || Platform.isWindows ? 'Stellar' : 'Stellar ECC',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: StellarTheme.dark(),
      theme: StellarTheme.dark(), // Deep Space theme is dark-only, per spec
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
      builder: (context, child) {
        // Keep the router subtree and overlay child order stable while the
        // Wanted Mode switch updates. Conditional Stack children were being
        // inserted/removed while its PIN dialog was open.
        Widget appSurface = Stack(
          fit: StackFit.expand,
          children: [
            child ?? const SizedBox.shrink(),
            ActiveCallMiniOverlay(router: router),
            const _WantedModeGlowHost(),
            const _StellarIncomingEdgeGlow(),
          ],
        );
        if (Platform.isWindows) {
          appSurface = CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              SingleActivator(LogicalKeyboardKey.f11): () =>
                  unawaited(
                    WindowsWindowController.instance.toggleFullScreen(),
                  ),
            },
            child: Focus(autofocus: true, child: appSurface),
          );
        }
        return appSurface;
      },
    );
  }

  Future<void> _requestAndroidNotificationPermission() async {
    try {
      await _androidNotificationPermissionChannel.invokeMethod<bool>(
        'requestNotificationPermission',
      );
    } on PlatformException catch (_) {
      debugEvent('ANDROID_NOTIFICATION_PERMISSION_FAILED');
    } on MissingPluginException {
      // The app remains usable if the native notification bridge is absent.
    }
  }
}



class _WantedModeGlowHost extends ConsumerWidget {
  const _WantedModeGlowHost();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(wantedModeWipeEnabledProvider);
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      height: 22,
      child: IgnorePointer(
        child: AnimatedOpacity(
          opacity: enabled ? 1 : 0,
          duration: const Duration(milliseconds: 180),
          child: const _WantedModePurpleBottomGlow(),
        ),
      ),
    );
  }
}

// WANTED_MODE_PURPLE_BOTTOM_GLOW_V1
class _WantedModePurpleBottomGlow extends StatefulWidget {
  const _WantedModePurpleBottomGlow();

  @override
  State<_WantedModePurpleBottomGlow> createState() =>
      _WantedModePurpleBottomGlowState();
}

class _WantedModePurpleBottomGlowState
    extends State<_WantedModePurpleBottomGlow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final intensity = 0.25 + (_controller.value * 0.15);
        const purple = Color(0xFF9B4DFF);

        return Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                purple.withOpacity(intensity * 0.35),
                purple.withOpacity(intensity),
              ],
              stops: const [0.0, 0.55, 1.0],
            ),
            boxShadow: [
              BoxShadow(
                color: purple.withOpacity(intensity * 0.25),
                blurRadius: 12,
                spreadRadius: 1,
              ),
            ],
          ),
        );
      },
    );
  }
}


/// Two soft purple edge pulses for newly persisted incoming messages.
/// This foreground effect deliberately does not wake or unlock the device.
class _StellarIncomingEdgeGlow extends StatefulWidget {
  const _StellarIncomingEdgeGlow();

  @override
  State<_StellarIncomingEdgeGlow> createState() =>
      _StellarIncomingEdgeGlowState();
}

class _StellarIncomingEdgeGlowState extends State<_StellarIncomingEdgeGlow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2200),
  );

  @override
  void initState() {
    super.initState();
    stellarIncomingMessagePulse.addListener(_onIncomingMessage);
  }

  void _onIncomingMessage() {
    if (mounted) _pulse.forward(from: 0);
  }

  @override
  void dispose() {
    stellarIncomingMessagePulse.removeListener(_onIncomingMessage);
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: _pulse,
          builder: (context, _) {
            if (!_pulse.isAnimating) return const SizedBox.shrink();
            final phase = _pulse.value * 4 * 3.141592653589793;
            final strength = (0.5 - 0.5 * mathCos(phase)) *
                (1.0 - _pulse.value);
            return Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                _edge(strength, true),
                _edge(strength, false),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _edge(double strength, bool left) {
    return Container(
      width: 15,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: left ? Alignment.centerLeft : Alignment.centerRight,
          end: left ? Alignment.centerRight : Alignment.centerLeft,
          colors: [
            const Color(0xFF8B5CF6).withOpacity(0.52 * strength),
            const Color(0xFF8B5CF6).withOpacity(0.18 * strength),
            Colors.transparent,
          ],
        ),
      ),
    );
  }
}

double mathCos(double radians) {
  // Dart's math library provides the cosine used for a smooth two-pulse fade.
  return cos(radians);
}
