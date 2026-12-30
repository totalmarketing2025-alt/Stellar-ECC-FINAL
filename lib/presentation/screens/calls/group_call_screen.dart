import 'dart:async';

import 'package:flutter/material.dart';
import '../../../core/calls/call_compatibility.dart';
import 'call_setup_notice.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:go_router/go_router.dart';

import '../../../core/calls/group_call_coordinator.dart';
import '../../../core/calls/group_call_protocol.dart';
import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../l10n/app_localizations.dart';
import '../../../domain/models/group_call_room.dart';
import '../../../core/calls/minimized_call.dart';
import '../../../core/calls/call_system_ui.dart';
import '../../state/app_providers.dart';
import '../../widgets/call_control_dock.dart';
import '../../widgets/stellar_avatar.dart';

class GroupCallScreen extends ConsumerStatefulWidget {
  const GroupCallScreen({
    super.key,
    required this.chatId,
    this.incoming = false,
    this.video = false,
  });
  final String chatId;
  final bool incoming;
  final bool video;

  @override
  ConsumerState<GroupCallScreen> createState() => _GroupCallScreenState();
}

class _GroupCallScreenState extends ConsumerState<GroupCallScreen> {
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  GroupCallCoordinator? _coordinator;
  StreamSubscription<GroupCallRoom?>? _subscription;
  GroupCallRoom? _room;
  bool _startedCall = false;
  bool _ending = false;
  bool _busyCamera = false;
  bool _speakerOn = true;
  bool _frontCamera = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    CallSystemUi.enter();
    _speakerOn = ref.read(restoredCallSpeakerOnProvider) ?? true;
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;
    unawaited(_init());
  }

  Future<void> _init() async {
    await _localRenderer.initialize();
    if (!mounted) {
      await _localRenderer.dispose();
      return;
    }
    final coordinator = ref.read(groupCallCoordinatorProvider);
    _coordinator = coordinator;
    coordinator.attachLocalRenderer(_localRenderer);
    _subscription = coordinator.roomStream.listen((room) {
      if (!mounted) return;
      if (room == null) {
        if (_startedCall) _close();
        return;
      }
      if (room.chatId != widget.chatId) return;
      setState(() {
        _room = room;
        _startedCall = true;
      });
      _syncProximity();
    });

    final existing = coordinator.activeRoom;
    if (existing != null) {
      if (existing.chatId != widget.chatId) {
        _showError(stellarText(context, 'Another group call is already in progress'));
        return;
      }
      setState(() {
        _room = existing;
        _startedCall = true;
      });
      _syncProximity();
      return;
    }
    if (widget.incoming) {
      _showError(stellarText(context, 'Group invitation has expired'));
      return;
    }
    try {
      await coordinator.startOutgoing(
        stillRequested: () => mounted && !_ending,
        chatId: widget.chatId,
        video: widget.video,
      );
    } on CallSetupIssue catch (issue) {
      if (mounted && !_ending) _showError(callSetupMessage(context, issue));
    } catch (_) {
      if (mounted && !_ending) _showError(stellarFriendlyError(context));
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    setState(() => _error = message);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  void _close() {
    if (_ending || !mounted) return;
    _ending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!ref.read(isUnlockedProvider)) {
        context.go('/unlock');
      } else {
        final direct = ref.read(callCoordinatorProvider).activeSession;
        if (direct != null) {
          final kind = direct.kind.name;
          context.go(
            '/call/$kind/${Uri.encodeComponent(direct.chatId)}',
          );
          return;
        }
        if (context.canPop()) {
        context.pop();
        } else {
          context.go('/chat/${Uri.encodeComponent(widget.chatId)}');
        }
      }
    });
  }

  Future<void> _endCall() async {
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;
    await _coordinator?.leaveRoom();
    if (mounted) _close();
  }

  bool get _canMinimize =>
      _room != null &&
      !_room!.isIncoming &&
      _room!.phase == GroupCallPhase.connected;

  Future<void> _syncProximity() async {
    await ref.read(callPlatformBridgeProvider).setCallProximityEnabled(
          _room?.phase == GroupCallPhase.connected && !_speakerOn,
        );
  }

  void _minimizeCall() {
    final room = _coordinator?.activeRoom ?? _room;
    if (!_canMinimize || room == null || room.roomId.isEmpty) return;
    final isVideo = room.video || room.localVideo ||
        room.remoteVideo.values.any((enabled) => enabled);
    ref.read(minimizedCallProvider.notifier).state = MinimizedCall(
      kind: isVideo
          ? MinimizedCallKind.groupVideo
          : MinimizedCallKind.groupVoice,
      chatId: room.chatId,
      callId: room.roomId,
      title: stellarText(context, 'Group call'),
      speakerOn: _speakerOn,
    );
    unawaited(ref.read(callPlatformBridgeProvider)
        .setCallProximityEnabled(false));
    context.go('/chat/${Uri.encodeComponent(room.chatId)}');
  }

  Future<void> _toggleVideo() async {
    final room = _room;
    if (room == null || _busyCamera || _coordinator?.canSwitchVideo != true) {
      return;
    }
    setState(() => _busyCamera = true);
    try {
      await _coordinator?.setVideoEnabled(!room.localVideo);
    } catch (_) {
      _showError(stellarFriendlyError(context));
    } finally {
      if (mounted) setState(() => _busyCamera = false);
    }
  }

  Future<void> _accept() async {
    try {
      await _coordinator?.acceptInvitation();
    } catch (_) {
      _showError(stellarFriendlyError(context));
      await _endCall();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    final coordinator = _coordinator;
    final activeRoom = coordinator?.activeRoom;
    coordinator?.detachLocalRenderer(_localRenderer);
    if (activeRoom?.chatId == widget.chatId) {
      if (ref.read(minimizedCallProvider)?.callId !=
          activeRoom?.roomId) {
        unawaited(coordinator!.leaveRoom());
      }
    }
    unawaited(ref.read(callPlatformBridgeProvider)
        .setCallProximityEnabled(false));
    _localRenderer.dispose();
    CallSystemUi.leave();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final room = _room;
    final nickname = ref.watch(localNicknameProvider) ?? stellarText(context, 'You');
    final peers = room?.members.where((name) => name != GroupCallProtocol.normalize(nickname))
        .toList() ?? <String>[];
    final showingVideo = room == null
        ? widget.video
        : room.video || room.localVideo ||
            room.remoteVideo.values.any((enabled) => enabled);
    return PopScope(
      canPop: !_canMinimize,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canMinimize) _minimizeCall();
      },
      child: Scaffold(
      backgroundColor: StellarColors.bgPrimary,
      appBar: AppBar(
        title: Text(showingVideo ? l10n.groupVideoCall : l10n.groupVoiceCall),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: l10n.leaveGroupCall,
          onPressed: _endCall,
        ),
        actions: [
          if (_canMinimize)
            IconButton(
              tooltip: stellarText(context, 'Minimize call'),
              onPressed: _minimizeCall,
              icon: const Icon(Icons.keyboard_arrow_down),
            ),
          if (room != null) Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Center(child: Text(
              '${room.participantCount}/${room.members.length} ${l10n.connected}',
              style: const TextStyle(color: StellarColors.textSecondary),
            )),
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(child: Image.asset(
            'assets/images/chat_background.png', fit: BoxFit.cover,
          )),
          Positioned.fill(child: ColoredBox(
            color: Colors.black.withOpacity(0.65),
          )),
          SafeArea(child: Column(
            children: [
              const SizedBox(height: 16),
              if (room?.isIncoming == true) ...[
                Text(l10n.groupInvitation(room!.inviter),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 18)),
                const SizedBox(height: 16),
              ] else if (room == null) ...[
                Text(_error ?? l10n.preparingEncryptedGroupCall,
                    textAlign: TextAlign.center),
              ] else ...[
                Text(room.phase == GroupCallPhase.connected
                    ? l10n.encryptedPeerToPeerGroupCall
                    : l10n.waitingForMembers,
                    style: const TextStyle(color: StellarColors.textSecondary)),
              ],
              const SizedBox(height: 12),
              Expanded(child: GridView.count(
                crossAxisCount: 2,
                padding: const EdgeInsets.all(12),
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 0.85,
                children: [
                  _callTile(
                    label: l10n.youLabel(nickname),
                    videoEnabled: room?.localVideo == true,
                    renderer: _localRenderer,
                    mirror: _frontCamera,
                    state: room?.isIncoming == true ? l10n.invited : l10n.inCall,
                  ),
                  for (final peer in peers)
                    _callTile(
                      label: peer,
                      videoEnabled: room?.remoteVideo[peer] ?? room?.video == true,
                      renderer: _coordinator?.rendererFor(peer),
                      state: _memberState(room?.connectionStates[peer], l10n),
                    ),
                ],
              )),
              if (room?.isIncoming == true) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      FilledButton.icon(
                        onPressed: _accept,
                        icon: const Icon(Icons.call),
                        label: Text(l10n.join),
                      ),
                      FilledButton.icon(
                        onPressed: () async {
                          await _coordinator?.declineInvitation();
                          if (mounted) _close();
                        },
                        style: FilledButton.styleFrom(
                          backgroundColor: StellarColors.danger,
                        ),
                        icon: const Icon(Icons.call_end),
                        label: Text(l10n.decline),
                      ),
                    ],
                  ),
                ),
              ] else if (room != null) ...[
                CallControlDock(
                  muted: _coordinator?.muted ?? false,
                  speakerOn: _speakerOn,
                  cameraOff: !room.localVideo,
                  cameraBusy: _busyCamera || _coordinator?.canSwitchVideo != true,
                  showCameraControls:
                       _coordinator?.isDirectUpgradeInProgress != true,
                  onToggleMute: () {
                    final coordinator = _coordinator;
                    if (coordinator == null ||
                        coordinator.activeRoom?.roomId != room.roomId) return;
                    unawaited(coordinator.toggleMute(!coordinator.muted));
                  },
                  onToggleSpeaker: () async {
                    final next = !_speakerOn;
                    await _coordinator?.setSpeakerphone(next);
                    if (mounted) setState(() => _speakerOn = next);
                    await _syncProximity();
                  },
                  onToggleCamera: _toggleVideo,
                  onFlipCamera: () async {
                    try {
                      await _coordinator?.switchCamera();
                      if (mounted) setState(() => _frontCamera = !_frontCamera);
                    } catch (_) {
                      _showError(stellarFriendlyError(context));
                    }
                  },
                  onEndCall: _endCall,
                ),
              ],
              const SizedBox(height: 20),
            ],
          )),
        ],
      ),
      ),
    );
  }

  String _memberState(GroupMemberCallState? state, AppLocalizations l10n) {
    switch (state) {
      case GroupMemberCallState.connected: return l10n.memberConnected;
      case GroupMemberCallState.joining: return l10n.connecting;
      case GroupMemberCallState.declined: return l10n.declined;
      case GroupMemberCallState.left: return l10n.memberLeft;
      case GroupMemberCallState.failed: return l10n.connectionLost;
      case GroupMemberCallState.invited:
      case null: return l10n.invited;
    }
  }

  Widget _callTile({
    required String label,
    required String state,
    required bool videoEnabled,
    required RTCVideoRenderer? renderer,
    bool mirror = false,
  }) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: StellarColors.bgElevated.withOpacity(0.92),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: StellarColors.accentPurple.withOpacity(0.4)),
    ),
    child: Stack(children: [
      Positioned.fill(child: videoEnabled && renderer != null
          ? RTCVideoView(renderer, mirror: mirror,
              objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)
          : Center(child: StellarAvatar(seed: label, label: label, size: 72))),
      Positioned(left: 0, right: 0, bottom: 0,
        child: Container(
          color: Colors.black54,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min, children: [
              Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(state, style: const TextStyle(
                  fontSize: 11, color: StellarColors.textSecondary)),
            ]),
        ),
      ),
    ]),
  );
}
