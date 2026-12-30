import 'dart:async';

import 'package:flutter/material.dart';
import '../../../core/calls/call_compatibility.dart';
import 'call_setup_notice.dart';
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
import '../../widgets/call_control_dock.dart';
import 'add_participant_to_call_dialog.dart';
import '../../widgets/stellar_avatar.dart';
import '../../widgets/incoming_call_actions.dart';
import '../../../core/security/debug_event.dart';

class VideoCallScreen extends ConsumerStatefulWidget {
  const VideoCallScreen({
    super.key,
    required this.chatId,
    this.incoming = false,
  });
  final String chatId;
  final bool incoming;

  @override
  ConsumerState<VideoCallScreen> createState() => _VideoCallScreenState();
}

class _VideoCallScreenState extends ConsumerState<VideoCallScreen> {
  final _localRenderer = RTCVideoRenderer();
  final _remoteRenderer = RTCVideoRenderer();
  CallCoordinator? _callCoordinator;
  late CallMicrophone _microphone;
  bool _speakerOn = true;
  bool _cameraSwitching = false;
  bool _frontCamera = true;
  Offset _pipOffset = const Offset(16, 60);
  CallSession? _session;
  bool _closingCallScreen = false;
  CallSetupIssue? _setupIssue;
  late final ProviderContainer _container;
  bool _renderersReady = false;
  Timer? _elapsedTimer;
  StreamSubscription<CallSession?>? _sessionSubscription;

  @override
  void initState() {
    super.initState();
    _container = ProviderScope.containerOf(context, listen: false);
    CallSystemUi.enter();
    _speakerOn = ref.read(restoredCallSpeakerOnProvider) ?? true;
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;
    _microphone = ref.read(callCoordinatorProvider)
        .microphoneFor(widget.chatId, CallKind.video);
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

    final active = coordinator.activeSession;
    final hasExistingSession = active != null &&
        active.localChatId == widget.chatId &&
        active.kind == CallKind.video &&
        active.state != CallState.ended && active.state != CallState.failed;
    if (hasExistingSession) {
      setState(() {
        _microphone = coordinator.microphoneFor(widget.chatId, CallKind.video);
        _session = active;
      });
    }

    _sessionSubscription = coordinator.sessionStream.listen((session) {
      if (!mounted) return;
      if (session == null) {
        if (_session != null) {
          _closeCallScreen();
        }
        return;
      }
      if (session.localChatId != widget.chatId ||
          session.kind != CallKind.video) {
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
    });

    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _session?.state == CallState.connected) {
        setState(() {});
      }
    });

    coordinator.attachRenderers(
      local: _localRenderer,
      remote: _remoteRenderer,
    );
    _syncProximity();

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
        video: true,
      );

      if (mounted) setState(() {});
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
            kind: CallKind.video,
            state: CallState.failed,
            remoteNickname: remoteNickname,
          );
        });
      }
      debugEvent('VIDEO_CALL_START_FAILED');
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
    await ref.read(callPlatformBridgeProvider).setCallProximityEnabled(
          _session?.state == CallState.connected && !_speakerOn,
        );
  }

  void _minimizeCall() {
    final session = _callCoordinator?.activeSession ?? _session;
    if (!_canMinimize || session == null || session.callId.isEmpty) return;
    ref.read(minimizedCallProvider.notifier).state = MinimizedCall(
      kind: MinimizedCallKind.video,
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
    _sessionSubscription?.cancel();
    _elapsedTimer?.cancel();

    final coordinator = _callCoordinator;
    final session = coordinator?.activeSession;

    final upgradingToGroup =
        _container.read(groupCallCoordinatorProvider).isDirectUpgradeInProgress;
    if (coordinator != null &&
        session != null &&
        session.callId == _session?.callId &&
        !session.isTerminal &&
        session.localChatId == widget.chatId &&
        session.kind == CallKind.video) {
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

  String get _identity {
    final nickname = _session?.remoteNickname;
    if (nickname != null && nickname.isNotEmpty) {
      return nickname;
    }

    if (widget.chatId.startsWith('direct_')) {
      return widget.chatId.substring('direct_'.length);
    }

    return widget.chatId;
  }

  String _stateLabel(CallState? state, AppLocalizations l10n) {
    switch (state) {
      case CallState.ringing:
        return l10n.ringing;
      case CallState.answering:
        return l10n.answering;
      case CallState.connecting:
        return l10n.connecting;
      case CallState.reconnecting:
        return l10n.reconnecting;
      case CallState.connected:
        return l10n.encryptedVideoCall;
      case CallState.ended:
        return l10n.callEnded;
      case CallState.failed:
        return l10n.callFailed;
      case null:
        return l10n.connecting;
    }
  }

  String _formatElapsed() {
    final connectedAt = _session?.connectedAt;
    if (connectedAt == null) {
      return '00:00';
    }

    final elapsed = DateTime.now().difference(connectedAt);
    final totalSeconds = elapsed.inSeconds < 0 ? 0 : elapsed.inSeconds;
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;

    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  bool get _showLocalPreview =>
      _session?.state == CallState.connected &&
      _session?.localVideoEnabled == true;

  bool get _showCallHeader => _session != null;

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

  @override
  Widget build(BuildContext context) {
    final setupIssue = _setupIssue;
    if (setupIssue != null) {
      return CallSetupNotice(issue: setupIssue, onClose: _closeCallScreen);
    }
    final l10n = AppLocalizations.of(context);
    return PopScope(
      canPop: !_canMinimize,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canMinimize) _minimizeCall();
      },
      child: Scaffold(
      backgroundColor: Colors.black,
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
          if (_session?.state == CallState.connected &&
              _session?.remoteVideoEnabled == true)
            Positioned.fill(
              child: RTCVideoView(
                _remoteRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
              ),
            ),
          if (_session?.remoteVideoEnabled != true)
            Center(child: StellarAvatar(
              seed: _identity,
              label: _identity,
              size: 120,
            )),
          if (_showCallHeader) Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: SafeArea(
              child: Row(
                children: [
                  if (_canMinimize)
                    IconButton(
                      tooltip: stellarText(context, 'Minimize call'),
                      onPressed: _minimizeCall,
                      icon: const Icon(Icons.keyboard_arrow_down),
                      color: Colors.white,
                      visualDensity: VisualDensity.compact,
                    ),
                  const Icon(
                    Icons.lock,
                    size: 14,
                    color: StellarColors.success,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    _identity,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    _stateLabel(_session?.state, l10n),
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                  if (_session?.state == CallState.connected) ...[
                    const SizedBox(width: 8),
                    Text(
                      _formatElapsed(),
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_showLocalPreview) Positioned(
            left: _pipOffset.dx,
            top: _pipOffset.dy,
            child: GestureDetector(
              onPanUpdate: (details) => setState(() => _pipOffset += details.delta),
              child: Container(
                width: 100,
                height: 140,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white24),
                ),
                clipBehavior: Clip.antiAlias,
                child: RTCVideoView(_localRenderer, mirror: _frontCamera),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 32,
            child: SafeArea(
              child: Column(
                children: [
                  if (widget.incoming &&
                      (_session == null ||
                          _session?.state == CallState.ringing))
                    _buildIncomingControls()
                  else
                    CallControlDock(
                    muted: _microphone.muted,
                    speakerOn: _speakerOn,
                    cameraOff: _session?.localVideoEnabled != true,
                    showCameraControls: true,
                    cameraBusy: _cameraSwitching ||
                         _session?.state != CallState.connected,
                    onToggleMute: () {
                      setState(() => _microphone.setMuted(!_microphone.muted));
                    },
                    onToggleSpeaker: () async {
                      final next = !_speakerOn;
                      setState(() => _speakerOn = next);
                      await _callCoordinator?.setSpeakerphone(next);
                      unawaited(_syncProximity());
                    },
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
                    onAddParticipant: _session?.state == CallState.connected
                        ? () => unawaited(addParticipantToActiveCall(
                              context: context,
                              ref: ref,
                              session: _session!,
                            ))
                        : null,
                    onEndCall: () async {
                      await _callCoordinator?.endActiveCall(expectedCallId: _session?.callId ?? '');
                      if (mounted) _closeCallScreen();
                    },
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
