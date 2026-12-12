enum CallState { ringing, answering, connecting, reconnecting, connected, ended, failed }
enum CallKind { voice, video }

class CallSession {
  const CallSession({
    required this.callId,
    required this.chatId,
    required this.kind,
    required this.state,
    this.connectedAt,
    this.remoteNickname,
    String? localChatId,
    this.isSafetyNumberVerified = false,
    this.localVideoEnabled = false,
    this.remoteVideoEnabled = false,
  }) : _localChatId = localChatId;

  final String callId;
  final String chatId;
  final String? _localChatId;
  final CallKind kind;
  final CallState state;
  final DateTime? connectedAt;
  final String? remoteNickname;
  final bool isSafetyNumberVerified;
  /// Actual outgoing camera state; independent of the initial call kind.
  final bool localVideoEnabled;
  /// Authenticated camera state last advertised by the other participant.
  final bool remoteVideoEnabled;

  // The wire chatId belongs to the caller. On the receiving phone the
  // direct conversation is indexed by the authenticated caller's nickname.
  String get localChatId {
    final resolved = _localChatId;
    if (resolved != null && resolved.isNotEmpty) return resolved;
    final peer = remoteNickname?.trim().toLowerCase();
    return peer == null || peer.isEmpty ? chatId : 'direct_$peer';
  }

  bool get isTerminal => state == CallState.ended || state == CallState.failed;

  bool get canAcceptAnswer => state == CallState.ringing;

  Duration get elapsed =>
      connectedAt == null ? Duration.zero : DateTime.now().difference(connectedAt!);

  CallSession copyWith({
    CallState? state,
    String? localChatId,
    DateTime? connectedAt,
    bool? localVideoEnabled,
    bool? remoteVideoEnabled,
  }) => CallSession(
        callId: callId,
        chatId: chatId,
        localChatId: localChatId ?? _localChatId,
        kind: kind,
        state: state ?? this.state,
        connectedAt: connectedAt ?? this.connectedAt,
        remoteNickname: remoteNickname,
        isSafetyNumberVerified: isSafetyNumberVerified,
        localVideoEnabled: localVideoEnabled ?? this.localVideoEnabled,
        remoteVideoEnabled: remoteVideoEnabled ?? this.remoteVideoEnabled,
      );
}
