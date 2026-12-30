import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:uuid/uuid.dart';

import '../../core/storage/database.dart';
import '../../core/crypto/session_manager.dart';
import '../../core/crypto/group_crypto.dart';
import '../../core/network/relay_client.dart';
import '../../core/network/directory_client.dart';
import '../../core/network/envelope.dart';
import '../../core/network/outgoing_transport_outbox_service.dart';
import '../../core/media/media_attachment_service.dart';
import '../../core/media/attachment_payload.dart';
import '../../core/moderation/moderation_client.dart';
import '../../core/security/reputation_service.dart';
import '../../domain/models/message.dart';
import '../../domain/models/chat.dart';
import '../../core/security/debug_event.dart';

/// Coordinates: encrypt (SessionManager) -> persist locally as plaintext
/// in the ephemeral store (StellarDatabase) -> send ciphertext over the
/// relay (RelayClient). This is the seam most UI/state code should talk
/// to rather than reaching into crypto/storage/network directly.
class ChatRepository {
  ChatRepository({
    required this.db,
    required this.sessionManager,
    required this.groupCrypto,
    required this.relayClient,
    required this.directoryClient,
    required this.localNickname,
    this.mediaService,
    this.isBlocked,
    this.onTypingChanged,
    this.onChatChanged,
    this.onUploadProgress,
    this.onUploadFinished,
    required this.moderationClient,
  }) {
    transportOutbox = OutgoingTransportOutboxService(
      db: db,
      relayClient: relayClient,
      onRelaySent: _onTransportRelaySent,
      isBlocked: isBlocked,
      onUploadProgress: onUploadProgress,
      onUploadFinished: onUploadFinished,
    );

    relayClient.onReady = () async {
      await db.transportOutboxDao.wakeRetries();
      transportOutbox.scheduleFlush();
      unawaited(_retryPendingGroupKeySyncs());
    };

    unawaited(transportOutbox.start());
  }

  final StellarDatabase db;
  final SessionManager sessionManager;
  final GroupCrypto groupCrypto;
  final RelayClient relayClient;
  final DirectoryClient directoryClient;
  final String localNickname;
  final Future<bool> Function(String peer)? isBlocked;
  final MediaAttachmentService? mediaService;
  final ModerationClient moderationClient;
  final void Function(String chatId, String nickname, bool isTyping)?
      onTypingChanged;
  final void Function(String chatId)? onChatChanged;
  final void Function(String messageId, int receivedBytes, int totalBytes)?
      onUploadProgress;
  final void Function(String messageId)? onUploadFinished;

  static const messageEditWindow = Duration(minutes: 15);
  static const _typingSignalLifetime = Duration(seconds: 6);


  late final OutgoingTransportOutboxService transportOutbox;
  final Set<String> _groupKeySyncsInFlight = <String>{};
  final Set<String> _groupHistorySyncsInFlight = <String>{};
  final Map<String, DateTime> _groupHistorySyncRequestedAt = <String, DateTime>{};

  Future<void> dispose() async {
    relayClient.onReady = null;
    await transportOutbox.dispose();
  }


  Future<void> _onTransportRelaySent(String transportId) async {
    final transportRow = await db.transportOutboxDao.byId(transportId);
    if (transportRow == null) return;

    final transportType =
        transportRow['transport_type'] as String? ?? 'message';

    if (transportType == 'group_distribution') {
      // The distribution envelope is already encrypted and persisted.
      // Once handed to the relay, no message/moderation row is required.
      await db.transportOutboxDao.delete(transportId);
      debugEvent('GROUP_DISTRIBUTION_OUTBOX_COMPLETE');
      return;
    }

    if (transportType == 'ack' || transportType == 'control' ||
        transportType == 'group_control') {
      // ACKs and encrypted control messages do not have a chat-message row.
      // They are complete once the relay confirms durable acceptance.
      await db.transportOutboxDao.delete(transportId);

      debugEvent('CONTROL_OUTBOX_COMPLETE');
      return;
    }

    if (transportType != 'message' &&
        transportType != 'message_receipt') {
      throw StateError(
        'Unknown transport type: $transportType',
      );
    }

    final messageId = transportRow['message_id'] as String;
    final messageRow = await db.messageDao.byId(messageId);
    if (messageRow == null) {
      throw StateError(
        'Transport recovery source message missing: $messageId',
      );
    }

    final chatId = messageRow['chat_id'] as String;
    final chatRow = await db.chatDao.byId(chatId);
    final isGroup = chatRow?['chat_type'] == 'group';

    List<Map<String, Object?>>? groupTransports;

    if (isGroup) {
      groupTransports =
          await db.transportOutboxDao.forMessageId(messageId);

      final unfinishedTransports = groupTransports
          .where((row) => row['state'] != 'relay_sent')
          .toList();

      if (unfinishedTransports.isNotEmpty) {
        await db.transportOutboxDao.defer(transportId);

        debugEvent('GROUP_TRANSPORT_WAITING');
        return;
      }
    }

    await db.messageDao.markSent(messageId);

    if (isGroup) {
      for (final transport in groupTransports!) {
        final id = transport['transport_id'] as String;
        await db.transportOutboxDao.delete(id);
      }
    } else {
      await db.transportOutboxDao.delete(transportId);
    }

    debugEvent('TRANSPORT_OUTBOX_COMPLETE');
    onChatChanged?.call(chatId);
  }

  static const String _ackPrefix = 'STELLAR_ACK_V1:';

  Uint8List _encodeDeliveryAck(Uint8List deliveryToken) {
    return Uint8List.fromList(
      utf8.encode('$_ackPrefix${base64Encode(deliveryToken)}'),
    );
  }

  Uint8List? _decodeDeliveryAck(Uint8List plaintextBytes) {
    // Ordinary Signal plaintext may contain arbitrary binary bytes.
    // A malformed UTF-8 sequence is not an ACK and must not break receive.
    late final String text;
    try {
      text = utf8.decode(plaintextBytes, allowMalformed: false);
    } on FormatException {
      return null;
    }

    if (!text.startsWith(_ackPrefix)) {
      return null;
    }

    try {
      final token = Uint8List.fromList(
        base64Decode(text.substring(_ackPrefix.length)),
      );
      return token.length == 16 ? token : null;
    } on FormatException {
      return null;
    }
  }

  final _uuid = const Uuid();

  Future<void> setChatPinned(String chatId, bool pinned) =>
      db.chatDao.setPinned(chatId, pinned);

  Future<void> deleteLocalChat(String chatId) async {
    final media = await db.chatDao.deleteLocalChat(chatId);
    for (final row in media) {
      final blobId = row['blob_id'] as String;
      final path = row['file_path'] as String;
      // Destroy the encryption key first, then remove ciphertext on disk.
      if (mediaService != null) await mediaService!.wipeAttachmentKey(blobId);
      if (path.isNotEmpty && await File(path).exists()) await File(path).delete();
    }
  }

  Future<void> deleteLocalDirectChat(String chatId) => deleteLocalChat(chatId);

  Future<List<Chat>> loadChats() async {
    final rows = await db.chatDao.all(
      localNickname: localNickname,
    );
    return rows.map(Chat.fromRow).toList();
  }

  Future<List<Message>> loadMessages(String chatId) async {
    final rows = await db.messageDao.forChat(chatId);
    return _hydrateMessages(rows);
  }

  /// Backfills locally missing, unexpired messages from the other active
  /// members whenever a group is opened. Message IDs make repeated syncs safe.
  Future<void> syncGroupHistory(String groupId) async {
    final group = await db.chatDao.byId(groupId);
    if (group == null || group['chat_type'] != 'group') return;
    final state = await db.chatDao.groupMembershipState(groupId);
    if (state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        !await db.chatDao.isGroupMember(groupId, localNickname)) {
      return;
    }

    final normalizedId = groupId.trim().toLowerCase();
    if (_groupHistorySyncsInFlight.contains(normalizedId)) return;
    final now = DateTime.now();
    final previous = _groupHistorySyncRequestedAt[normalizedId];
    if (previous != null && now.difference(previous) < const Duration(minutes: 2)) {
      return;
    }
    _groupHistorySyncsInFlight.add(normalizedId);
    _groupHistorySyncRequestedAt[normalizedId] = now;
    try {
      final membershipEpoch = state['membership_epoch'] as int? ?? 1;
      final request = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_HISTORY_REQUEST_V1:'
          '${jsonEncode({
            'groupId': groupId,
            'requestId': _uuid.v4(),
            'membershipEpoch': membershipEpoch,
          })}',
        ),
      );
      final members = await db.chatDao.groupMembers(groupId);
      for (final member in members) {
        final peer = member['nickname'] as String? ?? '';
        if (peer.isEmpty || peer.toLowerCase() == localNickname.toLowerCase()) {
          continue;
        }
        try {
          await _enqueuePairwiseControl(peer, request);
        } catch (_) {
          debugEvent('GROUP_HISTORY_REQUEST_FAILED');
        }
      }
      await transportOutbox.flush();
    } finally {
      _groupHistorySyncsInFlight.remove(normalizedId);
    }
  }

  static const int chatHistoryPageSize = 60;

  Future<List<Message>> loadRecentMessages(String chatId) async {
    final rows = await db.messageDao.recentForChat(
      chatId,
      limit: chatHistoryPageSize,
    );
    return _hydrateMessages(rows);
  }

  Future<List<Message>> loadOlderMessages({
    required String chatId,
    required Message before,
  }) async {
    final rows = await db.messageDao.olderForChat(
      chatId,
      beforeSentAt: before.sentAt.millisecondsSinceEpoch ~/ 1000,
      beforeMessageId: before.messageId,
      beforeLocalSequence: before.localSequence,
      limit: chatHistoryPageSize,
    );
    return _hydrateMessages(rows);
  }

  Future<List<String>> loadChatSenders(String chatId) =>
      db.messageDao.sendersInChat(chatId);

  Future<List<Message>> searchChatMessages({
    required String chatId,
    required String query,
    String? senderNickname,
  }) async {
    final normalized = query.trim();
    final sender = senderNickname?.trim();
    if (normalized.isEmpty && (sender == null || sender.isEmpty)) {
      return const [];
    }
    final rows = await db.messageDao.searchChat(
      chatId,
      normalized,
      senderNickname: sender == null || sender.isEmpty ? null : sender,
    );
    return _hydrateMessages(rows);
  }

  Future<List<Message>> _hydrateMessages(
    List<Map<String, Object?>> rows,
  ) async {
    if (rows.isEmpty) return const [];
    final messages = rows.map(Message.fromRow).toList(growable: false);
    final reactions = await db.reactionDao.forMessages(
      messages.map((message) => message.messageId),
    );
    return messages.map((message) {
      final reactionRows = reactions[message.messageId] ?? const [];
      return message.copyWith(
        reactions: reactionRows.map((reaction) {
          return Reaction(
            messageId: reaction['message_id'] as String,
            senderId: reaction['sender_id'] as String,
            emoji: reaction['emoji'] as String,
          );
        }).toList(growable: false),
      );
    }).toList(growable: false);
  }

  Future<void> markChatRead(String chatId) async {
    final newlyRead = await db.messageDao.markChatRead(
      chatId: chatId,
      localNickname: localNickname,
    );

    for (final row in newlyRead) {
      final sender = row['sender_id'];
      final rawToken = row['delivery_token'];

      if (sender is! String ||
          sender.trim().isEmpty ||
          rawToken is! Uint8List ||
          rawToken.length != 16) {
        continue;
      }

      try {
        await _sendReadReceipt(
          messageId: row['message_id'] as String,
          recipient: SignalProtocolAddress(sender, 1),
          recipientRoute: sender,
          deliveryToken: rawToken,
        );
      } catch (_) {
        // The message is already marked read locally. Log failures without
        // preventing other receipts from being attempted.
        debugEvent('READ_RECEIPT_SEND_ERROR');
      }
    }
  }

  Future<void> markMessageRead(String messageId) async {
    final row = await db.messageDao.markMessageReadAndGetReceipt(messageId);
    if (row == null) return;

    final sender = row['sender_id'];
    final rawToken = row['delivery_token'];
    if (sender is! String ||
        sender.trim().isEmpty ||
        sender.toLowerCase() == localNickname.toLowerCase() ||
        rawToken is! Uint8List ||
        rawToken.length != 16) {
      return;
    }

    try {
      await _sendReadReceipt(
        messageId: messageId,
        recipient: SignalProtocolAddress(sender, 1),
        recipientRoute: sender,
        deliveryToken: rawToken,
      );
    } catch (_) {
      debugEvent('READ_RECEIPT_SEND_ERROR');
    }
  }

  Future<void> deleteMessage(String messageId) async {
    await db.messageDao.secureDelete(messageId);
    await MediaAttachmentService.drainCleanup(
      db, mediaService, messageId: messageId,
    );
  }

  Future<Uint8List> loadAttachment(String blobId) async {
    final service = mediaService;
    if (service == null) {
      throw StateError('MediaAttachmentService is unavailable');
    }

    final row = await db.mediaBlobDao.byId(blobId);
    if (row == null) {
      throw StateError('Attachment $blobId not found');
    }

    final expiresAt = row['expires_at'] as int;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expiresAt <= now) {
      throw StateError('Attachment expired');
    }

    final filePath = row['file_path'] as String;
    if (filePath.isEmpty) {
      throw StateError('Attachment unavailable');
    }

    final bytes = await service.loadAttachment(blobId, filePath);
    await ReputationService.instance.checkAttachment(bytes);
    if (expiresAt <= DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      throw StateError('Attachment expired');
    }
    return bytes;
  }

  Future<DateTime?> beginAttachmentView(String messageId) async {
    final allowed = await db.messageDao.beginAttachmentView(messageId);
    if (!allowed) return null;
    final message = await db.messageDao.byId(messageId);
    if (message == null) return null;
    if (message['attachment_view_mode'] == 'timed') {
      await db.mediaBlobDao.setExpiryForMessage(
        messageId,
        message['expires_at'] as int,
      );
    }
    return DateTime.fromMillisecondsSinceEpoch(
      (message['attachment_view_opened_at'] as int) * 1000,
    );
  }

  Future<void> finishAttachmentView(String messageId) async {
    final message = await db.messageDao.byId(messageId);
    if (message == null || message['attachment_view_mode'] == 'normal') return;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final expired = (message['expires_at'] as int) <= now;
    final viewOnce = message['attachment_view_mode'] == 'view_once';
    if (!viewOnce && !expired) return;

    if (viewOnce) await db.messageDao.consumeViewOnce(messageId);
    await db.mediaBlobDao.setExpiryForMessage(messageId, 0);
    final blob = await db.mediaBlobDao.byMessageId(messageId);
    if (blob == null) return;
    final path = blob['file_path'] as String;
    final file = File(path);
    if (await file.exists()) {
      final length = await file.length();
      await file.writeAsBytes(
        List<int>.generate(length, (i) => (i * 37 + 11) % 256),
        flush: true,
      );
      await file.delete();
    }
    await mediaService?.wipeAttachmentKey(blob['blob_id'] as String);
    await db.mediaBlobDao.delete(blob['blob_id'] as String);
  }

  Future<String?> findDirectChatId({
    required String peerName,
    required int peerDeviceId,
  }) async {
    return db.chatDao.directIdForDevice(peerName, peerDeviceId);
  }

  Future<List<({String chatId, String peerName, int peerDeviceId})>>
  _knownDirectPeers() async {
    final chats = await db.chatDao.all();
    final result = <({String chatId, String peerName, int peerDeviceId})>[];

    for (final chat in chats) {
      if (chat['chat_type'] != 'direct') continue;

      final chatId = chat['chat_id'] as String;
      final peerName = chat['peer_name'] as String?;
      final peerDeviceId = chat['peer_device_id'] as int?;

      if (peerName == null || peerName.isEmpty || peerDeviceId == null) {
        continue;
      }

      result.add((
        chatId: chatId,
        peerName: peerName,
        peerDeviceId: peerDeviceId,
      ));
    }

    return result;
  }

  /// Encrypts, persists locally (plaintext, ephemeral, TTL-bound), and
  /// transmits `plaintext` to the recipient of `chatId`. For direct chats
  /// this is a single pairwise Double Ratchet encryption; groups route
  /// through GroupCrypto instead (see domain/usecases/send_group_message.dart).
  ///
  /// If `attachmentBytes` is supplied, it's encrypted at rest via
  /// MediaAttachmentService (per-attachment key, Phase 7/Module 7) and
  /// referenced from the message row; the ciphertext sent over the relay
  /// still only ever carries the Double-Ratchet-encrypted envelope — raw
  /// attachment bytes never touch the network layer unencrypted, and
  /// never touch the relay at all in this MVP (media stays device-to-
  /// device out of band in a full implementation; see docs note below).
  Future<void> _ensureDirectSession({
    required String peerName,
    required int peerDeviceId,
    bool forceSessionReset = false,
  }) async {
    final address = SignalProtocolAddress(peerName, peerDeviceId);

    if (forceSessionReset) {
      await sessionManager.deleteSession(address);
    }

    if (await sessionManager.hasSession(address)) {
      return;
    }

    final remoteBundle = await directoryClient.lookupBundle(peerName);

    await sessionManager.establishSessionFromDirectory(
      remoteAddress: address,
      remoteBundle: remoteBundle,
    );
  }

  Future<Message> sendDirectMessage({
    required String chatId,
    required String plaintext,
    required int ttlSeconds,
    String? replyToId,
    Uint8List? attachmentBytes,
    String? attachmentMimeType,
    String attachmentViewMode = 'normal',
    int attachmentViewSeconds = 0,
    bool forceSessionReset = false,
  }) async {
    final chatRow = await db.chatDao.byId(chatId);
    if (chatRow == null) {
      throw StateError('Chat does not exist: $chatId');
    }
    if (chatRow['chat_type'] == 'group') {
      return _sendGroupMessage(
        chatId: chatId,
        plaintext: plaintext,
        ttlSeconds: ttlSeconds,
        replyToId: replyToId,
        attachmentBytes: attachmentBytes,
        attachmentMimeType: attachmentMimeType,
        attachmentViewMode: attachmentViewMode,
        attachmentViewSeconds: attachmentViewSeconds,
      );
    }
    final peerName = chatRow['peer_name'] as String?;
    final peerDeviceId = chatRow['peer_device_id'] as int?;

    if (peerName == null || peerName.isEmpty || peerDeviceId == null) {
      throw StateError('Direct chat peer mapping is missing for $chatId');
    }

    if (await isBlocked?.call(peerName) == true) {
      throw StateError('Unblock this user before sending messages');
    }

    // Validate attachment arguments before creating any local
    // message/blob state.
    final hasAttachmentBytes = attachmentBytes != null;
    final hasAttachmentMimeType = attachmentMimeType != null;

    if (hasAttachmentBytes != hasAttachmentMimeType) {
      throw StateError(
        'Malformed attachment: bytes and MIME type must be provided together',
      );
    }

    if (hasAttachmentBytes && mediaService == null) {
      throw StateError(
        'Attachment storage service is unavailable',
      );
    }
    if (attachmentBytes == null && attachmentViewMode != 'normal') {
      throw StateError('View mode requires an attachment');
    }

    final messageId = _uuid.v4();
    replyToId = db.messageDao.activeReplyId(chatId, replyToId);
    final plaintextBytes = _directPayload(
      messageId, plaintext, ttlSeconds, replyToId,
      attachmentBytes, attachmentMimeType, attachmentViewMode, attachmentViewSeconds,
    );

    // Stable per-message token used to correlate delivery ACKs.
    final deliveryToken = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );

    // 1. Persist locally immediately (optimistic UI), status = sending.
    await db.messageDao.insert(
      messageId: messageId,
      chatId: chatId,
      senderId: localNickname,
      plaintext: plaintext,
      ttlSeconds: ttlSeconds,
      replyToId: replyToId,
      deliveryToken: deliveryToken,
      attachmentViewMode: attachmentViewMode,
      attachmentViewSeconds: attachmentViewSeconds,
    );

    // Capture the expected recipient for this direct message.
    await db.messageDao.trackRecipients(messageId, [peerName]);

    // Publish the locally persisted optimistic message before any session or
    // network work can delay the send.
    onChatChanged?.call(chatId);

    try {
      if (attachmentBytes != null &&
          attachmentMimeType != null &&
          mediaService != null) {
        await mediaService!.storeAttachment(
          rawBytes: attachmentBytes,
          messageId: messageId,
          mimeType: attachmentMimeType,
          ttlSeconds: ttlSeconds,
        );
      }

      // 2. Encrypt via the Double Ratchet session with the recipient.
      await _ensureDirectSession(
        peerName: peerName,
        peerDeviceId: peerDeviceId,
        forceSessionReset: forceSessionReset,
      ).timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw StateError('SEND TIMEOUT: DIRECT SESSION'),
      );

      final address = SignalProtocolAddress(peerName, peerDeviceId);

      final pin = db.contactTrust.forSending(peerName, peerDeviceId);
      CiphertextMessage ciphertextMessage;
      try {
        ciphertextMessage = await sessionManager.encryptForSend(
          address,
          plaintextBytes,
        );
      } on UntrustedIdentityException {
        rethrow; // A changed identity requires user verification.
      } catch (_) {
        debugEvent('SIGNAL_SESSION_RECOVERY');

        await sessionManager.deleteSession(address);

        await _ensureDirectSession(
          peerName: peerName,
          peerDeviceId: peerDeviceId,
          forceSessionReset: false,
        ).timeout(
          const Duration(seconds: 15),
          onTimeout: () =>
              throw StateError('SEND TIMEOUT: SIGNAL SESSION RECOVERY'),
        );

        ciphertextMessage = await sessionManager.encryptForSend(
          address,
          plaintextBytes,
        );
      }

      // 3. Wrap in the relay envelope. The delivery token is a fresh random
      // id per send. The relay still sees authenticated routing identities.
      final envelope = Envelope(
        envelopeVersion: 2,
        ciphertextType: ciphertextMessage.getType(),
        deliveryToken: deliveryToken,
        recipientRoute:
            peerName, // resolved server-side to an opaque route in production
        ciphertext: Uint8List.fromList(ciphertextMessage.serialize()),
      );
      // 4. Persist the opaque encrypted envelope BEFORE relay send.
      //
      final encodedEnvelope = envelope.encode();

      await db.transportOutboxDao.enqueue(
        messageId: messageId,
        encryptedFor: pin,
        transportType: 'message_receipt',
        deliveryToken: deliveryToken,
        recipientRoute: peerName,
        envelopeBytes: encodedEnvelope,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );

      debugEvent('TRANSPORT_OUTBOX_ENQUEUED');

      // The durable outbox worker is the sole relay sender.
      // Return after durable enqueue. Relay completion updates the status.
      transportOutbox.scheduleFlush();
    } catch (error) {
      final pendingTransport =
          await db.transportOutboxDao.byId(messageId);

      if (pendingTransport == null) {
        await db.messageDao.updateStatus(messageId,
            error is OutboxIdentityChanged ? 'keyChanged' : 'failed');
      }
      onChatChanged?.call(chatId);
      if (pendingTransport != null) {
        debugEvent('SEND_DIRECT_MESSAGE_RETRY_PENDING');
      }

      debugEvent('SEND_DIRECT_MESSAGE_ERROR');
      rethrow;
    }
    final row = await db.messageDao.displayRow(chatId, messageId);
    if (row == null) throw StateError('Message unavailable after enqueue');
    return Message.fromRow(row);
  }


  Uint8List _directPayload(
    String messageId, String plaintext, int ttlSeconds, String? replyToId,
    Uint8List? attachmentBytes, String? attachmentMimeType,
    String attachmentViewMode, int attachmentViewSeconds, {
    int? retryExpiresAt,
  }) {
    final rawPayloadBytes =
        attachmentBytes != null
        ? AttachmentPayload.encode(
            mimeType: attachmentMimeType!,
            bytes: attachmentBytes,
            viewMode: attachmentViewMode,
            viewSeconds: attachmentViewSeconds,
          )
        : utf8.encode(plaintext);

    return utf8.encode(
        'STELLAR_MESSAGE_V1:'
        '${jsonEncode({
          'messageId': messageId,
          'replyToId': replyToId,
          'ttlSeconds': ttlSeconds,
          if (retryExpiresAt != null) 'retryExpiresAt': retryExpiresAt,
          'payload': base64Encode(rawPayloadBytes),
        })}',
      );

  }

  // A replacement key can represent a different device. Only a deliberate
  // action in this chat may send existing content to the verified new pin.
  final _retrying = <String>{};

  Future<void> retryAfterKeyChange(String chatId, String messageId) async {
    if (!_retrying.add(messageId)) return;
    try {
      final row = await db.messageDao.displayRow(chatId, messageId);
      final chat = await db.chatDao.byId(chatId);
      if (row == null || row['status'] != 'keyChanged' ||
          row['sender_id'] != localNickname || row['is_deleted'] != 0 ||
          row['attachment_view_opened_at'] != null ||
          chat == null || chat['chat_type'] != 'direct') {
        throw StateError('Message unavailable for retry');
      }
      final peer = chat['peer_name'] as String;
      final device = chat['peer_device_id'] as int;
      final pin = db.contactTrust.forSending(peer, device);
      final local = (await sessionManager.identityStore.getIdentityKeyPair())
          .getPublicKey().serialize();
      if (!pin.verifiedFor(local) || await isBlocked?.call(peer) == true) {
        throw StateError('Contact unavailable for retry');
      }

      final message = Message.fromRow(row);
      final blobId = message.mediaBlobId;
      if ((blobId == null) != (message.mediaMimeType == null) ||
          (message.isEphemeralAttachment && blobId == null)) {
        throw StateError('Attachment unavailable');
      }
      final bytes = blobId == null ? null : await loadAttachment(blobId);
      await _ensureDirectSession(peerName: peer, peerDeviceId: device)
          .timeout(const Duration(seconds: 15));
      final expiry = row['expires_at'] as int;
      final remaining = expiry - DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (remaining <= 0) throw StateError('Message expired');
      // V1 peers require an exact preset. The original deadline is inside
      // the encrypted payload only, never added to relay metadata.
      final ttl = expiry == MessageDao.neverExpiresAt
          ? TtlPreset.off
          : expiry - (row['sent_at'] as int);
      if (!TtlPreset.all.contains(ttl)) {
        throw StateError('Invalid original message lifetime');
      }
      final payload = _directPayload(
        messageId, message.bodyPlaintext, ttl, message.replyToId, bytes,
        message.mediaMimeType, message.attachmentViewMode, message.attachmentViewSeconds,
        retryExpiresAt: expiry,
      );
      final encrypted = await sessionManager.encryptForSend(
          SignalProtocolAddress(peer, device), payload);
      if (await isBlocked?.call(peer) == true) {
        throw StateError('Contact blocked');
      }

      // New receipt and upload IDs prevent reuse of old relay chunks. Keep
      // the logical message ID for recipient deduplication and reply links.
      final token = Uint8List.fromList(_uuid.v4obj().toBytes());
      final envelope = Envelope(
        envelopeVersion: 2,
        ciphertextType: encrypted.getType(),
        deliveryToken: token,
        recipientRoute: peer,
        ciphertext: Uint8List.fromList(encrypted.serialize()),
      );
      await db.transportOutboxDao.enqueue(
        transportId: _uuid.v4(),
        messageId: messageId,
        transportType: 'message_receipt',
        deliveryToken: token,
        recipientRoute: peer,
        encryptedFor: pin,
        retryLocalKey: local,
        previousToken: row['delivery_token'] as Uint8List,
        envelopeBytes: envelope.encode(),
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      onChatChanged?.call(chatId);
      transportOutbox.scheduleFlush();
    } finally {
      _retrying.remove(messageId);
    }
  }

  /// Sends one authenticated Sender Key ciphertext to every current group
  /// member. The encrypted application wrapper binds the payload to groupId.
  Future<Message> _sendGroupMessage({
    required String chatId,
    required String plaintext,
    required int ttlSeconds,
    String? replyToId,
    Uint8List? attachmentBytes,
    String? attachmentMimeType,
    String attachmentViewMode = 'normal',
    int attachmentViewSeconds = 0,
  }) async {
    final hasBytes = attachmentBytes != null;
    final hasMime = attachmentMimeType != null;

    if (hasBytes != hasMime) {
      throw StateError(
        'Malformed attachment: bytes and MIME type must be provided together',
      );
    }
    if (hasBytes && mediaService == null) {
      throw StateError('Attachment storage service is unavailable');
    }
    if (attachmentBytes == null && attachmentViewMode != 'normal') {
      throw StateError('View mode requires an attachment');
    }

    final chatRow = await db.chatDao.byId(chatId);
    if (chatRow == null || chatRow['chat_type'] != 'group') {
      throw StateError('Group chat not found: $chatId');
    }

    final membershipState = await db.chatDao.groupMembershipState(chatId);
    if ((membershipState?['active'] as int? ?? 1) != 1 ||
        !await db.chatDao.isGroupMember(chatId, localNickname)) {
      throw StateError('You are no longer an active member of this group');
    }
    if (membershipState != null &&
        (membershipState['local_key_epoch'] as int? ?? 0) <
            (membershipState['membership_epoch'] as int? ?? 1)) {
      throw StateError('Group encryption keys are still synchronizing');
    }
    final policy = await db.chatDao.groupPolicy(chatId);
    final localRoleRows = (await db.chatDao.groupMembers(chatId))
        .where((row) =>
            (row['nickname'] as String).toLowerCase() ==
            localNickname.toLowerCase())
        .map((row) => row['role'] as String? ?? 'member')
        .toList(growable: false);
    final localRole = localRoleRows.isEmpty ? 'member' : localRoleRows.first;
    final isPrivileged = localRole == 'owner' || localRole == 'admin';
    if ((policy['members_can_send'] as int? ?? 1) == 0 && !isPrivileged) {
      throw StateError('Only group admins can send messages right now');
    }
    if (hasBytes &&
        (policy['members_can_send_media'] as int? ?? 1) == 0 &&
        !isPrivileged) {
      throw StateError('Only group admins can send attachments right now');
    }
    final slowModeSeconds = policy['slow_mode_seconds'] as int? ?? 0;
    if (!isPrivileged && slowModeSeconds > 0) {
      final lastSentAt =
          await db.messageDao.lastMessageSentAt(chatId, localNickname);
      final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (lastSentAt != null &&
          nowSeconds - lastSentAt < slowModeSeconds) {
        throw StateError('Group slow mode allows one message every $slowModeSeconds seconds');
      }
    }
    final members = await db.chatDao.groupMembers(chatId);
    final seen = <String>{};
    final remoteMembers = <String>[];

    for (final row in members) {
      final value = row['nickname'];
      if (value is! String || value.trim().isEmpty) continue;

      final nickname = value.trim();
      final normalized = nickname.toLowerCase();
      if (normalized == localNickname.trim().toLowerCase()) continue;
      if (seen.add(normalized)) remoteMembers.add(nickname);
    }

    if (remoteMembers.isEmpty) {
      throw StateError('Group has no remote members: $chatId');
    }

    replyToId = db.messageDao.activeReplyId(chatId, replyToId);
    final rawPayloadBytes = attachmentBytes != null
        ? AttachmentPayload.encode(
            mimeType: attachmentMimeType!,
            bytes: attachmentBytes,
            viewMode: attachmentViewMode,
            viewSeconds: attachmentViewSeconds,
          )
        : utf8.encode(plaintext);

    final messageId = _uuid.v4();
    final payloadBytes = utf8.encode(
        'STELLAR_MESSAGE_V1:'
        '${jsonEncode({
          'messageId': messageId,
          'replyToId': replyToId,
          'ttlSeconds': ttlSeconds,
          'payload': base64Encode(rawPayloadBytes),
        })}',
      );
    final deliveryToken = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );

    await db.messageDao.insert(
      messageId: messageId,
      chatId: chatId,
      senderId: localNickname,
      plaintext: plaintext,
      ttlSeconds: ttlSeconds,
      replyToId: replyToId,
      deliveryToken: deliveryToken,
      attachmentViewMode: attachmentViewMode,
      attachmentViewSeconds: attachmentViewSeconds,
    );

    // Snapshot all expected group recipients for this message.
    await db.messageDao.trackRecipients(messageId, remoteMembers);

    // Group messages should also appear locally before relay delivery.
    onChatChanged?.call(chatId);

    try {
      if (attachmentBytes != null && attachmentMimeType != null) {
        await mediaService!.storeAttachment(
          rawBytes: attachmentBytes,
          messageId: messageId,
          mimeType: attachmentMimeType,
          ttlSeconds: ttlSeconds,
        );
      }

      final senderKeyName = SenderKeyName(
        chatId,
        SignalProtocolAddress(localNickname, 1),
      );

      final authenticatedPayload = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_MESSAGE_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'membershipEpoch': membershipState?['membership_epoch'] as int? ?? 1,
            'payload': base64Encode(payloadBytes),
          })}',
        ),
      );

      final groupCiphertext = await groupCrypto.encryptGroupMessage(
        senderKeyName,
        authenticatedPayload,
      );

      // The outer wrapper is routing metadata only. Sender identity is
      // accepted only after Sender Key authentication during decryption.
      final outerCiphertext = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_CIPHERTEXT_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'ciphertext': base64Encode(groupCiphertext),
          })}',
        ),
      );

      // Persist every recipient's envelope before attempting relay delivery.
      // All recipients share this message's ACK token, so the first valid ACK
      // can mark the local message delivered.
      final encodedByTransport = <String, Uint8List>{};
      final createdAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      for (final recipient in remoteMembers) {
        final transportId = _uuid.v4();
        final envelope = Envelope(
          deliveryToken: deliveryToken,
          recipientRoute: recipient,
          ciphertext: outerCiphertext,
        );
        final encoded = envelope.encode();

        await db.transportOutboxDao.enqueue(
          messageId: messageId,
          transportId: transportId,
          transportType: 'message_receipt',
          deliveryToken: deliveryToken,
          recipientRoute: recipient,
          envelopeBytes: encoded,
          createdAt: createdAt,
        );
        encodedByTransport[transportId] = encoded;
      }

      debugEvent('GROUP_TRANSPORT_OUTBOX_ENQUEUED');

      // The durable outbox worker is the sole relay sender for all
      // recipients. Failed recipient rows remain retryable.
      transportOutbox.scheduleFlush();
    } catch (_) {
      // Do not mark the message failed merely because one group delivery
      // failed; durable recipient rows may still be retried.
      debugEvent('SEND_GROUP_MESSAGE_ERROR');
      rethrow;
    }

    final row = await db.messageDao.displayRow(chatId, messageId);
    if (row == null) throw StateError('Message unavailable after enqueue');
    return Message.fromRow(row);
  }

  /// Decrypts one inbound Stellar envelope exactly once and returns the
  /// authenticated sender information together with the plaintext payload.
  ///
  /// This is intentionally kept below the RelayListener routing layer so
  /// chat messages, ACKs, attachments and call-control messages all share
  /// the same Double Ratchet receive path.
  Future<
    ({
      Envelope envelope,
      String chatId,
      String senderNickname,
      SignalProtocolAddress senderAddress,
      Uint8List plaintextBytes,
    })
  >
  decryptEnvelope({
    required Uint8List rawEnvelope,
    String? senderNickname,
  }) async {
    final envelope = Envelope.decode(rawEnvelope);

    const groupCiphertextPrefix = 'STELLAR_GROUP_CIPHERTEXT_V1:';
    final ciphertextText = utf8.decode(
      envelope.ciphertext,
      allowMalformed: true,
    );

    if (ciphertextText.startsWith(groupCiphertextPrefix)) {
      final outerJson = jsonDecode(
        ciphertextText.substring(groupCiphertextPrefix.length),
      );
      if (outerJson is! Map<String, dynamic>) {
        throw const FormatException('Invalid group ciphertext wrapper');
      }

      final groupId = outerJson['groupId'];
      final encodedCiphertext = outerJson['ciphertext'];
      if (groupId is! String ||
          groupId.trim().isEmpty ||
          encodedCiphertext is! String ||
          encodedCiphertext.isEmpty) {
        throw const FormatException('Missing group ciphertext fields');
      }

      final groupRow = await db.chatDao.byId(groupId);
      if (groupRow == null || groupRow['chat_type'] != 'group') {
        throw StateError('Unknown group ciphertext target: $groupId');
      }
      final membership = await db.chatDao.groupMembershipState(groupId);
      if ((membership?['active'] as int? ?? 1) != 1 ||
          !await db.chatDao.isGroupMember(groupId, localNickname)) {
        throw StateError('This device is no longer an active group member');
      }

      final members = await db.chatDao.groupMembers(groupId);
      final senderKeyCiphertext = Uint8List.fromList(
        base64Decode(encodedCiphertext),
      );

      Object? lastGroupError;
      for (final member in members) {
        final memberNickname = member['nickname'];
        if (memberNickname is! String ||
            memberNickname.trim().isEmpty ||
            memberNickname.trim().toLowerCase() ==
                localNickname.trim().toLowerCase()) {
          continue;
        }

        final address = SignalProtocolAddress(memberNickname.trim(), 1);
        try {
          final decrypted = await groupCrypto.decryptGroupMessage(
            SenderKeyName(groupId, address),
            senderKeyCiphertext,
          );

          const innerPrefix = 'STELLAR_GROUP_MESSAGE_V1:';
          final innerText = utf8.decode(decrypted, allowMalformed: false);
          if (!innerText.startsWith(innerPrefix)) {
            throw const FormatException(
              'Authenticated group payload has an invalid wrapper',
            );
          }

          final innerJson = jsonDecode(innerText.substring(innerPrefix.length));
          if (innerJson is! Map<String, dynamic> ||
              innerJson['groupId'] != groupId ||
              innerJson['payload'] is! String) {
            throw const FormatException(
              'Authenticated group payload fields are invalid',
            );
          }

          final messageEpoch = innerJson['membershipEpoch'];
          if (messageEpoch != null) {
            final membership = await db.chatDao.groupMembershipState(groupId);
            if (messageEpoch is! int ||
                (membership?['membership_epoch'] as int? ?? 1) != messageEpoch) {
              throw StateError('Group membership epoch is out of sync');
            }
          }

          return (
            envelope: envelope,
            chatId: groupId,
            senderNickname: memberNickname.trim(),
            senderAddress: address,
            plaintextBytes: Uint8List.fromList(
              base64Decode(innerJson['payload'] as String),
            ),
          );
        } catch (error) {
          lastGroupError = error;
        }
      }

      throw StateError(
        'Unable to authenticate group ciphertext for $groupId: $lastGroupError',
      );
    }

    final normalizedSender = senderNickname?.trim().toLowerCase();

    final peers =
        normalizedSender != null && normalizedSender.isNotEmpty
            ? <({String chatId, String peerName, int peerDeviceId})>[
                (
                  chatId:
                      await findDirectChatId(
                        peerName: normalizedSender,
                        peerDeviceId: 1,
                      ) ??
                      'direct_$normalizedSender',
                  peerName: normalizedSender,
                  peerDeviceId: 1,
                ),
              ]
            : await _knownDirectPeers();

    if (peers.isEmpty) {
      throw StateError(
        'No known direct peer session can receive this envelope',
      );
    }

    late final String chatId;
    late final String authenticatedSenderNickname;
    late final SignalProtocolAddress senderAddress;
    late final Uint8List plaintextBytes;

    Object? lastError;

    for (final peer in peers) {
      final address = SignalProtocolAddress(peer.peerName, peer.peerDeviceId);

      try {
        Uint8List decrypted;

        // V2 carries the actual Signal ciphertext type.
        // V1 retains its legacy session-based behavior.
        if (envelope.envelopeVersion == 2) {
          final CiphertextMessage message;

          if (envelope.ciphertextType ==
              CiphertextMessage.prekeyType) {
            message = PreKeySignalMessage(envelope.ciphertext);
          } else if (envelope.ciphertextType ==
              CiphertextMessage.whisperType) {
            message = SignalMessage.fromSerialized(
              envelope.ciphertext,
            );
          } else {
            throw const FormatException(
              'Unsupported Signal ciphertext type',
            );
          }

          decrypted = await sessionManager.decryptReceived(
            address,
            message,
          );
        } else {
          // Legacy V1 compatibility.
          if (await sessionManager.hasSession(address)) {
            decrypted = await sessionManager.decryptReceived(
              address,
              SignalMessage.fromSerialized(envelope.ciphertext),
            );
          } else {
            decrypted = await sessionManager.decryptReceived(
              address,
              PreKeySignalMessage(envelope.ciphertext),
            );
          }
        }

        chatId = peer.chatId;
        authenticatedSenderNickname = peer.peerName;
        senderAddress = address;
        plaintextBytes = decrypted;
        lastError = null;
        break;
      } catch (error) {
        lastError = error;
      }
    }

    if (lastError != null) {
      throw StateError(
        'Unable to decrypt envelope with any known direct peer session: $lastError',
      );
    }

    return (
      envelope: envelope,
      chatId: chatId,
      senderNickname: authenticatedSenderNickname,
      senderAddress: senderAddress,
      plaintextBytes: plaintextBytes,
    );
  }

  /// Handles an inbound envelope already routed to this chat by the
  /// caller (see presentation/state/relay_listener.dart in the next
  /// module, which demultiplexes incoming envelopes by sender before
  /// calling this).
  Future<void> _sendReadReceipt({
    required String messageId,
    required SignalProtocolAddress recipient,
    required String recipientRoute,
    required Uint8List deliveryToken,
  }) async {
    if (await isBlocked?.call(recipientRoute) == true) return;
    if (!db.messageDao.canSendReadReceipt(messageId)) return;
    final plaintext = Uint8List.fromList(
      utf8.encode('STELLAR_READ_V1:${base64Encode(deliveryToken)}'),
    );

    final pin = db.contactTrust.forSending(
        recipient.getName(), recipient.getDeviceId());
    final ciphertextMessage = await sessionManager.encryptForSend(
      recipient,
      plaintext,
    );

    if (!db.messageDao.canSendReadReceipt(messageId)) return;
    // Store ciphertext, not plaintext, so retries never advance the
    // Signal ratchet a second time.
    final receiptId = _uuid.v4();
    final receiptRelayToken = Uint8List.fromList(
      utf8.encode(receiptId).take(16).toList(),
    );

    final envelope = Envelope(
      deliveryToken: receiptRelayToken,
      recipientRoute: recipientRoute,
      ciphertext: Uint8List.fromList(ciphertextMessage.serialize()),
    );

    await db.transportOutboxDao.enqueue(
      encryptedFor: pin,
      messageId: 'read-receipt:$receiptId',
      transportId: receiptId,
      transportType: 'ack',
      deliveryToken: receiptRelayToken,
      recipientRoute: recipientRoute,
      envelopeBytes: envelope.encode(),
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    transportOutbox.scheduleFlush();
  }

  Future<void> _sendDeliveryAck({
    required SignalProtocolAddress recipient,
    required String recipientRoute,
    required Uint8List deliveryToken,
  }) async {
    final plaintext = _encodeDeliveryAck(deliveryToken);

    final pin = db.contactTrust.forSending(
        recipient.getName(), recipient.getDeviceId());
    final ciphertextMessage = await sessionManager.encryptForSend(
      recipient,
      plaintext,
    );

    // Persist the already-encrypted ACK so retries never advance
    // the Signal ratchet a second time.
    final ackId = _uuid.v4();
    final ackRelayToken = Uint8List.fromList(
      utf8.encode(ackId).take(16).toList(),
    );

    final envelope = Envelope(
      deliveryToken: ackRelayToken,
      recipientRoute: recipientRoute,
      ciphertext: Uint8List.fromList(ciphertextMessage.serialize()),
    );

    await db.transportOutboxDao.enqueue(
      encryptedFor: pin,
      messageId: 'delivery-ack:$ackId',
      transportId: ackId,
      transportType: 'ack',
      deliveryToken: ackRelayToken,
      recipientRoute: recipientRoute,
      envelopeBytes: envelope.encode(),
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    transportOutbox.scheduleFlush();
  }

  /// Processes an envelope after it has already been decrypted by
  /// [decryptEnvelope]. This method must never perform another Signal
  /// decryption, because doing so would advance the Double Ratchet twice.
  Future<Message?> receiveDecryptedEnvelope({
    required ({
      Envelope envelope,
      String chatId,
      String senderNickname,
      SignalProtocolAddress senderAddress,
      Uint8List plaintextBytes,
    })
    decrypted,
  }) async {
    final envelope = decrypted.envelope;
    final chatId = decrypted.chatId;
    final senderNickname = decrypted.senderNickname;
    final senderAddress = decrypted.senderAddress;
    final plaintextBytes = decrypted.plaintextBytes;

    // Consume authenticated ciphertext first to keep the Signal ratchet in
    // sync. Preserve key rotations for groups we already belong to.
    final blocked = await isBlocked?.call(senderNickname) == true;
    // Sender Key distributions are encrypted inside the authenticated
    // pairwise Signal session. Roster changes are accepted only from the
    // authenticated group owner and are versioned to reject stale updates.
    const groupDistributionPrefix = 'STELLAR_GROUP_DISTRIBUTION_V1:';
    final decodedPayload = utf8.decode(plaintextBytes, allowMalformed: true);
    if (decodedPayload.startsWith(groupDistributionPrefix)) {
      final decoded = jsonDecode(
        decodedPayload.substring(groupDistributionPrefix.length),
      );
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid group distribution payload');
      }
      final groupId = decoded['groupId'];
      final groupName = decoded['groupName'];
      final distribution = decoded['distribution'];
      if (groupId is! String || groupId.trim().isEmpty ||
          groupName is! String || groupName.trim().isEmpty) {
        throw const FormatException('Missing group distribution fields');
      }

      final authenticatedSender = senderAddress.getName().trim();
      final groupRow = await db.chatDao.byId(groupId);
      if (groupRow != null && groupRow['chat_type'] != 'group') {
        throw StateError('Group ID conflicts with an existing non-group chat: $groupId');
      }
      final isNewGroup = groupRow == null;
      if (blocked && isNewGroup) return null;
      if (isNewGroup && distribution is! String) {
        throw const FormatException('Initial group invite must include a sender key');
      }

      final membersValue = decoded['members'];
      List<String>? incomingRoster;
      if (membersValue != null) {
        if (membersValue is! List ||
            membersValue.any((value) => value is! String || value.trim().isEmpty)) {
          throw const FormatException('Invalid group member roster');
        }
        final unique = <String, String>{};
        for (final value in membersValue.cast<String>()) {
          unique.putIfAbsent(value.trim().toLowerCase(), () => value.trim());
        }
        incomingRoster = unique.values.toList(growable: false);
      }
      final declaredOwner = decoded['ownerNickname'];
      final incomingEpochValue = decoded['membershipEpoch'];
      final incomingEpoch = incomingEpochValue is int ? incomingEpochValue : 1;
      final removed = decoded['removed'] == true;
      final memberRolesValue = decoded['memberRoles'];
      if (memberRolesValue != null &&
          (memberRolesValue is! Map ||
              memberRolesValue.entries.any((entry) =>
                  entry.key is! String ||
                  entry.value is! String ||
                  !const {'owner', 'admin', 'member'}.contains(entry.value)))) {
        throw const FormatException('Invalid group member roles');
      }

      if (isNewGroup) {
        await db.chatDao.insert(
          chatId: groupId,
          chatType: 'group',
          displayName: groupName.trim(),
          defaultTtlSec: 3600,
        );
      }

      var membersBefore = await db.chatDao.groupMembers(groupId);
      var state = await db.chatDao.groupMembershipState(groupId);
      String currentOwner;
      if (state != null) {
        currentOwner = (state['owner_nickname'] as String).trim();
      } else {
        final ownerRows = membersBefore.where((row) => row['role'] == 'owner');
        currentOwner = ownerRows.isNotEmpty
            ? (ownerRows.first['nickname'] as String).trim()
            : authenticatedSender;
        if (membersBefore.isEmpty && !isNewGroup) {
          membersBefore = <Map<String, Object?>>[
            {'nickname': authenticatedSender, 'role': 'owner'},
            {'nickname': localNickname, 'role': 'member'},
          ];
        }
        if (!isNewGroup && membersBefore.isNotEmpty) {
          await db.chatDao.saveGroupRoster(
            groupId: groupId,
            ownerNickname: currentOwner,
            membershipEpoch: 1,
            members: membersBefore
                .map((row) => row['nickname'] as String)
                .toList(growable: false),
            localKeyEpoch: 0,
          );
          state = await db.chatDao.groupMembershipState(groupId);
        }
      }

      final ownerForInvite = declaredOwner is String && declaredOwner.trim().isNotEmpty
          ? declaredOwner.trim()
          : authenticatedSender;
      if (isNewGroup) {
        if (ownerForInvite.toLowerCase() != authenticatedSender.toLowerCase()) {
          throw StateError('Only the authenticated sender can create a group invite');
        }
        final roster = incomingRoster ??
            <String>[authenticatedSender, localNickname];
        if (!roster.any((name) => name.toLowerCase() == authenticatedSender.toLowerCase()) ||
            !roster.any((name) => name.toLowerCase() == localNickname.toLowerCase())) {
          throw StateError('Initial group roster must include the owner and invitee');
        }
        await db.chatDao.saveGroupRoster(
          groupId: groupId,
          ownerNickname: authenticatedSender,
          membershipEpoch: incomingEpoch < 1 ? 1 : incomingEpoch,
          members: roster,
          localKeyEpoch: 0,
        );
        state = await db.chatDao.groupMembershipState(groupId);
        currentOwner = authenticatedSender;
      } else if (state == null) {
        // Legacy groups bootstrap their owner from the stored owner role.
        currentOwner = currentOwner.isEmpty ? authenticatedSender : currentOwner;
      }

      final incomingOwner =
          declaredOwner is String && declaredOwner.trim().isNotEmpty
              ? declaredOwner.trim()
              : currentOwner;
      final currentEpoch = state?['membership_epoch'] as int? ?? 1;
      var newlyAddedMembers = <String>[];
      final storedRosterRows = await db.chatDao.groupMembers(groupId);
      final storedRoster = storedRosterRows
          .map((row) => row['nickname'] as String)
          .toList(growable: false);
      final senderRoleRows = storedRosterRows
          .where((row) =>
              (row['nickname'] as String).toLowerCase() ==
              authenticatedSender.toLowerCase())
          .map((row) => row['role'] as String? ?? 'member')
          .toList(growable: false);
      final senderRole =
          senderRoleRows.isEmpty ? null : senderRoleRows.first;
      final senderIsOwner =
          authenticatedSender.toLowerCase() == currentOwner.toLowerCase();
      final senderIsAdmin = senderRole == 'admin';
      final ownershipChanged =
          incomingOwner.toLowerCase() != currentOwner.toLowerCase();
      if (ownershipChanged &&
          (!senderIsOwner ||
              incomingEpoch <= currentEpoch ||
              incomingRoster == null ||
              !incomingRoster.any(
                (name) => name.toLowerCase() == incomingOwner.toLowerCase(),
              ))) {
        throw StateError('Only the current owner can transfer group ownership');
      }

      if (incomingEpoch < currentEpoch) {
        debugEvent('GROUP_DISTRIBUTION_STALE');
        return null;
      }

      if (removed) {
        final retainedNames = incomingRoster
            ?.map((name) => name.toLowerCase())
            .toSet() ?? const <String>{};
        final validAdminRemoval = senderIsAdmin &&
            incomingRoster != null &&
            incomingEpoch == currentEpoch + 1 &&
            incomingOwner.toLowerCase() == currentOwner.toLowerCase() &&
            !retainedNames.contains(localNickname.toLowerCase()) &&
            storedRosterRows.every((row) {
              final name = (row['nickname'] as String).toLowerCase();
              return retainedNames.contains(name) ||
                  (row['role'] as String? ?? 'member') == 'member';
            });
        if ((!senderIsOwner && !validAdminRemoval) ||
            incomingRoster == null ||
            incomingEpoch <= currentEpoch ||
            incomingRoster.any((name) => name.toLowerCase() == localNickname.toLowerCase())) {
          throw StateError('Invalid or unauthenticated group removal notice');
        }
        await db.chatDao.saveGroupRoster(
          groupId: groupId,
          ownerNickname: currentOwner,
          membershipEpoch: incomingEpoch,
          members: incomingRoster,
          active: false,
        );
        final notice = await _insertGroupSystemNotice(
          groupId: groupId,
          senderNickname: authenticatedSender,
          text: 'You were removed from the group by $authenticatedSender.',
        );
        debugEvent('GROUP_MEMBER_REMOVED');
        return notice;
      }

      var effectiveRoster = storedRoster;
      var adminMembershipChange = false;
      if (incomingRoster != null) {
        final sameRoster = incomingRoster.length == storedRoster.length &&
            incomingRoster.every((name) => storedRoster.any(
              (existing) => existing.toLowerCase() == name.toLowerCase(),
            ));
        if (incomingEpoch > currentEpoch) {
          if (!senderIsOwner) {
            final roles = <String, String>{
              for (final row in storedRosterRows)
                (row['nickname'] as String):
                    row['role'] as String? ?? 'member',
            };
            if (memberRolesValue is Map) {
              roles.addAll(Map<String, String>.from(memberRolesValue));
            }
            for (final name in incomingRoster) {
              roles.putIfAbsent(name, () => 'member');
            }
            final normalizedIncoming =
                incomingRoster.map((name) => name.toLowerCase()).toSet();
            final normalizedRoles = {
              for (final entry in roles.entries)
                entry.key.toLowerCase(): entry.value,
            };
            adminMembershipChange = senderIsAdmin &&
                incomingEpoch == currentEpoch + 1 &&
                incomingOwner.toLowerCase() == currentOwner.toLowerCase() &&
                normalizedIncoming.contains(currentOwner.toLowerCase()) &&
                normalizedRoles[authenticatedSender.toLowerCase()] == 'admin' &&
                storedRosterRows.every((row) {
                  final name = (row['nickname'] as String).toLowerCase();
                  final priorRole = row['role'] as String? ?? 'member';
                  if (!normalizedIncoming.contains(name)) {
                    return priorRole == 'member';
                  }
                  return normalizedRoles[name] == priorRole;
                }) &&
                incomingRoster.every((name) {
                  final key = name.toLowerCase();
                  final existed = storedRoster.any(
                    (oldName) => oldName.toLowerCase() == key,
                  );
                  return existed || normalizedRoles[key] == 'member';
                });
            if (!adminMembershipChange) {
              throw StateError(
                'Only the owner or an authorized admin can change group membership',
              );
            }
          }
          if (!incomingRoster.any((name) => name.toLowerCase() == incomingOwner.toLowerCase())) {
            throw StateError('Group roster must retain its owner');
          }
          effectiveRoster = incomingRoster;
          newlyAddedMembers = effectiveRoster
              .where((name) => !storedRoster.any(
                    (existing) => existing.toLowerCase() == name.toLowerCase(),
                  ))
              .toList(growable: false);
          await db.chatDao.saveGroupRoster(
            groupId: groupId,
            ownerNickname: incomingOwner,
            membershipEpoch: incomingEpoch,
            members: effectiveRoster,
            active: effectiveRoster.any(
              (name) => name.toLowerCase() == localNickname.toLowerCase(),
            ),
          );
          state = await db.chatDao.groupMembershipState(groupId);
        } else if (!sameRoster) {
          throw StateError('Roster changed without increasing its membership epoch');
        }
      }

      if (!effectiveRoster.any((name) => name.toLowerCase() == authenticatedSender.toLowerCase())) {
        throw StateError('Sender is not a member of this group');
      }
      final localIsMember = effectiveRoster.any(
        (name) => name.toLowerCase() == localNickname.toLowerCase(),
      );
      if (!localIsMember || (state?['active'] as int? ?? 1) != 1) {
        onChatChanged?.call(groupId);
        return null;
      }
      if (memberRolesValue != null) {
        if (!senderIsOwner && !adminMembershipChange) {
          throw StateError('Only the owner or an authorized admin can apply group roles');
        }
        final roles = Map<String, String>.from(memberRolesValue as Map);
        final ownerRoles = roles.entries
            .where((entry) => entry.key.toLowerCase() == incomingOwner.toLowerCase())
            .toList(growable: false);
        if (roles.length != effectiveRoster.length ||
            effectiveRoster.any((name) => !roles.keys.any(
                  (key) => key.toLowerCase() == name.toLowerCase(),
                )) ||
            ownerRoles.length != 1 ||
            ownerRoles.single.value != 'owner' ||
            roles.values.where((role) => role == 'owner').length != 1) {
          throw const FormatException('Group roles do not match the active roster');
        }
        for (final entry in roles.entries) {
          await db.chatDao.setGroupMemberRole(groupId, entry.key, entry.value);
        }
      }
      final incomingPolicy = decoded['groupPolicy'];
      if (incomingPolicy != null) {
        if (!senderIsOwner ||
            incomingPolicy is! Map ||
            incomingPolicy['members_can_send'] is! int ||
            incomingPolicy['members_can_send_media'] is! int ||
            incomingPolicy['slow_mode_seconds'] is! int ||
            !const [0, 1].contains(incomingPolicy['members_can_send']) ||
            !const [0, 1].contains(incomingPolicy['members_can_send_media']) ||
            (incomingPolicy['slow_mode_seconds'] as int) < 0 ||
            (incomingPolicy['slow_mode_seconds'] as int) > 3600) {
          throw const FormatException('Invalid group policy in owner distribution');
        }
        await db.chatDao.setGroupPolicy(
          groupId: groupId,
          membersCanSend: incomingPolicy['members_can_send'] == 1,
          membersCanSendMedia: incomingPolicy['members_can_send_media'] == 1,
          slowModeSeconds: incomingPolicy['slow_mode_seconds'] as int,
          updatedBy: authenticatedSender,
        );
      }
      if (distribution is! String || distribution.isEmpty) {
        throw const FormatException('Missing group sender key distribution');
      }
      final incomingTtl = decoded['defaultTtlSec'];
      if (senderIsOwner && incomingTtl != null) {
        if (incomingTtl is! int || !TtlPreset.all.contains(incomingTtl)) {
          throw const FormatException('Invalid group TTL in membership update');
        }
        await db.chatDao.updateDefaultTtl(groupId, incomingTtl);
      }

      await groupCrypto.processIncomingDistributionMessage(
        SenderKeyName(groupId, senderAddress),
        Uint8List.fromList(base64Decode(distribution)),
      );

      final currentLocalKeyEpoch =
          state?['local_key_epoch'] as int? ?? 0;
      if (currentLocalKeyEpoch < incomingEpoch &&
          localNickname.toLowerCase() != currentOwner.toLowerCase()) {
        await _rotateAndPublishGroupKey(
          groupId: groupId,
          groupName: groupName.trim(),
          ownerNickname: incomingOwner,
          membershipEpoch: incomingEpoch,
          memberNicknames: effectiveRoster,
        );
      }
      if (newlyAddedMembers.isNotEmpty) {
        unawaited(
          _sendHistoryToNewGroupMembers(
            groupId: groupId,
            groupName: groupName.trim(),
            membershipEpoch: incomingEpoch,
            memberNicknames: newlyAddedMembers,
          ).catchError((Object error) {
            debugEvent('GROUP_HISTORY_SHARE_FAILED');
          }),
        );
      }
      await db.chatDao.setHidden(groupId, false);
      onChatChanged?.call(groupId);
      debugEvent('GROUP_DISTRIBUTION_PROCESSED');
      return null;
    }

    // Signal-encrypted delivery/read receipts are control messages,
    // never ordinary chat messages. The sender nickname comes from the
    // authenticated Signal address, not from the receipt payload.
    final receiptText = utf8.decode(plaintextBytes, allowMalformed: true);

    const groupPolicyPrefix = 'STELLAR_GROUP_POLICY_V1:';
    if (receiptText.startsWith(groupPolicyPrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(groupPolicyPrefix.length),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] is! String ||
          decoded['membershipEpoch'] is! int ||
          decoded['membersCanSend'] is! bool ||
          decoded['membersCanSendMedia'] is! bool ||
          decoded['slowModeSeconds'] is! int) {
        throw const FormatException('Invalid group policy update');
      }
      final groupId = (decoded['groupId'] as String).trim();
      final state = await db.chatDao.groupMembershipState(groupId);
      final epoch = decoded['membershipEpoch'] as int;
      final seconds = decoded['slowModeSeconds'] as int;
      if (state == null ||
          (state['active'] as int? ?? 1) != 1 ||
          (state['owner_nickname'] as String).toLowerCase() !=
              senderNickname.toLowerCase() ||
          (state['membership_epoch'] as int? ?? 1) != epoch ||
          seconds < 0 ||
          seconds > 3600) {
        throw StateError('Unauthenticated, stale or invalid group policy update');
      }
      await db.chatDao.setGroupPolicy(
        groupId: groupId,
        membersCanSend: decoded['membersCanSend'] as bool,
        membersCanSendMedia: decoded['membersCanSendMedia'] as bool,
        slowModeSeconds: seconds,
        updatedBy: senderNickname,
      );
      onChatChanged?.call(groupId);
      return null;
    }

    const groupLeaveRequestPrefix = 'STELLAR_GROUP_LEAVE_REQUEST_V1:';
    if (receiptText.startsWith(groupLeaveRequestPrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(groupLeaveRequestPrefix.length),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] is! String ||
          decoded['requestId'] is! String) {
        throw const FormatException('Invalid group leave request');
      }
      final groupId = (decoded['groupId'] as String).trim();
      final requestId = (decoded['requestId'] as String).trim();
      final group = await db.chatDao.byId(groupId);
      final state = await db.chatDao.groupMembershipState(groupId);
      if (groupId.isNotEmpty &&
          requestId.isNotEmpty &&
          group != null &&
          group['chat_type'] == 'group' &&
          state != null &&
          (state['active'] as int? ?? 1) == 1 &&
          (state['owner_nickname'] as String).toLowerCase() ==
              localNickname.toLowerCase() &&
          await db.chatDao.isGroupMember(groupId, senderNickname) &&
          senderNickname.toLowerCase() != localNickname.toLowerCase()) {
        await removeGroupMember(
          groupId: groupId,
          nickname: senderNickname,
          memberLeft: true,
        );
      }
      return null;
    }

    const groupClosedPrefix = 'STELLAR_GROUP_CLOSED_V1:';
    if (receiptText.startsWith(groupClosedPrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(groupClosedPrefix.length),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] is! String ||
          decoded['membershipEpoch'] is! int) {
        throw const FormatException('Invalid group closure notice');
      }
      final groupId = (decoded['groupId'] as String).trim();
      final epoch = decoded['membershipEpoch'] as int;
      final group = await db.chatDao.byId(groupId);
      final state = await db.chatDao.groupMembershipState(groupId);
      if (group == null ||
          group['chat_type'] != 'group' ||
          state == null ||
          (state['active'] as int? ?? 1) != 1 ||
          (state['owner_nickname'] as String).toLowerCase() !=
              senderNickname.toLowerCase() ||
          epoch <= (state['membership_epoch'] as int? ?? 1)) {
        throw StateError('Unauthenticated or stale group closure notice');
      }
      final members = (await db.chatDao.groupMembers(groupId))
          .map((row) => row['nickname'] as String)
          .toList(growable: false);
      await db.chatDao.saveGroupRoster(
        groupId: groupId,
        ownerNickname: senderNickname,
        membershipEpoch: epoch,
        members: members,
        active: false,
        localKeyEpoch: state['local_key_epoch'] as int? ?? 0,
      );
      return _insertGroupSystemNotice(
        groupId: groupId,
        senderNickname: senderNickname,
        text: 'The group was closed by $senderNickname.',
      );
    }

    const groupHistoryRequestPrefix = 'STELLAR_GROUP_HISTORY_REQUEST_V1:';
    if (receiptText.startsWith(groupHistoryRequestPrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(groupHistoryRequestPrefix.length),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] is! String ||
          decoded['requestId'] is! String ||
          decoded['membershipEpoch'] is! int) {
        throw const FormatException('Invalid group history request');
      }
      final groupId = (decoded['groupId'] as String).trim();
      final requestId = (decoded['requestId'] as String).trim();
      final membershipEpoch = decoded['membershipEpoch'] as int;
      final state = await db.chatDao.groupMembershipState(groupId);
      if (groupId.isNotEmpty &&
          requestId.isNotEmpty &&
          state != null &&
          (state['active'] as int? ?? 1) == 1 &&
          (state['membership_epoch'] as int? ?? 1) == membershipEpoch &&
          await db.chatDao.isGroupMember(groupId, localNickname) &&
          await db.chatDao.isGroupMember(groupId, senderNickname)) {
        await _sendGroupHistoryToMember(
          groupId: groupId,
          peerName: senderNickname,
          membershipEpoch: membershipEpoch,
          requestId: requestId,
        );
      }
      return null;
    }

    const groupHistoryPagePrefix = 'STELLAR_GROUP_HISTORY_PAGE_V1:';
    if (receiptText.startsWith(groupHistoryPagePrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(groupHistoryPagePrefix.length),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] is! String ||
          decoded['requestId'] is! String ||
          decoded['membershipEpoch'] is! int ||
          decoded['messages'] is! List) {
        throw const FormatException('Invalid group history page');
      }
      await _importGroupHistoryPage(
        groupId: (decoded['groupId'] as String).trim(),
        senderNickname: senderNickname,
        membershipEpoch: decoded['membershipEpoch'] as int,
        messages: decoded['messages'] as List,
      );
      return null;
    }

    const groupTtlPrefix = 'STELLAR_GROUP_TTL_V1:';
    if (receiptText.startsWith(groupTtlPrefix)) {
      final decoded = jsonDecode(receiptText.substring(groupTtlPrefix.length));
      if (decoded is! Map<String, dynamic> ||
          decoded['groupId'] != chatId ||
          decoded['ttlSeconds'] is! int ||
          !TtlPreset.all.contains(decoded['ttlSeconds'] as int)) {
        throw const FormatException('Invalid group TTL control');
      }
      final group = await db.chatDao.byId(chatId);
      if (group == null || group['chat_type'] != 'group' ||
          !await db.chatDao.isGroupMember(chatId, senderNickname)) {
        throw StateError('Group TTL update is not from a current member');
      }
      await db.chatDao.updateDefaultTtl(chatId, decoded['ttlSeconds'] as int);
      onChatChanged?.call(chatId);
      return null;
    }

    if (blocked) return null;
    const readReceiptPrefix = 'STELLAR_READ_V1:';
    if (receiptText.startsWith(readReceiptPrefix)) {
      final tokenText = receiptText.substring(readReceiptPrefix.length);
      try {
        final token = Uint8List.fromList(base64Decode(tokenText));
        if (token.length == 16) {
          final updated = await db.messageDao.markRecipientReadByToken(
            token,
            senderNickname,
          );
          if (updated) onChatChanged?.call(chatId);
        }
      } on FormatException {
        debugEvent('READ_RECEIPT_INVALID_FORMAT');
      }
      return null;
    }

    final ackToken = _decodeDeliveryAck(plaintextBytes);
    if (ackToken != null) {
      final updated = await db.messageDao.markRecipientDeliveredByToken(
        ackToken,
        senderNickname,
      );
      if (updated) onChatChanged?.call(chatId);
      return null;
    }

    const editPrefix = 'STELLAR_EDIT_V1:';
    if (receiptText.startsWith(editPrefix)) {
      final decoded = jsonDecode(receiptText.substring(editPrefix.length));
      if (decoded is! Map<String, dynamic> ||
          decoded['messageId'] is! String ||
          decoded['revision'] is! int ||
          decoded['text'] is! String ||
          decoded['sentAt'] is! int) {
        throw const FormatException('Invalid message edit control');
      }
      final messageId = (decoded['messageId'] as String).trim();
      final revision = decoded['revision'] as int;
      final text = decoded['text'] as String;
      final target = await db.messageDao.byId(messageId);
      if (target != null &&
          target['chat_id'] == chatId &&
          target['sender_id'].toString().toLowerCase() ==
              senderNickname.toLowerCase() &&
          (target['is_deleted'] as int? ?? 0) == 0 &&
          (target['expires_at'] as int) >
              DateTime.now().millisecondsSinceEpoch ~/ 1000 &&
          DateTime.now().difference(
                DateTime.fromMillisecondsSinceEpoch(
                  (target['sent_at'] as int) * 1000,
                ),
              ) <=
              messageEditWindow &&
          text.trim().isNotEmpty &&
          text.length <= 4000 &&
          revision == (target['edit_revision'] as int? ?? 0) + 1 &&
          await db.mediaBlobDao.byMessageId(messageId) == null) {
        await db.messageDao.updateEditedMessage(
          messageId: messageId,
          plaintext: text,
          revision: revision,
        );
        onChatChanged?.call(chatId);
      }
      return null;
    }

    const deletePrefix = 'STELLAR_DELETE_V1:';
    if (receiptText.startsWith(deletePrefix)) {
      final decoded = jsonDecode(receiptText.substring(deletePrefix.length));
      if (decoded is! Map<String, dynamic> ||
          decoded['messageId'] is! String) {
        throw const FormatException('Invalid message delete control');
      }
      final messageId = (decoded['messageId'] as String).trim();
      final target = await db.messageDao.byId(messageId);
      if (target != null &&
          target['chat_id'] == chatId &&
          target['sender_id'].toString().toLowerCase() ==
              senderNickname.toLowerCase() &&
          (target['is_deleted'] as int? ?? 0) == 0 &&
          (target['expires_at'] as int) >
              DateTime.now().millisecondsSinceEpoch ~/ 1000 &&
          DateTime.now().difference(
                DateTime.fromMillisecondsSinceEpoch(
                  (target['sent_at'] as int) * 1000,
                ),
              ) <=
              messageEditWindow) {
        await _eraseMessageAttachment(messageId);
        await db.messageDao.markDeletedForEveryone(messageId);
        onChatChanged?.call(chatId);
      }
      return null;
    }

    const pinPrefix = 'STELLAR_PIN_V1:';
    if (receiptText.startsWith(pinPrefix)) {
      final decoded = jsonDecode(receiptText.substring(pinPrefix.length));
      if (decoded is! Map<String, dynamic> ||
          decoded['messageId'] is! String ||
          decoded['pinned'] is! bool) {
        throw const FormatException('Invalid message pin control');
      }
      final messageId = (decoded['messageId'] as String).trim();
      try {
        await db.messageDao.setMessagePinned(
          chatId: chatId,
          messageId: messageId,
          pinnedBy: senderNickname,
          pinned: decoded['pinned'] as bool,
        );
        onChatChanged?.call(chatId);
      } on StateError {
        // Expired, deleted, unknown, or over-limit pins are safely ignored.
      }
      return null;
    }

    const typingPrefix = 'STELLAR_TYPING_V1:';
    if (receiptText.startsWith(typingPrefix)) {
      final decoded = jsonDecode(receiptText.substring(typingPrefix.length));
      if (decoded is! Map<String, dynamic> ||
          decoded['chatId'] is! String ||
          decoded['isTyping'] is! bool ||
          decoded['sentAt'] is! int) {
        throw const FormatException('Invalid typing control');
      }
      final sentAt = decoded['sentAt'] as int;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (decoded['chatId'] == chatId &&
          sentAt <= now + 1 &&
          now - sentAt <= _typingSignalLifetime.inSeconds) {
        onTypingChanged?.call(
          chatId,
          senderNickname,
          decoded['isTyping'] as bool,
        );
      }
      return null;
    }

    // Reactions are authenticated control messages. The sender identity
    // always comes from the decrypted Signal/Sender-Key envelope.
    const reactionPrefix = 'STELLAR_REACTION_V1:';
    if (receiptText.startsWith(reactionPrefix)) {
      final decoded = jsonDecode(
        receiptText.substring(reactionPrefix.length),
      );

      const allowedReactions = {
        '❤️', '😂', '👍', '😮', '😢', '🙏',
      };

      if (decoded is! Map<String, dynamic> ||
          decoded['messageId'] is! String ||
          decoded['emoji'] is! String) {
        throw const FormatException('Invalid reaction control message');
      }

      final targetMessageId =
          (decoded['messageId'] as String).trim();
      final emoji = decoded['emoji'] as String;

      if (targetMessageId.isEmpty ||
          !allowedReactions.contains(emoji)) {
        throw const FormatException('Invalid reaction target or emoji');
      }

      final target =
          await db.messageDao.byId(targetMessageId);

      // Ignore stale reactions for expired/deleted messages or messages
      // belonging to another conversation.
      if (target != null && target['chat_id'] == chatId) {
        await db.reactionDao.add(
          targetMessageId,
          senderNickname,
          emoji,
        );
      }

      return null;
    }

    // Decode the authenticated application-message wrapper.
    // Legacy messages without this prefix remain fully supported.
    const applicationMessagePrefix = 'STELLAR_MESSAGE_V1:';
    var applicationPayload = plaintextBytes;
    var messageId = _uuid.v4();
    String? replyToId;
    int? authenticatedTtlSeconds;
    int? retryExpiresAt;

    final applicationText = utf8.decode(
      plaintextBytes,
      allowMalformed: true,
    );

    if (applicationText.startsWith(applicationMessagePrefix)) {
      final decoded = jsonDecode(
        applicationText.substring(applicationMessagePrefix.length),
      );

      if (decoded is! Map<String, dynamic> ||
          decoded['messageId'] is! String ||
          (decoded['replyToId'] != null &&
              decoded['replyToId'] is! String) ||
          decoded['payload'] is! String) {
        throw const FormatException(
          'Invalid authenticated application message',
        );
      }

      final receivedMessageId =
          (decoded['messageId'] as String).trim();
      if (receivedMessageId.isEmpty) {
        throw const FormatException('Missing application message ID');
      }

      messageId = receivedMessageId;
      final rawTtlSeconds = decoded['ttlSeconds'];
      if (rawTtlSeconds != null) {
        if (rawTtlSeconds is! int || !TtlPreset.all.contains(rawTtlSeconds)) {
          throw const FormatException('Invalid authenticated TTL');
        }
        authenticatedTtlSeconds = rawTtlSeconds;
      }
      if (decoded.containsKey('retryExpiresAt')) {
        final expiry = decoded['retryExpiresAt'];
        if (expiry is! int || expiry <= 0 || expiry > MessageDao.neverExpiresAt) {
          throw const FormatException('Invalid retry deadline');
        }
        retryExpiresAt = expiry;
        if (expiry <= DateTime.now().millisecondsSinceEpoch ~/ 1000) return null;
      }
      final receivedReplyToId = decoded['replyToId'] as String?;
      if (receivedReplyToId != null &&
          receivedReplyToId.trim().isNotEmpty) {
        // Incoming group pages can arrive in either order. The DAO checks
        // chat membership of the target before resolving a deferred link.
        replyToId = receivedReplyToId.trim();
      }

      try {
        applicationPayload = Uint8List.fromList(
          base64Decode(decoded['payload'] as String),
        );
      } on FormatException {
        throw const FormatException(
          'Invalid application message payload encoding',
        );
      }
    }

    final attachment = AttachmentPayload.decode(applicationPayload);
    final plaintext = attachment != null
        ? '📎 Attachment'
        : utf8.decode(applicationPayload);

    var chatRow = await db.chatDao.byId(chatId);

    if (chatRow == null) {
      if (chatId.startsWith('group_') ||
          chatId.startsWith('group-')) {
        throw StateError('Unknown group chat: $chatId');
      }
      await createDirectChat(
        chatId: chatId,
        displayName: senderNickname,
        peerName: senderNickname,
        peerDeviceId: senderAddress.getDeviceId(),
      );

      chatRow = await db.chatDao.byId(chatId);

      if (chatRow == null) {
        throw StateError(
          'Unable to create direct chat for $senderNickname',
        );
      }

      debugEvent('INCOMING_CHAT_AUTO_CREATED');
    }

    if (chatRow['chat_type'] == 'group') {
      final policy = await db.chatDao.groupPolicy(chatId);
      final members = await db.chatDao.groupMembers(chatId);
      final senderRoleRows = members
          .where((row) =>
              (row['nickname'] as String).toLowerCase() ==
              senderNickname.toLowerCase())
          .map((row) => row['role'] as String? ?? 'member')
          .toList(growable: false);
      final senderRole =
          senderRoleRows.isEmpty ? 'member' : senderRoleRows.first;
      final senderIsPrivileged =
          senderRole == 'owner' || senderRole == 'admin';
      if ((policy['members_can_send'] as int? ?? 1) == 0 &&
          !senderIsPrivileged) {
        throw StateError('Message rejected by group send permissions');
      }
      if (attachment != null &&
          (policy['members_can_send_media'] as int? ?? 1) == 0 &&
          !senderIsPrivileged) {
        throw StateError('Attachment rejected by group media permissions');
      }
      final slowModeSeconds = policy['slow_mode_seconds'] as int? ?? 0;
      if (!senderIsPrivileged && slowModeSeconds > 0) {
        final lastSentAt =
            await db.messageDao.lastMessageSentAt(chatId, senderNickname);
        final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (lastSentAt != null &&
            nowSeconds - lastSentAt < slowModeSeconds) {
          throw StateError('Message rejected by group slow mode');
        }
      }
    }

    final localTtl = chatRow['default_ttl_sec'] as int;
    var ttl = localTtl;
    if (chatRow['chat_type'] == 'group') {
      ttl = authenticatedTtlSeconds ?? localTtl;
    } else if (authenticatedTtlSeconds != null &&
        authenticatedTtlSeconds > TtlPreset.off &&
        (localTtl <= TtlPreset.off || authenticatedTtlSeconds < localTtl)) {
      // In direct chats either peer can shorten retention. Off or a legacy
      // payload without a timer must never cancel the other peer's limit.
      ttl = authenticatedTtlSeconds;
    }
    if (retryExpiresAt != null && chatRow['chat_type'] == 'direct') {
      // An earlier attempt may have been delivered despite a lost receipt.
      // Keep the original row and never restart its expiry or view-once state.
      final existing = await db.messageDao.byId(messageId);
      if (existing != null) {
        if (existing['chat_id'] == chatId && existing['sender_id'] == senderNickname) {
          await _sendDeliveryAck(recipient: senderAddress,
              recipientRoute: senderNickname, deliveryToken: envelope.deliveryToken);
        }
        return null;
      }
      if (retryExpiresAt != MessageDao.neverExpiresAt) {
        final remaining = retryExpiresAt - DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (remaining <= 0) return null;
        if (ttl <= 0 || remaining < ttl) ttl = remaining;
      }
    }

    await db.messageDao.insert(
      messageId: messageId,
      chatId: chatId,
      senderId: senderNickname,
      plaintext: plaintext,
      ttlSeconds: ttl,
      replyToId: replyToId,
      deferMissingReply: chatRow['chat_type'] == 'group',
      deliveryToken: envelope.deliveryToken,
      attachmentViewMode: attachment?.viewMode ?? 'normal',
      attachmentViewSeconds: attachment?.viewSeconds ?? 0,
    );
    if (chatRow['chat_type'] == 'group') {
      await db.chatDao.setHidden(chatId, false);
    }
    final validReplyId = db.messageDao.activeReplyId(chatId, replyToId);
    final replyTarget = validReplyId == null
        ? null
        : await db.messageDao.byId(validReplyId);
    final isReplyToMe = replyTarget != null &&
        replyTarget['sender_id'].toString().toLowerCase() ==
            localNickname.toLowerCase();
    final isMention = chatRow['chat_type'] == 'group' &&
        RegExp(
          '(^|[^A-Za-z0-9_])@${RegExp.escape(localNickname)}(?![A-Za-z0-9_])',
          caseSensitive: false,
        ).hasMatch(plaintext);
    await db.messageDao.setMessageFlags(
      messageId: messageId,
      isMention: isMention,
      isReplyToMe: isReplyToMe,
    );

    if (attachment != null) {
      final service = mediaService;
      if (service == null) {
        throw StateError(
          'Received attachment but MediaAttachmentService is unavailable',
        );
      }

      await service.storeAttachment(
        rawBytes: attachment.bytes,
        messageId: messageId,
        mimeType: attachment.mimeType,
        ttlSeconds: ttl,
      );
    }

    // The message has been successfully decrypted and stored locally.
    await db.messageDao.updateStatus(messageId, 'delivered');
    onChatChanged?.call(chatId);

    // Tell the sender that this exact envelope was successfully delivered.
    // ACK failure must not make us lose an already received message.
    try {
      await _sendDeliveryAck(
        recipient: senderAddress,
        recipientRoute: senderNickname,
        deliveryToken: envelope.deliveryToken,
      );
    } catch (_) {
      debugEvent('DELIVERY_ACK_SEND_ERROR');
    }

    final row = await db.messageDao.displayRow(chatId, messageId);
    if (row == null) return null;
    return Message.fromRow(row);
  }

  /// Compatibility entry point for existing callers.
  ///
  /// The envelope is decrypted exactly once and then passed to the
  /// already-decrypted processing path.
  Future<Message?> receiveEnvelope({required Uint8List rawEnvelope}) async {
    final decrypted = await decryptEnvelope(rawEnvelope: rawEnvelope);
    return receiveDecryptedEnvelope(decrypted: decrypted);
  }

  Future<void> addReaction(String messageId, String emoji) async {
    const allowedReactions = {
      '❤️', '😂', '👍', '😮', '😢', '🙏',
    };

    if (!allowedReactions.contains(emoji)) {
      throw ArgumentError.value(emoji, 'emoji', 'Unsupported reaction');
    }

    final messageRow = await db.messageDao.byId(messageId);
    if (messageRow == null) {
      throw StateError('Cannot react to missing message: $messageId');
    }

    final chatId = messageRow['chat_id'] as String;
    final chatRow = await db.chatDao.byId(chatId);
    if (chatRow == null) {
      throw StateError('Reaction chat does not exist: $chatId');
    }
    final directPeer = chatRow['peer_name'] as String?;
    if (chatRow['chat_type'] != 'group' && directPeer != null &&
        await isBlocked?.call(directPeer) == true) {
      throw StateError('Unblock this user before sending reactions');
    }

    final isGroup = chatRow['chat_type'] == 'group';
    final groupState = isGroup ? await db.chatDao.groupMembershipState(chatId) : null;
    if (isGroup &&
        ((groupState?['active'] as int? ?? 1) != 1 ||
         !await db.chatDao.isGroupMember(chatId, localNickname) ||
         (groupState?['local_key_epoch'] as int? ?? 0) <
             (groupState?['membership_epoch'] as int? ?? 1))) {
      throw StateError('Group membership or encryption keys are not synchronized');
    }

    // UPSERT means one reaction per sender per message; selecting another
    // emoji replaces the sender's previous reaction.
    await db.reactionDao.add(messageId, localNickname, emoji);

    final controlBytes = Uint8List.fromList(
      utf8.encode(
        'STELLAR_REACTION_V1:'
        '${jsonEncode({
          'messageId': messageId,
          'emoji': emoji,
        })}',
      ),
    );

    final deliveryToken = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );
    final createdAt =
        DateTime.now().millisecondsSinceEpoch ~/ 1000;

    if (isGroup) {
      final members = await db.chatDao.groupMembers(chatId);
      final seen = <String>{};
      final recipients = <String>[];

      for (final member in members) {
        final value = member['nickname'];
        if (value is! String || value.trim().isEmpty) continue;

        final nickname = value.trim();
        final normalized = nickname.toLowerCase();

        if (normalized == localNickname.trim().toLowerCase()) continue;
        if (seen.add(normalized)) recipients.add(nickname);
      }

      if (recipients.isEmpty) return;

      final senderKeyName = SenderKeyName(
        chatId,
        SignalProtocolAddress(localNickname, 1),
      );

      final authenticatedPayload = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_MESSAGE_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'membershipEpoch': groupState?['membership_epoch'] as int? ?? 1,
            'payload': base64Encode(controlBytes),
          })}',
        ),
      );

      final groupCiphertext = await groupCrypto.encryptGroupMessage(
        senderKeyName,
        authenticatedPayload,
      );

      final outerCiphertext = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_CIPHERTEXT_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'ciphertext': base64Encode(groupCiphertext),
          })}',
        ),
      );

      for (final recipient in recipients) {
        final transportId = _uuid.v4();
        final envelope = Envelope(
          deliveryToken: deliveryToken,
          recipientRoute: recipient,
          ciphertext: outerCiphertext,
        );

        await db.transportOutboxDao.enqueue(
          messageId: transportId,
          transportId: transportId,
          transportType: 'group_control',
          deliveryToken: deliveryToken,
          recipientRoute: recipient,
          envelopeBytes: envelope.encode(),
          createdAt: createdAt,
        );
      }
    } else {
      final peerName = chatRow['peer_name'] as String?;
      final peerDeviceId = chatRow['peer_device_id'] as int?;

      if (peerName == null ||
          peerName.trim().isEmpty ||
          peerDeviceId == null) {
        throw StateError('Direct chat peer mapping is missing: $chatId');
      }

      await _ensureDirectSession(
        peerName: peerName,
        peerDeviceId: peerDeviceId,
      );

      final address = SignalProtocolAddress(peerName, peerDeviceId);
      final pin = db.contactTrust.forSending(
          address.getName(), address.getDeviceId());
      final ciphertextMessage = await sessionManager.encryptForSend(
        address,
        controlBytes,
      );

      final envelope = Envelope(
        deliveryToken: deliveryToken,
        recipientRoute: peerName,
        ciphertext: Uint8List.fromList(ciphertextMessage.serialize()),
      );

      final transportId = _uuid.v4();
      await db.transportOutboxDao.enqueue(
        encryptedFor: pin,
        messageId: transportId,
        transportId: transportId,
        transportType: 'control',
        deliveryToken: deliveryToken,
        recipientRoute: peerName,
        envelopeBytes: envelope.encode(),
        createdAt: createdAt,
      );
    }

    // The durable transport worker retries failed relay deliveries.
    await transportOutbox.flush();
  }

  Future<void> _sendAuthenticatedControl({
    required String chatId,
    required Uint8List controlBytes,
  }) async {
    final chat = await db.chatDao.byId(chatId);
    if (chat == null) throw StateError('Chat does not exist: $chatId');
    final deliveryToken = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );
    final createdAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final routes = <({String nickname, int deviceId})>[];

    if (chat['chat_type'] == 'group') {
      final membershipState = await db.chatDao.groupMembershipState(chatId);
      if ((membershipState?['active'] as int? ?? 1) != 1 ||
          !await db.chatDao.isGroupMember(chatId, localNickname)) {
        throw StateError('You are no longer an active member of this group');
      }
      if (membershipState != null &&
          (membershipState['local_key_epoch'] as int? ?? 0) <
              (membershipState['membership_epoch'] as int? ?? 1)) {
        throw StateError('Group encryption keys are still synchronizing');
      }
      final seen = <String>{};
      for (final member in await db.chatDao.groupMembers(chatId)) {
        final nickname = member['nickname'];
        if (nickname is! String || nickname.trim().isEmpty) continue;
        if (nickname.toLowerCase() == localNickname.toLowerCase()) continue;
        if (seen.add(nickname.toLowerCase())) {
          routes.add((nickname: nickname, deviceId: 1));
        }
      }
      if (routes.isEmpty) return;
      final senderKeyName = SenderKeyName(
        chatId,
        SignalProtocolAddress(localNickname, 1),
      );
      final groupPayload = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_MESSAGE_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'membershipEpoch': membershipState?['membership_epoch'] as int? ?? 1,
            'payload': base64Encode(controlBytes),
          })}',
        ),
      );
      final encrypted = await groupCrypto.encryptGroupMessage(
        senderKeyName,
        groupPayload,
      );
      final outerCiphertext = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_CIPHERTEXT_V1:'
          '${jsonEncode({
            'groupId': chatId,
            'ciphertext': base64Encode(encrypted),
          })}',
        ),
      );
      for (final route in routes) {
        final transportId = _uuid.v4();
        final envelope = Envelope(
          deliveryToken: deliveryToken,
          recipientRoute: route.nickname,
          ciphertext: outerCiphertext,
        );
        await db.transportOutboxDao.enqueue(
          messageId: transportId,
          transportId: transportId,
          transportType: 'group_control',
          deliveryToken: deliveryToken,
          recipientRoute: route.nickname,
          envelopeBytes: envelope.encode(),
          createdAt: createdAt,
        );
      }
    } else {
      final peerName = chat['peer_name'] as String?;
      final peerDeviceId = chat['peer_device_id'] as int?;
      if (peerName == null || peerName.isEmpty || peerDeviceId == null) {
        throw StateError('Direct chat peer mapping is missing: $chatId');
      }
      if (await isBlocked?.call(peerName) == true) return;
      await _ensureDirectSession(
        peerName: peerName,
        peerDeviceId: peerDeviceId,
      );
      final address = SignalProtocolAddress(peerName, peerDeviceId);
      final pin = db.contactTrust.forSending(
          address.getName(), address.getDeviceId());
      final encrypted = await sessionManager.encryptForSend(
        address,
        controlBytes,
      );
      final transportId = _uuid.v4();
      final envelope = Envelope(
        deliveryToken: deliveryToken,
        recipientRoute: peerName,
        ciphertext: Uint8List.fromList(encrypted.serialize()),
      );
      await db.transportOutboxDao.enqueue(
        encryptedFor: pin,
        messageId: transportId,
        transportId: transportId,
        transportType: 'control',
        deliveryToken: deliveryToken,
        recipientRoute: peerName,
        envelopeBytes: envelope.encode(),
        createdAt: createdAt,
      );
    }

    // Control envelopes contain ciphertext only and retry through the durable
    // outbox. A queued offline event remains recoverable.
    await transportOutbox.flush();
  }

  Future<void> _eraseMessageAttachment(String messageId) async {
    final blob = await db.mediaBlobDao.byMessageId(messageId);
    if (blob == null) return;
    final blobId = blob['blob_id'] as String;
    final path = blob['file_path'] as String;
    if (mediaService != null) {
      await mediaService!.wipeAttachmentKey(blobId);
    }
    if (path.isNotEmpty) {
      final file = File(path);
      if (await file.exists()) await file.delete();
    }
    await db.mediaBlobDao.delete(blobId);
  }

  Future<void> editMessage(String messageId, String newText) async {
    final text = newText.trim();
    if (text.isEmpty || text.length > 4000) {
      throw ArgumentError('Message text must contain 1–4000 characters');
    }
    if ((await db.transportOutboxDao.forMessageId(messageId))
        .any((row) => row['state'] == 'pending')) {
      throw StateError('Wait for message delivery before changing it');
    }
    final row = await db.messageDao.byId(messageId);
    if (row == null ||
        row['sender_id'].toString().toLowerCase() !=
            localNickname.toLowerCase() ||
        (row['is_deleted'] as int? ?? 0) == 1) {
      throw StateError('Only your active messages can be edited');
    }
    if (DateTime.now().difference(
          DateTime.fromMillisecondsSinceEpoch((row['sent_at'] as int) * 1000),
        ) >
        messageEditWindow) {
      throw StateError('The message edit window has expired');
    }
    if (await db.mediaBlobDao.byMessageId(messageId) != null) {
      throw StateError('Attachments cannot be edited');
    }
    final revision = (row['edit_revision'] as int? ?? 0) + 1;
    final chatId = row['chat_id'] as String;
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_EDIT_V1:'
        '${jsonEncode({
          'messageId': messageId,
          'revision': revision,
          'text': text,
          'sentAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        })}',
      ),
    );
    await _sendAuthenticatedControl(chatId: chatId, controlBytes: control);
    await db.messageDao.updateEditedMessage(
      messageId: messageId,
      plaintext: text,
      revision: revision,
    );
  }

  Future<void> deleteMessageForEveryone(String messageId) async {
    if ((await db.transportOutboxDao.forMessageId(messageId))
        .any((row) => row['state'] == 'pending')) {
      throw StateError('Wait for message delivery before changing it');
    }
    final row = await db.messageDao.byId(messageId);
    if (row == null ||
        row['sender_id'].toString().toLowerCase() !=
            localNickname.toLowerCase() ||
        (row['is_deleted'] as int? ?? 0) == 1) {
      throw StateError('Only your active messages can be deleted for everyone');
    }
    if (DateTime.now().difference(
          DateTime.fromMillisecondsSinceEpoch((row['sent_at'] as int) * 1000),
        ) >
        messageEditWindow) {
      throw StateError('The message delete window has expired');
    }
    final chatId = row['chat_id'] as String;
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_DELETE_V1:'
        '${jsonEncode({'messageId': messageId})}',
      ),
    );
    await _sendAuthenticatedControl(chatId: chatId, controlBytes: control);
    await _eraseMessageAttachment(messageId);
    await db.messageDao.markDeletedForEveryone(messageId);
  }

  Future<void> setMessagePinned(String messageId, bool pinned) async {
    if ((await db.transportOutboxDao.forMessageId(messageId))
        .any((row) => row['state'] == 'pending')) {
      throw StateError('Wait for message delivery before changing it');
    }
    final row = await db.messageDao.byId(messageId);
    if (row == null || (row['is_deleted'] as int? ?? 0) == 1) {
      throw StateError('Cannot pin a missing or deleted message');
    }
    final chatId = row['chat_id'] as String;
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_PIN_V1:'
        '${jsonEncode({
          'messageId': messageId,
          'pinned': pinned,
        })}',
      ),
    );
    await db.messageDao.setMessagePinned(
      chatId: chatId,
      messageId: messageId,
      pinnedBy: localNickname,
      pinned: pinned,
    );
    await _sendAuthenticatedControl(chatId: chatId, controlBytes: control);
  }

  Future<void> sendTypingState(String chatId, bool isTyping) async {
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_TYPING_V1:'
        '${jsonEncode({
          'chatId': chatId,
          'isTyping': isTyping,
          'sentAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        })}',
      ),
    );
    await _sendAuthenticatedControl(chatId: chatId, controlBytes: control);
  }

  Future<void> updateChatTtl(String chatId, int ttlSeconds) async {
    if (!TtlPreset.all.contains(ttlSeconds)) {
      throw ArgumentError.value(ttlSeconds, 'ttlSeconds', 'Unsupported TTL');
    }
    final chat = await db.chatDao.byId(chatId);
    if (chat == null) throw StateError('Chat does not exist: $chatId');
    if (chat['chat_type'] == 'group') {
      final state = await db.chatDao.groupMembershipState(chatId);
      if ((state?['active'] as int? ?? 1) != 1 ||
          !await db.chatDao.isGroupMember(chatId, localNickname)) {
        throw StateError('You are no longer an active member of this group');
      }
    }
    await db.chatDao.updateDefaultTtl(chatId, ttlSeconds);
    if (chat['chat_type'] == 'group') {
      final control = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_TTL_V1:'
          '${jsonEncode({'groupId': chatId, 'ttlSeconds': ttlSeconds})}',
        ),
      );
      await _sendAuthenticatedControl(chatId: chatId, controlBytes: control);
    }
    onChatChanged?.call(chatId);
  }

  Future<void> _sendHistoryToNewGroupMembers({
    required String groupId,
    required String groupName,
    required int membershipEpoch,
    required List<String> memberNicknames,
  }) async {
    for (final peer in memberNicknames.where(
      (name) => name.toLowerCase() != localNickname.toLowerCase(),
    )) {
      await _sendGroupHistoryToMember(
        groupId: groupId,
        peerName: peer,
        membershipEpoch: membershipEpoch,
        requestId: _uuid.v4(),
      );
    }
  }

  Future<void> _sendGroupHistoryToMember({
    required String groupId,
    required String peerName,
    required int membershipEpoch,
    required String requestId,
  }) async {
    const pageSize = 6;
    final rows = await db.messageDao.forChat(groupId);
    final history = <Map<String, Object?>>[];
    for (final row in rows) {
      final item = <String, Object?>{
        'messageId': row['message_id'],
        'senderId': row['sender_id'],
        'plaintext': row['body_plaintext'] as String? ?? '',
        'sentAt': row['sent_at'],
        'expiresAt': row['expires_at'],
        'replyToId': row['reply_to_id'],
        'editedAt': row['edited_at'],
        'editRevision': row['edit_revision'] as int? ?? 0,
        'isDeleted': (row['is_deleted'] as int? ?? 0) == 1,
        'reactions': (await db.reactionDao.forMessage(
          row['message_id'] as String,
        )).map((reaction) => {
          'senderId': reaction['sender_id'],
          'emoji': reaction['emoji'],
        }).toList(growable: false),
      };
      final blobId = row['media_blob_id'] as String?;
      final viewMode = row['attachment_view_mode'] as String? ?? 'normal';
      if (blobId != null && viewMode == 'normal') {
        try {
          final bytes = await loadAttachment(blobId);
          item['attachmentMimeType'] = row['media_mime_type'] as String?;
          item['attachmentBytes'] = base64Encode(bytes);
        } catch (_) {
          // Keep the message, without a dangling MIME type or sensitive logs.
        }
      }
      history.add(item);
    }

    final pageCount = history.isEmpty ? 1 : (history.length + pageSize - 1) ~/ pageSize;
    for (var pageIndex = 0; pageIndex < pageCount; pageIndex++) {
      final start = pageIndex * pageSize;
      final end = (start + pageSize).clamp(0, history.length);
      final page = Uint8List.fromList(
        utf8.encode(
          'STELLAR_GROUP_HISTORY_PAGE_V1:'
          '${jsonEncode({
            'groupId': groupId,
            'requestId': requestId,
            'membershipEpoch': membershipEpoch,
            'pageIndex': pageIndex,
            'pageCount': pageCount,
            'messages': history.sublist(start, end),
          })}',
        ),
      );
      await _enqueuePairwiseControl(peerName, page);
    }
    await transportOutbox.flush();
  }

  // Group membership, key synchronization and history controls only.
  Future<void> _enqueuePairwiseControl(
    String peerName,
    Uint8List plaintext,
  ) async {
    final direct = await db.chatDao.directByPeer(peerName);
    final deviceId = direct?['peer_device_id'] as int? ?? 1;
    await _ensureDirectSession(peerName: peerName, peerDeviceId: deviceId);
    final address = SignalProtocolAddress(peerName, deviceId);
    final pin = db.contactTrust.forSending(
        address.getName(), address.getDeviceId());
    final encrypted = await sessionManager.encryptForSend(address, plaintext);
    final token = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );
    final transportId = _uuid.v4();
    final envelope = Envelope(
      deliveryToken: token,
      recipientRoute: peerName,
      ciphertext: Uint8List.fromList(encrypted.serialize()),
    );
    await db.transportOutboxDao.enqueue(
      encryptedFor: pin,
      messageId: transportId,
      transportId: transportId,
      transportType: 'group_control',
      deliveryToken: token,
      recipientRoute: peerName,
      envelopeBytes: envelope.encode(),
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
  }

  Future<void> _importGroupHistoryPage({
    required String groupId,
    required String senderNickname,
    required int membershipEpoch,
    required List messages,
  }) async {
    final state = await db.chatDao.groupMembershipState(groupId);
    if (state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        (state['membership_epoch'] as int? ?? 1) != membershipEpoch ||
        !await db.chatDao.isGroupMember(groupId, localNickname) ||
        !await db.chatDao.isGroupMember(groupId, senderNickname) ||
        messages.length > 6) {
      throw StateError('Group history page is not authorized');
    }

    for (final raw in messages) {
      if (raw is! Map<String, dynamic> ||
          raw['messageId'] is! String ||
          raw['senderId'] is! String ||
          raw['plaintext'] is! String ||
          raw['sentAt'] is! int ||
          raw['expiresAt'] is! int) {
        continue;
      }
      final messageId = (raw['messageId'] as String).trim();
      final senderId = (raw['senderId'] as String).trim();
      if (await isBlocked?.call(senderId) == true) continue;
      final sentAt = raw['sentAt'] as int;
      final expiresAt = raw['expiresAt'] as int;
      if (messageId.isEmpty || senderId.isEmpty || expiresAt <=
          DateTime.now().millisecondsSinceEpoch ~/ 1000 ||
          await db.messageDao.byId(messageId) != null) {
        continue;
      }
      final replyTo = raw['replyToId'] is String
          ? (raw['replyToId'] as String).trim()
          : null;
      final inserted = await db.messageDao.insertHistoryMessage(
        messageId: messageId,
        chatId: groupId,
        senderId: senderId,
        plaintext: raw['plaintext'] as String,
        sentAt: sentAt,
        expiresAt: expiresAt,
        replyToId: replyTo == null || replyTo.isEmpty ? null : replyTo,
        editedAt: raw['editedAt'] is int ? raw['editedAt'] as int : null,
        editRevision: raw['editRevision'] is int ? raw['editRevision'] as int : 0,
        isDeleted: raw['isDeleted'] == true,
      );
      if (!inserted) continue;

      final encodedAttachment = raw['attachmentBytes'];
      final mimeType = raw['attachmentMimeType'];
      if (encodedAttachment is String && mimeType is String && mediaService != null) {
        try {
          final bytes = Uint8List.fromList(base64Decode(encodedAttachment));
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final ttlSeconds = expiresAt >= 253402300799
              ? 0
              : (expiresAt - now).clamp(1, 0x7fffffff);
          await mediaService!.storeAttachment(
            rawBytes: bytes,
            messageId: messageId,
            mimeType: mimeType,
            ttlSeconds: ttlSeconds,
          );
        } catch (_) {
          debugEvent('GROUP_HISTORY_ATTACHMENT_IMPORT_FAILED');
        }
      }

      final reactions = raw['reactions'];
      if (reactions is List) {
        for (final reaction in reactions) {
          if (reaction is Map<String, dynamic> &&
              reaction['senderId'] is String && reaction['emoji'] is String) {
            await db.reactionDao.add(
              messageId,
              reaction['senderId'] as String,
              reaction['emoji'] as String,
            );
          }
        }
      }
    }
    await db.chatDao.setHidden(groupId, false);
    onChatChanged?.call(groupId);
  }

  Future<void> _retryPendingGroupKeySyncs() async {
    try {
      for (final chat in await db.chatDao.all()) {
        if (chat['chat_type'] != 'group') continue;
        final groupId = chat['chat_id'] as String;
        final state = await db.chatDao.groupMembershipState(groupId);
        if (state == null || (state['active'] as int? ?? 1) != 1) continue;
        final localEpoch = state['local_key_epoch'] as int? ?? 0;
        final membershipEpoch = state['membership_epoch'] as int? ?? 1;
        if (localEpoch < membershipEpoch) {
          try {
            await retryGroupKeySync(groupId);
          } catch (_) {
            debugEvent('GROUP_KEY_SYNC_RETRY_FAILED');
          }
        }
      }
    } catch (_) {
      debugEvent('GROUP_KEY_SYNC_SCAN_FAILED');
    }
  }

  Future<void> retryGroupKeySync(String groupId) async {
    if (!_groupKeySyncsInFlight.add(groupId)) return;
    try {
      final group = await db.chatDao.byId(groupId);
      final state = await db.chatDao.groupMembershipState(groupId);
      if (group == null || group['chat_type'] != 'group' || state == null ||
          (state['active'] as int? ?? 1) != 1 ||
          !await db.chatDao.isGroupMember(groupId, localNickname)) {
        throw StateError('Only an active group member can retry key sync');
      }
      final epoch = state['membership_epoch'] as int? ?? 1;
      final localEpoch = state['local_key_epoch'] as int? ?? 0;
      if (localEpoch >= epoch) return;
      final owner = state['owner_nickname'] as String;
      final members = (await db.chatDao.groupMembers(groupId))
          .map((row) => row['nickname'] as String)
          .toList(growable: false);
      await _rotateAndPublishGroupKey(
        groupId: groupId,
        groupName: group['display_name'] as String? ?? groupId,
        ownerNickname: owner,
        membershipEpoch: epoch,
        memberNicknames: members,
      );
      onChatChanged?.call(groupId);
    } finally {
      _groupKeySyncsInFlight.remove(groupId);
    }
  }

  /// Sends a Sender Key distribution message individually over Signal.
  /// The distribution payload is authenticated by the pairwise Signal session.
  Future<void> _sendGroupDistributionToMember({
    required String groupId,
    required String groupName,
    required String peerName,
    required List<String> memberNicknames,
    required String ownerNickname,
    required int membershipEpoch,
    Uint8List? distributionBytes,
    bool removed = false,
  }) async {
    final directChat = await db.chatDao.directByPeer(peerName);
    final peerDeviceId = directChat?['peer_device_id'] as int? ?? 1;
    await _ensureDirectSession(
      peerName: peerName,
      peerDeviceId: peerDeviceId,
    );

    final payload = Uint8List.fromList(
      utf8.encode(
        'STELLAR_GROUP_DISTRIBUTION_V1:'
        '${jsonEncode({
          'groupId': groupId,
          'groupName': groupName,
          'senderNickname': localNickname,
          'senderDeviceId': 1,
          'ownerNickname': ownerNickname,
          'membershipEpoch': membershipEpoch,
          'defaultTtlSec': (await db.chatDao.byId(groupId))?['default_ttl_sec'] as int? ?? 3600,
          if (localNickname.toLowerCase() == ownerNickname.toLowerCase())
            'groupPolicy': await db.chatDao.groupPolicy(groupId),
          'members': memberNicknames,
          if (localNickname.toLowerCase() == ownerNickname.toLowerCase())
            'memberRoles': {
              for (final row in await db.chatDao.groupMembers(groupId))
                (row['nickname'] as String): row['role'] as String? ?? 'member',
            },
          'removed': removed,
          if (distributionBytes != null)
            'distribution': base64Encode(distributionBytes),
        })}',
      ),
    );

    final address = SignalProtocolAddress(peerName, peerDeviceId);
    final pin = db.contactTrust.forSending(
        address.getName(), address.getDeviceId());
    final encrypted = await sessionManager.encryptForSend(address, payload);
    final token = Uint8List.fromList(
      utf8.encode(_uuid.v4()).take(16).toList(),
    );
    final envelope = Envelope(
      deliveryToken: token,
      recipientRoute: peerName,
      ciphertext: Uint8List.fromList(encrypted.serialize()),
    );
    final transportId = _uuid.v4();
    await db.transportOutboxDao.enqueue(
      encryptedFor: pin,
      messageId: 'group-distribution:$groupId:$transportId',
      transportId: transportId,
      transportType: 'group_distribution',
      deliveryToken: token,
      recipientRoute: peerName,
      envelopeBytes: envelope.encode(),
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    await transportOutbox.flush();
  }

  Future<void> _rotateAndPublishGroupKey({
    required String groupId,
    required String groupName,
    required String ownerNickname,
    required int membershipEpoch,
    required List<String> memberNicknames,
    String? removedNickname,
  }) async {
    final distribution = await groupCrypto.createOrRotateSenderKey(
      SenderKeyName(groupId, SignalProtocolAddress(localNickname, 1)),
    );
    Object? firstError;
    for (final peer in memberNicknames.where(
      (name) => name.toLowerCase() != localNickname.toLowerCase(),
    )) {
      try {
        await _sendGroupDistributionToMember(
          groupId: groupId,
          groupName: groupName,
          peerName: peer,
          memberNicknames: memberNicknames,
          ownerNickname: ownerNickname,
          membershipEpoch: membershipEpoch,
          distributionBytes: distribution,
        );
      } catch (error) {
        firstError ??= error;
        debugEvent('GROUP_ROSTER_UPDATE_FAILED');
      }
    }
    if (removedNickname != null) {
      try {
        await _sendGroupDistributionToMember(
          groupId: groupId,
          groupName: groupName,
          peerName: removedNickname,
          memberNicknames: memberNicknames,
          ownerNickname: ownerNickname,
          membershipEpoch: membershipEpoch,
          removed: true,
        );
      } catch (error) {
        firstError ??= error;
        debugEvent('GROUP_REMOVAL_NOTICE_FAILED');
      }
    }
    if (firstError != null) {
      throw StateError('Group key update could not reach every member: $firstError');
    }
    await db.chatDao.setGroupLocalKeyEpoch(groupId, membershipEpoch);
  }

  Future<void> createGroupChat({
    required String chatId,
    required String displayName,
    required List<String> memberNicknames,
    int defaultTtlSec = 3600,
  }) async {
    final name = displayName.trim();
    if (name.isEmpty) throw ArgumentError('Group name is required');
    if (await db.chatDao.byId(chatId) != null) {
      throw StateError('Chat already exists: $chatId');
    }

    final membersByKey = <String, String>{};
    for (final raw in memberNicknames) {
      final requested = raw.trim().replaceFirst(RegExp(r'^@'), '');
      if (requested.isEmpty ||
          requested.toLowerCase() == localNickname.trim().toLowerCase()) {
        continue;
      }
      final direct = await db.chatDao.directByPeer(requested);
      // Group calls may invite a valid directory user who has no direct-chat
      // row yet. The regular group UI still selects only from existing chats.
      final peerName = (direct?['peer_name'] as String?)?.trim() ?? requested;
      if (peerName.isEmpty) continue;
      membersByKey.putIfAbsent(peerName.toLowerCase(), () => peerName);
    }
    if (membersByKey.isEmpty) {
      throw ArgumentError('At least one group member is required');
    }

    final remoteMembers = membersByKey.values.toList(growable: false);
    // Resolve every pairwise session before creating local group state.
    for (final peerName in remoteMembers) {
      final direct = await db.chatDao.directByPeer(peerName);
      await _ensureDirectSession(
        peerName: peerName,
        peerDeviceId: direct?['peer_device_id'] as int? ?? 1,
      );
    }

    final roster = <String>[localNickname, ...remoteMembers];
    final desiredMembers = roster.map((value) => value.trim().toLowerCase()).toSet();
    for (final existing in await db.chatDao.all()) {
      if (existing['chat_type'] != 'group' ||
          (existing['display_name'] as String).trim().toLowerCase() != name.toLowerCase()) {
        continue;
      }
      final existingMembers = (await db.chatDao.groupMembers(existing['chat_id'] as String))
          .map((row) => (row['nickname'] as String).trim().toLowerCase())
          .toSet();
      if (existingMembers.length == desiredMembers.length &&
          existingMembers.containsAll(desiredMembers)) {
        throw StateError('A group with this name and members already exists');
      }
    }
    await db.chatDao.insert(
      chatId: chatId,
      chatType: 'group',
      displayName: name,
      defaultTtlSec: defaultTtlSec,
    );
    try {
      await db.chatDao.saveGroupRoster(
        groupId: chatId,
        ownerNickname: localNickname,
        membershipEpoch: 1,
        members: roster,
      );
    } catch (_) {
      await db.chatDao.delete(chatId);
      rethrow;
    }

    // Once an invite can have been transmitted, retain the local group state
    // even if another recipient's session fails; deleting it would leave that
    // recipient with an orphaned invitation.
    await _rotateAndPublishGroupKey(
      groupId: chatId,
      groupName: name,
      ownerNickname: localNickname,
      membershipEpoch: 1,
      memberNicknames: roster,
    );
    unawaited(
      moderationClient.registerGroup(
        groupId: chatId,
        groupName: name,
        nickname: localNickname,
      ).catchError((Object _) {}),
    );
  }

  Future<Message> _insertGroupSystemNotice({
    required String groupId,
    required String senderNickname,
    required String text,
  }) async {
    final group = await db.chatDao.byId(groupId);
    if (group == null || group['chat_type'] != 'group') {
      throw StateError('Group chat not found: $groupId');
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final ttl = group['default_ttl_sec'] as int? ?? 3600;
    final messageId = _uuid.v4();
    await db.messageDao.insertHistoryMessage(
      messageId: messageId,
      chatId: groupId,
      senderId: senderNickname,
      plaintext: text,
      sentAt: now,
      expiresAt: ttl <= 0 ? 253402300799 : now + ttl,
    );
    final row = await db.messageDao.byId(messageId);
    if (row == null) throw StateError('Could not save group system notice');
    await db.chatDao.setHidden(groupId, false);
    onChatChanged?.call(groupId);
    return Message.fromRow(row);
  }

  Future<void> _sendGroupMembershipNotice({
    required String groupId,
    required String message,
  }) async {
    final group = await db.chatDao.byId(groupId);
    if (group == null || group['chat_type'] != 'group') return;
    try {
      await sendDirectMessage(
        chatId: groupId,
        plaintext: message,
        ttlSeconds: group['default_ttl_sec'] as int? ?? 3600,
      );
    } catch (_) {
      // The durable transport outbox retries delivery after transient failures.
      debugEvent('GROUP_MEMBERSHIP_NOTICE_PENDING');
    }
  }

  Future<void> closeGroupForEveryone(String groupId) async {
    final group = await db.chatDao.byId(groupId);
    final state = await db.chatDao.groupMembershipState(groupId);
    final members = (await db.chatDao.groupMembers(groupId))
        .map((row) => row['nickname'] as String)
        .toList(growable: false);
    if (group == null ||
        group['chat_type'] != 'group' ||
        state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        (state['owner_nickname'] as String).toLowerCase() !=
            localNickname.toLowerCase()) {
      throw StateError('Only the active group owner can close the group');
    }
    final epoch = (state['membership_epoch'] as int? ?? 1) + 1;
    final notice = Uint8List.fromList(
      utf8.encode(
        'STELLAR_GROUP_CLOSED_V1:'
        '${jsonEncode({'groupId': groupId, 'membershipEpoch': epoch})}',
      ),
    );
    Object? firstError;
    for (final peer in members.where(
      (name) => name.toLowerCase() != localNickname.toLowerCase(),
    )) {
      try {
        await _enqueuePairwiseControl(peer, notice);
      } catch (error) {
        firstError ??= error;
      }
    }
    if (firstError != null) {
      throw StateError('Group closure could not be queued for every member: $firstError');
    }
    await transportOutbox.flush();
    await db.chatDao.saveGroupRoster(
      groupId: groupId,
      ownerNickname: localNickname,
      membershipEpoch: epoch,
      members: members,
      active: false,
      localKeyEpoch: state['local_key_epoch'] as int? ?? 0,
    );
    onChatChanged?.call(groupId);
  }

  Future<void> leaveGroup(String groupId) async {
    final group = await db.chatDao.byId(groupId);
    final state = await db.chatDao.groupMembershipState(groupId);
    if (group == null || group['chat_type'] != 'group' || state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        !await db.chatDao.isGroupMember(groupId, localNickname)) {
      throw StateError('You are not an active member of this group');
    }
    final owner = (state['owner_nickname'] as String).trim();
    if (owner.toLowerCase() == localNickname.toLowerCase()) {
      throw StateError('Transfer group ownership before leaving');
    }
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_GROUP_LEAVE_REQUEST_V1:'
        '${jsonEncode({'groupId': groupId, 'requestId': _uuid.v4()})}',
      ),
    );
    await _enqueuePairwiseControl(owner, control);
    await transportOutbox.flush();
  }

  Future<Map<String, Object?>> loadGroupPolicy(String groupId) =>
      db.chatDao.groupPolicy(groupId);

  Future<void> updateGroupPolicy({
    required String groupId,
    required bool membersCanSend,
    required bool membersCanSendMedia,
    required int slowModeSeconds,
  }) async {
    if (slowModeSeconds < 0 || slowModeSeconds > 3600) {
      throw ArgumentError.value(slowModeSeconds, 'slowModeSeconds');
    }
    final group = await db.chatDao.byId(groupId);
    final state = await db.chatDao.groupMembershipState(groupId);
    if (group == null ||
        group['chat_type'] != 'group' ||
        state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        (state['owner_nickname'] as String).toLowerCase() !=
            localNickname.toLowerCase()) {
      throw StateError('Only the active group owner can change group settings');
    }
    await db.chatDao.setGroupPolicy(
      groupId: groupId,
      membersCanSend: membersCanSend,
      membersCanSendMedia: membersCanSendMedia,
      slowModeSeconds: slowModeSeconds,
      updatedBy: localNickname,
    );
    final epoch = state['membership_epoch'] as int? ?? 1;
    final control = Uint8List.fromList(
      utf8.encode(
        'STELLAR_GROUP_POLICY_V1:${jsonEncode({
          'groupId': groupId,
          'membershipEpoch': epoch,
          'membersCanSend': membersCanSend,
          'membersCanSendMedia': membersCanSendMedia,
          'slowModeSeconds': slowModeSeconds,
        })}',
      ),
    );
    Object? firstError;
    for (final row in await db.chatDao.groupMembers(groupId)) {
      final peer = row['nickname'] as String;
      if (peer.toLowerCase() == localNickname.toLowerCase()) continue;
      try {
        await _enqueuePairwiseControl(peer, control);
      } catch (error) {
        firstError ??= error;
      }
    }
    await transportOutbox.flush();
    if (firstError != null) {
      throw StateError('Group settings could not reach every member: $firstError');
    }
    await _sendGroupMembershipNotice(
      groupId: groupId,
      message: '$localNickname updated group sending permissions and slow mode.',
    );
    onChatChanged?.call(groupId);
  }

  Future<void> updateGroupMemberRole({
    required String groupId,
    required String nickname,
    required String role,
  }) async {
    if (!const {'admin', 'member'}.contains(role)) {
      throw ArgumentError.value(role, 'role', 'Only admin or member can be assigned');
    }
    final state = await db.chatDao.groupMembershipState(groupId);
    final rows = await db.chatDao.groupMembers(groupId);
    if (state == null ||
        (state['active'] as int? ?? 1) != 1 ||
        (state['owner_nickname'] as String).toLowerCase() !=
            localNickname.toLowerCase() ||
        !rows.any((row) =>
            (row['nickname'] as String).toLowerCase() == nickname.toLowerCase())) {
      throw StateError('Only the active group owner can update a member role');
    }
    await db.chatDao.setGroupMemberRole(groupId, nickname, role);
    final group = await db.chatDao.byId(groupId);
    final members = rows.map((row) => row['nickname'] as String).toList();
    await _rotateAndPublishGroupKey(
      groupId: groupId,
      groupName: group?['display_name'] as String? ?? groupId,
      ownerNickname: state['owner_nickname'] as String,
      membershipEpoch: state['membership_epoch'] as int? ?? 1,
      memberNicknames: members,
    );
    await _sendGroupMembershipNotice(
      groupId: groupId,
      message: '$localNickname changed $nickname to $role.',
    );
    onChatChanged?.call(groupId);
  }

  Future<void> transferGroupOwnership({
    required String groupId,
    required String newOwnerNickname,
  }) async {
    final group = await db.chatDao.byId(groupId);
    final state = await db.chatDao.groupMembershipState(groupId);
    final currentRows = await db.chatDao.groupMembers(groupId);
    if (group == null || group['chat_type'] != 'group' || state == null ||
        (state['active'] as int? ?? 1) != 1) {
      throw StateError('Group chat is not active');
    }
    final currentOwner = (state['owner_nickname'] as String).trim();
    if (currentOwner.toLowerCase() != localNickname.toLowerCase()) {
      throw StateError('Only the active group owner can transfer ownership');
    }
    final newOwner = newOwnerNickname.trim();
    final members = currentRows
        .map((row) => row['nickname'] as String)
        .toList(growable: false);
    if (newOwner.isEmpty ||
        newOwner.toLowerCase() == currentOwner.toLowerCase() ||
        !members.any((name) => name.toLowerCase() == newOwner.toLowerCase())) {
      throw ArgumentError('Choose another active group member as the new owner');
    }
    final epoch = (state['membership_epoch'] as int? ?? 1) + 1;
    await db.chatDao.saveGroupRoster(
      groupId: groupId,
      ownerNickname: newOwner,
      membershipEpoch: epoch,
      members: members,
    );
    final groupName = group['display_name'] as String? ?? groupId;
    await _rotateAndPublishGroupKey(
      groupId: groupId,
      groupName: groupName,
      ownerNickname: newOwner,
      membershipEpoch: epoch,
      memberNicknames: members,
    );
    await _sendGroupMembershipNotice(
      groupId: groupId,
      message: '$localNickname transferred group ownership to $newOwner.',
    );
    onChatChanged?.call(groupId);
  }

  String? _groupOwnerFromRows(List<Map<String, Object?>> rows) {
    for (final row in rows) {
      if (row['role'] == 'owner' && row['nickname'] is String) {
        return (row['nickname'] as String).trim();
      }
    }
    return null;
  }

  Future<void> addGroupMembers({
    required String groupId,
    required List<String> memberNicknames,
  }) async {
    final group = await db.chatDao.byId(groupId);
    if (group == null || group['chat_type'] != 'group') {
      throw StateError('Group chat not found: $groupId');
    }

    final currentRows = await db.chatDao.groupMembers(groupId);
    final current = <String, String>{
      for (final row in currentRows)
        (row['nickname'] as String).trim().toLowerCase():
            (row['nickname'] as String).trim(),
    };
    final state = await db.chatDao.groupMembershipState(groupId);
    final owner = (state?['owner_nickname'] as String?) ??
        _groupOwnerFromRows(currentRows);
    if (owner == null) {
      throw StateError('Group owner is unknown; membership cannot be changed safely');
    }
    if (owner.toLowerCase() != localNickname.trim().toLowerCase() ||
        (state?['active'] as int? ?? 1) != 1) {
      throw StateError('Only the active group owner can add members');
    }

    for (final raw in memberNicknames) {
      final requested = raw.trim().replaceFirst(RegExp(r'^@'), '');
      if (requested.isEmpty || current.containsKey(requested.toLowerCase())) continue;
      if (requested.contains(RegExp(r'\s'))) {
        throw ArgumentError('Stellar usernames cannot contain spaces');
      }
      final direct = await db.chatDao.directByPeer(requested);
      final peerName = (direct?['peer_name'] as String?)?.trim() ?? requested;
      final deviceId = direct?['peer_device_id'] as int? ?? 1;
      await _ensureDirectSession(peerName: peerName, peerDeviceId: deviceId);
      current[peerName.toLowerCase()] = peerName;
    }

    final roster = current.values.toList(growable: false);
    final addedMembers = roster
        .where((name) => !currentRows.any((row) =>
              (row['nickname'] as String).toLowerCase() == name.toLowerCase(),
            ))
        .toList(growable: false);
    final previousEpoch = state?['membership_epoch'] as int? ?? 1;
    final epoch = roster.length == currentRows.length
        ? previousEpoch
        : previousEpoch + 1;
    if (roster.length != currentRows.length) {
      await db.chatDao.saveGroupRoster(
        groupId: groupId,
        ownerNickname: owner,
        membershipEpoch: epoch,
        members: roster,
      );
    } else if ((state?['local_key_epoch'] as int? ?? 0) >= epoch) {
      return;
    }
    final groupName = group['display_name'] as String? ?? groupId;
    await _rotateAndPublishGroupKey(
      groupId: groupId,
      groupName: groupName,
      ownerNickname: owner,
      membershipEpoch: epoch,
      memberNicknames: roster,
    );
    if (addedMembers.isNotEmpty) {
      await _sendHistoryToNewGroupMembers(
        groupId: groupId,
        groupName: groupName,
        membershipEpoch: epoch,
        memberNicknames: addedMembers,
      );
      await _sendGroupMembershipNotice(
        groupId: groupId,
        message: '$localNickname added ${addedMembers.map((name) => '@$name').join(', ')} to the group.',
      );
    }
    onChatChanged?.call(groupId);
  }

  Future<void> removeGroupMember({
    required String groupId,
    required String nickname,
    bool memberLeft = false,
  }) async {
    final group = await db.chatDao.byId(groupId);
    if (group == null || group['chat_type'] != 'group') {
      throw StateError('Group chat not found: $groupId');
    }
    final state = await db.chatDao.groupMembershipState(groupId);
    final currentRows = await db.chatDao.groupMembers(groupId);
    final owner = (state?['owner_nickname'] as String?) ??
        _groupOwnerFromRows(currentRows);
    if (owner == null) {
      throw StateError('Group owner is unknown; membership cannot be changed safely');
    }
    final localRoleRows = currentRows
        .where((row) =>
            (row['nickname'] as String).toLowerCase() ==
            localNickname.trim().toLowerCase())
        .map((row) => row['role'] as String? ?? 'member')
        .toList(growable: false);
    final localRole = localRoleRows.isEmpty ? null : localRoleRows.first;
    if ((owner.toLowerCase() != localNickname.trim().toLowerCase() &&
            localRole != 'admin') ||
        (state?['active'] as int? ?? 1) != 1) {
      throw StateError('Only the active group owner or admin can remove members');
    }
    final targetRow = currentRows.where((row) =>
        (row['nickname'] as String).toLowerCase() == nickname.trim().toLowerCase());
    if (owner.toLowerCase() != localNickname.trim().toLowerCase() &&
        targetRow.isNotEmpty &&
        targetRow.first['role'] != 'member') {
      throw StateError('Admins can remove members, but only the owner can remove admins');
    }
    final target = nickname.trim();
    if (target.isEmpty ||
        target.toLowerCase() == localNickname.trim().toLowerCase()) {
      throw StateError('The group owner cannot remove themselves');
    }
    final roster = currentRows
        .map((row) => row['nickname'] as String)
        .where((member) => member.toLowerCase() != target.toLowerCase())
        .toList(growable: false);
    final previousEpoch = state?['membership_epoch'] as int? ?? 1;
    final membershipChanged = roster.length != currentRows.length;
    final epoch = membershipChanged ? previousEpoch + 1 : previousEpoch;
    if (membershipChanged) {
      await db.chatDao.saveGroupRoster(
        groupId: groupId,
        ownerNickname: owner,
        membershipEpoch: epoch,
        members: roster,
      );
    } else if ((state?['local_key_epoch'] as int? ?? 0) >= epoch) {
      return;
    }
    final groupName = group['display_name'] as String? ?? groupId;
    await _rotateAndPublishGroupKey(
      groupId: groupId,
      groupName: groupName,
      ownerNickname: owner,
      membershipEpoch: epoch,
      memberNicknames: roster,
      removedNickname: target,
    );
    await _sendGroupMembershipNotice(
      groupId: groupId,
      message: memberLeft
          ? '$target left the group.'
          : '$target was removed from the group by $localNickname.',
    );
    onChatChanged?.call(groupId);
  }

  Future<void> createDirectChat({
    required String chatId,
    required String displayName,
    required String peerName,
    required int peerDeviceId,
  }) async {
    final existing = await db.chatDao.byId(chatId);
    if (existing != null) return;

    await db.chatDao.insert(
      chatId: chatId,
      chatType: "direct",
      displayName: displayName,
      defaultTtlSec: 3600,
      peerName: peerName,
      peerDeviceId: peerDeviceId,
    );
  }
}
