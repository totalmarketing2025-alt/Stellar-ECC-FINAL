enum MinimizedCallKind { voice, video, groupVoice, groupVideo }

class MinimizedCall {
  const MinimizedCall({
    required this.kind,
    required this.chatId,
    required this.callId,
    required this.title,
    required this.speakerOn,
  });

  final MinimizedCallKind kind;
  final String chatId;
  final String callId;
  final String title;
  final bool speakerOn;

  bool get isGroup =>
      kind == MinimizedCallKind.groupVoice ||
      kind == MinimizedCallKind.groupVideo;

  bool get isVideo =>
      kind == MinimizedCallKind.video ||
      kind == MinimizedCallKind.groupVideo;
}
