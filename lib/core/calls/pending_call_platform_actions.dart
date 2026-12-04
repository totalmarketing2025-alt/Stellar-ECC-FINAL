import '../../domain/models/call_session.dart';
import 'call_platform_bridge.dart';

/// Keeps Android call actions queued by call ID while the incoming offer is
/// waiting for the asynchronous platform call-state check.
class PendingCallPlatformActions {
  PendingCallPlatformActions({DateTime Function()? now})
      : _now = now ?? DateTime.now;

  static const Duration _retention = Duration(minutes: 2);
  static const int _maxPendingActions = 64;

  final DateTime Function() _now;
  final Map<String, _QueuedAction> _actions = <String, _QueuedAction>{};

  void put(CallPlatformAction action) {
    _purgeExpired();
    if ((action.action != 'answer' &&
            action.action != 'reject' &&
            action.action != 'end') ||
        action.callId.isEmpty ||
        action.remoteNickname.trim().isEmpty) {
      return;
    }

    _actions[action.callId] = _QueuedAction(action, _now());
    while (_actions.length > _maxPendingActions) {
      _actions.remove(_actions.keys.first);
    }
  }

  /// Takes only an action whose complete identity matches the accepted offer.
  /// Actions for other calls remain queued until their own offer is resolved.
  CallPlatformAction? takeFor(CallSession session) {
    _purgeExpired();
    final queued = _actions.remove(session.callId);
    if (queued == null) return null;

    final action = queued.action;
    final expectedKind =
        session.kind == CallKind.video ? 'video' : 'voice';
    final sessionPeer = session.remoteNickname?.trim().toLowerCase();
    final actionPeer = action.remoteNickname.trim().toLowerCase();

    if (action.kind != expectedKind ||
        sessionPeer == null ||
        sessionPeer.isEmpty ||
        actionPeer != sessionPeer ||
        (action.chatId != null &&
            action.chatId!.isNotEmpty &&
            action.chatId != session.chatId)) {
      return null;
    }
    return action;
  }

  void remove(String callId) {
    _actions.remove(callId);
  }

  void clear() {
    _actions.clear();
  }

  void _purgeExpired() {
    final cutoff = _now().subtract(_retention);
    _actions.removeWhere((_, value) => value.receivedAt.isBefore(cutoff));
  }
}

class _QueuedAction {
  const _QueuedAction(this.action, this.receivedAt);

  final CallPlatformAction action;
  final DateTime receivedAt;
}
