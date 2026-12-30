/// Delivery/read lifecycle of a message, mirrored in the `status` column
/// of the `message` table (core/storage/database.dart).
enum MessageStatus { sending, sent, delivered, read, failed, keyChanged }

class Message {
  const Message({
    required this.messageId,
    required this.chatId,
    required this.senderId,
    required this.bodyPlaintext,
    required this.sentAt,
    required this.expiresAt,
    this.localSequence,
    this.deliveredAt,
    this.readAt,
    this.replyToId,
    this.status = MessageStatus.sending,
    this.reactions = const [],
    this.mediaBlobId,
    this.mediaMimeType,
    this.editedAt,
    this.editRevision = 0,
    this.isDeleted = false,
    this.isPinned = false,
    this.attachmentViewMode = 'normal',
    this.attachmentViewSeconds = 0,
    this.attachmentViewOpenedAt,
  });

  final String messageId;
  final String chatId;
  final String senderId;
  final String bodyPlaintext;
  final DateTime sentAt;
  final DateTime expiresAt;
  // Local pagination cursor only. It is never sent to another device.
  final int? localSequence;
  final DateTime? deliveredAt;
  final DateTime? readAt;
  final String? replyToId;
  final MessageStatus status;
  final List<Reaction> reactions;
  final String? mediaBlobId;
  final String? mediaMimeType;
  final DateTime? editedAt;
  final int editRevision;
  final bool isDeleted;
  final bool isPinned;
  final String attachmentViewMode;
  final int attachmentViewSeconds;
  final DateTime? attachmentViewOpenedAt;

  bool get isEphemeralAttachment => attachmentViewMode != 'normal';

  Duration get timeUntilExpiry => expiresAt.difference(DateTime.now());
  bool get isExpired => timeUntilExpiry.isNegative;

  Message copyWith({
    MessageStatus? status,
    DateTime? deliveredAt,
    DateTime? readAt,
    List<Reaction>? reactions,
    DateTime? editedAt,
    int? editRevision,
    bool? isDeleted,
    bool? isPinned,
  }) {
    return Message(
      messageId: messageId,
      chatId: chatId,
      senderId: senderId,
      bodyPlaintext: bodyPlaintext,
      sentAt: sentAt,
      expiresAt: expiresAt,
      localSequence: localSequence,
      deliveredAt: deliveredAt ?? this.deliveredAt,
      readAt: readAt ?? this.readAt,
      replyToId: replyToId,
      status: status ?? this.status,
      reactions: reactions ?? this.reactions,
      mediaBlobId: mediaBlobId,
      mediaMimeType: mediaMimeType,
      editedAt: editedAt ?? this.editedAt,
      editRevision: editRevision ?? this.editRevision,
      isDeleted: isDeleted ?? this.isDeleted,
      isPinned: isPinned ?? this.isPinned,
      attachmentViewMode: attachmentViewMode,
      attachmentViewSeconds: attachmentViewSeconds,
      attachmentViewOpenedAt: attachmentViewOpenedAt,
    );
  }

  factory Message.fromRow(Map<String, Object?> row) {
    return Message(
      localSequence: row['local_sequence'] as int?,
      messageId: row['message_id'] as String,
      chatId: row['chat_id'] as String,
      senderId: row['sender_id'] as String,
      bodyPlaintext: row['body_plaintext'] as String? ?? '',
      sentAt: DateTime.fromMillisecondsSinceEpoch((row['sent_at'] as int) * 1000),
      expiresAt: DateTime.fromMillisecondsSinceEpoch((row['expires_at'] as int) * 1000),
      deliveredAt: row['delivered_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((row['delivered_at'] as int) * 1000),
      readAt: row['read_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((row['read_at'] as int) * 1000),
      replyToId: row['reply_to_id'] as String?,
      mediaBlobId: row['media_blob_id'] as String?,
      mediaMimeType: row['media_mime_type'] as String?,
      editedAt: row['edited_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((row['edited_at'] as int) * 1000),
      editRevision: row['edit_revision'] as int? ?? 0,
      isDeleted: (row['is_deleted'] as int? ?? 0) == 1,
      isPinned: (row['is_pinned'] as int? ?? 0) == 1,
      attachmentViewMode:
          row['attachment_view_mode'] as String? ?? 'normal',
      attachmentViewSeconds:
          row['attachment_view_seconds'] as int? ?? 0,
      attachmentViewOpenedAt: row['attachment_view_opened_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (row['attachment_view_opened_at'] as int) * 1000,
            ),
      status: MessageStatus.values.firstWhere(
        (s) => s.name == row['status'],
        orElse: () => MessageStatus.sent,
      ),
    );
  }
}

class Reaction {
  const Reaction({required this.messageId, required this.senderId, required this.emoji});
  final String messageId;
  final String senderId;
  final String emoji;
}
