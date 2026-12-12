import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/calls/call_coordinator.dart';
import '../../core/calls/group_call_coordinator.dart';
import '../../core/calls/minimized_call.dart';
import '../../domain/models/call_session.dart';
import '../../domain/models/group_call_room.dart';
import '../../l10n/stellar_translations.dart';
import '../state/app_providers.dart';

class ActiveCallMiniOverlay extends ConsumerStatefulWidget {
  const ActiveCallMiniOverlay({required this.router, super.key});

  final GoRouter router;

  @override
  ConsumerState<ActiveCallMiniOverlay> createState() =>
      _ActiveCallMiniOverlayState();
}

class _ActiveCallMiniOverlayState
    extends ConsumerState<ActiveCallMiniOverlay> {
  StreamSubscription<CallSession?>? _directSubscription;
  StreamSubscription<GroupCallRoom?>? _groupSubscription;
  CallCoordinator? _directCoordinator;
  GroupCallCoordinator? _groupCoordinator;
  String? _boundNickname;
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && ref.read(minimizedCallProvider) != null) setState(() {});
    });
  }

  void _bind(String nickname) {
    if (_boundNickname == nickname) return;
    _directSubscription?.cancel();
    _groupSubscription?.cancel();
    _boundNickname = nickname;
    _directCoordinator = ref.read(callCoordinatorProvider);
    _groupCoordinator = ref.read(groupCallCoordinatorProvider);
    _directSubscription = _directCoordinator!.sessionStream.listen((session) {
      final minimized = ref.read(minimizedCallProvider);
      if (minimized == null || minimized.isGroup) return;
      if (session == null ||
          session.callId != minimized.callId ||
          session.state == CallState.ended ||
          session.state == CallState.failed) {
        ref.read(minimizedCallProvider.notifier).state = null;
      }
      if (mounted) setState(() {});
    });
    _groupSubscription = _groupCoordinator!.roomStream.listen((room) {
      final minimized = ref.read(minimizedCallProvider);
      if (minimized == null || !minimized.isGroup) return;
      if (room == null || room.roomId != minimized.callId ||
          room.phase == GroupCallPhase.ended ||
          room.phase == GroupCallPhase.failed) {
        ref.read(minimizedCallProvider.notifier).state = null;
      }
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _directSubscription?.cancel();
    _groupSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final nickname = ref.watch(localNicknameProvider);
    final isUnlocked = ref.watch(isUnlockedProvider);
    if (nickname != null && nickname.isNotEmpty) {
      _bind(nickname);
    }

    final minimized = ref.watch(minimizedCallProvider);
    if (!isUnlocked || minimized == null || nickname == null || nickname.isEmpty) {
      return const SizedBox.shrink();
    }

    final session = minimized.isGroup
        ? null
        : _directCoordinator?.activeSession;
    final room = minimized.isGroup ? _groupCoordinator?.activeRoom : null;
    final isLive = minimized.isGroup
        ? room?.roomId == minimized.callId &&
            room?.phase != GroupCallPhase.ended &&
            room?.phase != GroupCallPhase.failed
        : session?.callId == minimized.callId &&
            session?.state != CallState.ended &&
            session?.state != CallState.failed;
    if (!isLive) return const SizedBox.shrink();

    final contextLabel = minimized.isVideo
        ? 'Minimized video call'
        : 'Minimized voice call';
    final subtitle = minimized.isGroup
        ? '${stellarText(context, 'Group call')} · ${room?.participantCount ?? 1}'
        : _status(context, session!);
    final elapsed = minimized.isGroup
        ? _elapsed(room?.joinedAt)
        : _formatDuration(session!.elapsed);
    final bottom = MediaQuery.viewInsetsOf(context).bottom +
        MediaQuery.viewPaddingOf(context).bottom +
        16;

    return Positioned(
      left: 12,
      right: 12,
      bottom: bottom,
      child: Material(
        color: Colors.transparent,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xFF181725).withOpacity(0.96),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: const Color(0xFF7957E8)),
            boxShadow: const [
              BoxShadow(color: Colors.black38, blurRadius: 16, offset: Offset(0, 6)),
            ],
          ),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  button: true,
                  label: stellarText(context, 'Return to call'),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => _restore(minimized),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                      child: Row(
                        children: [
                          Icon(
                            minimized.isVideo ? Icons.videocam : Icons.call,
                            color: const Color(0xFF9E80FF),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  minimized.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '$contextLabel · $subtitle · $elapsed',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Icon(Icons.open_in_full, color: Colors.white70),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: stellarText(context, 'End call'),
                color: const Color(0xFFFF7373),
                icon: const Icon(Icons.call_end),
                onPressed: () => _end(minimized),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _status(BuildContext context, CallSession session) {
    switch (session.state) {
      case CallState.ringing:
        return stellarText(context, 'Calling');
      case CallState.answering:
      case CallState.connecting:
        return stellarText(context, 'Connecting');
      case CallState.reconnecting:
        return stellarText(context, 'Reconnecting');
      case CallState.connected:
        return stellarText(context, 'Connected');
      case CallState.ended:
        return stellarText(context, 'Call ended');
      case CallState.failed:
        return stellarText(context, 'Call failed');
    }
  }

  String _elapsed(DateTime? joinedAt) => joinedAt == null
      ? '00:00'
      : _formatDuration(DateTime.now().difference(joinedAt));

  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _restore(MinimizedCall call) {
    ref.read(restoredCallSpeakerOnProvider.notifier).state = call.speakerOn;
    ref.read(minimizedCallProvider.notifier).state = null;
    final chatId = Uri.encodeComponent(call.chatId);
    if (call.isGroup) {
      widget.router.go('/group/call/$chatId?video=${call.isVideo ? 1 : 0}');
    } else {
      widget.router.go('/call/${call.kind.name}/$chatId');
    }
  }

  Future<void> _end(MinimizedCall call) async {
    ref.read(minimizedCallProvider.notifier).state = null;
    ref.read(restoredCallSpeakerOnProvider.notifier).state = null;
    if (call.isGroup) {
      await _groupCoordinator?.leaveRoom();
    } else {
      await _directCoordinator?.endActiveCall(expectedCallId: call.callId);
      if (_directCoordinator?.activeSession != null) return;
    }
    if (!mounted) return;
    widget.router.go('/chat/${Uri.encodeComponent(call.chatId)}');
  }
}
