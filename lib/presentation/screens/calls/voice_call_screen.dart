import 'dart:async';

import 'package:flutter/material.dart';
import '../../../core/calls/call_compatibility.dart';
import 'call_setup_notice.dart';
import '../security/contact_verification_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../l10n/app_localizations.dart';
import '../../../core/calls/call_coordinator.dart';
import '../../../core/calls/call_media_state.dart';
import '../../../domain/models/call_session.dart';
import '../../../core/calls/minimized_call.dart';
import '../../../core/calls/call_system_ui.dart';
import '../../state/app_providers.dart';
import '../../widgets/stellar_avatar.dart';
import '../../widgets/incoming_call_actions.dart';
import '../../widgets/call_control_dock.dart';
import 'add_participant_to_call_dialog.dart';
import '../../../core/security/debug_event.dart';

class VoiceCallScreen extends ConsumerStatefulWidget {
  const VoiceCallScreen({
    super.key,
    required this.chatId,
    this.incoming = false,
  });
  final String chatId;
  final bool incoming;

  @override
  ConsumerState<VoiceCallScreen> createState() => _VoiceCallScreenState();
}

class _VoiceCallScreenState extends ConsumerState<VoiceCallScreen> {
  final _localRenderer = RTCVideoRenderer(); // unused visually for voice, but CallService's
  final _remoteRenderer = RTCVideoRenderer(); // API is shared between voice/video calls.
  CallCoordinator? _callCoordinator;
  late CallMicrophone _microphone;
  bool _speakerOn = false;
  bool _cameraSwitching = false;
  bool _frontCamera = true;
  CallSession? _session;
  bool _closingCallScreen = false;
  CallSetupIssue? _setupIssue;
  late final ProviderContainer _container;
  bool _renderersReady = false;
  StreamSubscription<CallSession?>? _sessionSubscription;
  Timer? _elapsedTicker;

  @override
  void initState() {
    super.initState();
    _container = ProviderScope.containerOf(context, listen: false);
    CallSystemUi.enter();
    _speakerOn = ref.read(restoredCallSpeakerOnProvider) ?? false;
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;
    _microphone = ref.read(callCoordinatorProvider)
        .microphoneFor(widget.chatId, CallKind.voice);
    _initCall();
  }

  Future<void> _initCall() async {
    try {
      await _localRenderer.initialize();
      await _remoteRenderer.initialize();
      _renderersReady = true;
    } catch (_) {
      debugEvent('CALL_RENDERER_INIT_FAILED');
      await _releaseRenderers();
      if (mounted) _closeCallScreen();
      return;
    }

    if (!mounted) {
      await _releaseRenderers();
      return;
    }

    final coordinator = ref.read(callCoordinatorProvider);
    _callCoordinator = coordinator;

    coordinator.attachRenderers(
      local: _localRenderer,
      remote: _remoteRenderer,
    );

    void handleSession(CallSession? session) {
      if (!mounted) {
        return;
      }
      if (session == null) {
        if (_session != null) {
          _closeCallScreen();
        }
        return;
      }

      if (session.localChatId != widget.chatId ||
          session.kind != CallKind.voice) {
        return;
      }

      setState(() {
        _setupIssue = null;
        _session = session;
      });
      _syncProximity();

      if (session.state == CallState.ended ||
          session.state == CallState.failed) {
        _closeCallScreen();
      }
    }

    _sessionSubscription = coordinator.sessionStream.listen(handleSession);

    final active = coordinator.activeSession;
    final hasExistingSession = active != null &&
        active.localChatId == widget.chatId && active.kind == CallKind.voice &&
        active.state != CallState.ended && active.state != CallState.failed;
    if (hasExistingSession) {
      _microphone = coordinator.microphoneFor(widget.chatId, CallKind.voice);
      handleSession(active);
    }

    _elapsedTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _session?.state != CallState.connected) {
        return;
      }
      setState(() {});
    });

    if (widget.incoming && !hasExistingSession) {
      _closeCallScreen();
      return;
    }
    if (hasExistingSession) {
      return;
    }

    final remoteNickname = widget.chatId.startsWith('direct_')
        ? widget.chatId.substring('direct_'.length)
        : widget.chatId;

    if (!mounted) {
      return;
    }

    try {
      await coordinator.startOutgoing(
        stillRequested: () => mounted && !_closingCallScreen,
        microphone: _microphone,
        remoteNickname: remoteNickname,
        chatId: widget.chatId,
        video: false,
      );
    } on CallSetupIssue catch (issue) {
      if (mounted && !_closingCallScreen && _session == null) {
        setState(() => _setupIssue = issue);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _session = CallSession(
            callId: _session?.callId ?? '',
            chatId: widget.chatId,
            kind: CallKind.voice,
            state: CallState.failed,
            remoteNickname: remoteNickname,
          );
        });
      }
      debugEvent('VOICE_CALL_START_FAILED');
    }
  }

  void _closeCallScreen() {
    if (_closingCallScreen || !mounted) return;

    _closingCallScreen = true;
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;

      if (!ref.read(isUnlockedProvider)) {
        context.go('/unlock');
      } else if (context.canPop()) {
        context.pop();
      } else if (_session == null && widget.incoming) {
        context.go('/chats');
      } else {
        context.go('/chat/${Uri.encodeComponent(widget.chatId)}');
      }
    });
  }

  bool get _canMinimize => _session?.state == CallState.connected;

  Future<void> _syncProximity() async {
    final session = _session;
    await ref.read(callPlatformBridgeProvider).setCallProximityEnabled(
          session?.state == CallState.connected &&
              !_speakerOn &&
              session?.localVideoEnabled != true &&
              session?.remoteVideoEnabled != true,
        );
  }

  void _minimizeCall() {
    final session = _callCoordinator?.activeSession ?? _session;
    if (!_canMinimize || session == null || session.callId.isEmpty) return;
    ref.read(minimizedCallProvider.notifier).state = MinimizedCall(
      kind: MinimizedCallKind.voice,
      chatId: session.localChatId,
      callId: session.callId,
      title: session.remoteNickname ?? widget.chatId,
      speakerOn: _speakerOn,
    );
    unawaited(ref.read(callPlatformBridgeProvider)
        .setCallProximityEnabled(false));
    context.go('/chat/${Uri.encodeComponent(session.localChatId)}');
  }

  Future<void> _toggleVideo() async {
    final coordinator = _callCoordinator;
    final session = _session;
    if (coordinator == null || session?.state != CallState.connected ||
        _cameraSwitching) return;
    setState(() => _cameraSwitching = true);
    try {
      await coordinator.setVideoEnabled(!session!.localVideoEnabled);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    } finally {
      if (mounted) setState(() => _cameraSwitching = false);
    }
  }

  Future<void> _releaseRenderers() async {
    for (final renderer in [_localRenderer, _remoteRenderer]) {
      try {
        await renderer.dispose();
      } catch (_) {
        debugEvent('CALL_RENDERER_RELEASE_FAILED');
      }
    }
  }

  @override
  void dispose() {
    _elapsedTicker?.cancel();
    _sessionSubscription?.cancel();

    final coordinator = _callCoordinator;
    final session = coordinator?.activeSession;

    final upgradingToGroup =
        _container.read(groupCallCoordinatorProvider).isDirectUpgradeInProgress;
    if (coordinator != null &&
        session != null &&
        session.callId == _session?.callId &&
        !session.isTerminal &&
        session.localChatId == widget.chatId &&
        session.kind == CallKind.voice) {
      if (!upgradingToGroup &&
          _container.read(minimizedCallProvider)?.callId != session.callId) {
        unawaited(coordinator.endActiveCall());
      }
    }
    coordinator?.detachRenderers(
      local: _localRenderer,
      remote: _remoteRenderer,
    );

    unawaited(_container.read(callPlatformBridgeProvider)
        .setCallProximityEnabled(false));
    if (_renderersReady) unawaited(_releaseRenderers());
    CallSystemUi.leave();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final setupIssue = _setupIssue;
    if (setupIssue != null) {
      return CallSetupNotice(issue: setupIssue, onClose: _closeCallScreen);
    }
    final l10n = AppLocalizations.of(context);
    final session = _session;
    final identity = session?.remoteNickname?.isNotEmpty == true
        ? session!.remoteNickname!
        : widget.chatId;
    final stateLabel = _stateLabel(session, l10n);

    return PopScope(
      canPop: !_canMinimize,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canMinimize) _minimizeCall();
      },
      child: Scaffold(
      backgroundColor: StellarColors.bgPrimary,
      body: Stack(
        children: [
          Positioned.fill(
            child: Image.asset(
              'assets/images/chat_background.png',
              fit: BoxFit.cover,
            ),
          ),
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black.withOpacity(0.42),
            ),
          ),
          if (session?.state == CallState.connected &&
              session?.remoteVideoEnabled == true)
            Positioned.fill(
              child: RTCVideoView(
                _remoteRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
              ),
            ),
          if (session?.state == CallState.connected &&
              session?.localVideoEnabled == true)
            Positioned(
              top: 60,
              right: 16,
              child: Container(
                width: 100,
                height: 140,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white24),
                ),
                child: RTCVideoView(_localRenderer, mirror: _frontCamera),
              ),
            ),
          SafeArea(
            child: Column(
          children: [
            Row(
              children: [
                if (_canMinimize)
                  IconButton(
                    tooltip: stellarText(context, 'Minimize call'),
                    onPressed: _minimizeCall,
                    icon: const Icon(Icons.keyboard_arrow_down),
                    color: Colors.white,
                  ),
                const Spacer(),
              ],
            ),
            const SizedBox(height: 8),
            if (session?.remoteVideoEnabled != true)
              StellarAvatar(seed: identity, label: identity, size: 120),
            const SizedBox(height: 24),
            Text(identity, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.lock, size: 14, color: StellarColors.success),
                const SizedBox(width: 6),
                Text(stateLabel, style: const TextStyle(color: StellarColors.textSecondary)),
              ],
            ),
            const SizedBox(height: 8),
            if (session?.state == CallState.connected)
              Text(
                _formatElapsed(session!.elapsed),
                style: const TextStyle(
                  color: StellarColors.textSecondary,
                  fontSize: 14,
                ),
              ),
            const Spacer(),
            if (ref.watch(isUnlockedProvider))
              TextButton.icon(
              onPressed: () => _showSafetyNumberCompare(context),
              icon: const Icon(Icons.verified_user_outlined, size: 16, color: StellarColors.accentBlue),
              label: Text(l10n.verifySafetyNumber, style: const TextStyle(color: StellarColors.accentBlue)),
            ),
            const SizedBox(height: 24),
            if (widget.incoming &&
                (_session == null || _session?.state == CallState.ringing))
              _buildIncomingControls()
            else
              CallControlDock(
              muted: _microphone.muted,
              speakerOn: _speakerOn,
              cameraOff: session?.localVideoEnabled != true,
              cameraBusy: _cameraSwitching || session?.state != CallState.connected,
              showCameraControls: true,
              onToggleCamera: _toggleVideo,
              onFlipCamera: () async {
                try {
                  await _callCoordinator?.switchCamera();
                  if (mounted) setState(() => _frontCamera = !_frontCamera);
                } catch (_) {
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(stellarFriendlyError(context))),
                    );
                  }
                }
              },
              onToggleMute: () {
                setState(() => _microphone.setMuted(!_microphone.muted));
              },
              onToggleSpeaker: () async {
                final next = !_speakerOn;
                setState(() => _speakerOn = next);
                await _callCoordinator?.setSpeakerphone(next);
                unawaited(_syncProximity());
              },
              onAddParticipant: session?.state == CallState.connected
                  ? () => unawaited(addParticipantToActiveCall(
                        context: context,
                        ref: ref,
                        session: session!,
                      ))
                  : null,
              onEndCall: () async {
                await _callCoordinator?.endActiveCall(expectedCallId: _session?.callId ?? '');
                if (mounted) _closeCallScreen();
              },
            ),
            const SizedBox(height: 32),
            ],
          ),
        ),
        ],
      ),
      ),
    );
  }

  Widget _buildIncomingControls() {
    return IncomingCallActions(
      onAnswer: () async {
        await _callCoordinator?.answerIncomingCall();
      },
      onDecline: () async {
        await _callCoordinator?.rejectIncomingCall();
        if (mounted) _closeCallScreen();
      },
    );
  }

  String _stateLabel(CallSession? session, AppLocalizations l10n) {
    switch (session?.state) {
      case CallState.ringing:
        return l10n.ringing;
      case CallState.answering:
        return l10n.answering;
      case CallState.connecting:
        return l10n.connecting;
      case CallState.reconnecting:
        return l10n.reconnecting;
      case CallState.connected:
        return l10n.encryptedCallInProgress;
      case CallState.ended:
        return l10n.callEnded;
      case CallState.failed:
        return l10n.callFailed;
      case null:
        return 'Connecting…';
    }
  }

  String _formatElapsed(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');

    if (hours > 0) {
      return '$hours:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }

  void _showSafetyNumberCompare(BuildContext context) {
    final remote = _session?.remoteNickname;
    if (remote != null && remote.isNotEmpty && ref.read(isUnlockedProvider)) {
      verifyContact(context, remote, allowCamera: false);
    }
  }
}
