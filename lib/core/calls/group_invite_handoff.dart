import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../network/delivery_scheduler.dart';
import '../network/envelope.dart';
import '../storage/call_invite_cache.dart';
import '../storage/database.dart';
import 'call_compatibility.dart';
import 'call_signal_authenticator.dart';
import 'call_signal_cipher.dart';
import 'group_call_protocol.dart';

enum GroupInviteStatus { processed, waitingForMembers, awaitingForeground }

/// A Signal message can only be opened once. Keep the authenticated invitation
/// in SQLCipher while group metadata catches up. Notification and dispatch both
/// require the *current* local roster, contact pin and block list.
class GroupInviteHandoff {
  static Future<GroupInviteStatus> process({
    required StellarDatabase db,
    required CallSignalCipher cipher,
    required Envelope envelope,
    required String sender,
    required String recipient,
    required bool background,
    required Future<Set<String>> Function() readBlocked,
    required Future<void> Function(String signed, String roomId) onReady,
  }) async {
    final token = envelope.deliveryToken;
    final frame = envelope.ciphertext;
    if (!CallSignalCipher.backgroundInvite(frame) ||
        sender.isEmpty ||
        recipient.isEmpty) {
      throw const FormatException('Invalid group invitation');
    }
    var status = GroupInviteStatus.processed;
    await db.messageDao.processDeliveryOnce(token, () async {
      Future<void> finish() async {
        await db.messageDao.markEnvelopeProcessed(token);
        db.callInvites.remove(token);
      }

      if ((await readBlocked()).contains(sender)) return finish();
      final cached = db.callInvites.read(token, sender, frame);
      if (cached == null) {
        // Expiry can run after the token claim on another engine. A sweep
        // commits a processed marker before removing the signed copy.
        db.callInvites.sweep();
        if (await db.messageDao.isProcessedEnvelope(token)) return;
        if (db.callInvites.contains(token)) {
          throw StateError('Group invitation envelope mismatch');
        }
      }
      final signed = cached ?? await cipher.open(sender, frame);
      final payload = _verify(db, signed, sender, recipient);
      if (payload == null) return finish();
      final sentAt = payload['sentAt'] as int;
      if (cached == null) {
        // No await between verification and storage. In particular, a missing
        // group or a partially synced member list must not lose the invite.
        db.callInvites.store(token, sender, frame, signed, sentAt: sentAt);
      }

      // Reading the block list may cross a platform channel. Read the
      // roster afterwards so an edit during that wait is not missed.
      final blocked = await readBlocked();
      final chatId = payload['chatId'] as String;
      final chat = await db.chatDao.byId(chatId);
      final rows = await db.chatDao.groupMembers(chatId);
      final members = GroupCallProtocol.members(
        rows.map((row) => row['nickname']?.toString() ?? ''),
      );
      if (chat?['chat_type'] != 'group' ||
          !GroupCallProtocol.validMembers(members, recipient) ||
          !members.contains(sender) ||
          GroupCallProtocol.membershipDigest(members) !=
              payload['membersDigest']) {
        status = GroupInviteStatus.waitingForMembers;
        return;
      }

      // A key change, block, account switch or expiry may race roster I/O.
      if (!CallCompatibility.allowsLocalPeers(
              members.where((member) => member != recipient),
              blocked,
              db.contactTrust) ||
          db.callInvites.read(token, sender, frame) == null ||
          _verify(db, signed, sender, recipient) == null) {
        return finish();
      }
      await onReady(signed, payload['roomId'] as String);
      if (background) {
        status = GroupInviteStatus.awaitingForeground;
      } else {
        await finish();
      }
    }, deferForForeground: true);
    return status;
  }

  static Map<String, dynamic>? _verify(
    StellarDatabase db,
    String signed,
    String sender,
    String recipient,
  ) {
    if (!signed.startsWith(DeliveryScheduler.prefix)) return null;
    final trust = db.contactTrust.read(sender, 1);
    if (trust == null || trust.changed) return null;
    try {
      final payload =
          jsonDecode(signed.substring(DeliveryScheduler.prefix.length));
      if (payload is! Map<String, dynamic> ||
          payload['type'] != 'group-invite' ||
          !GroupCallProtocol.isValidGroupSignal(payload)) {
        return null;
      }
      final chatId = payload['chatId'];
      final sentAt = payload['sentAt'];
      final signature = payload.remove('signature');
      if (chatId is! String ||
          chatId.isEmpty ||
          (payload['kind'] != 'voice' && payload['kind'] != 'video') ||
          sentAt is! int ||
          (DateTime.now().millisecondsSinceEpoch - sentAt).abs() >=
              CallInviteCache.maxAge.inMilliseconds ||
          signature is! String ||
          signature.length > 256) {
        return null;
      }
      return CallSignalAuthenticator.verifyAndPreserveSignature(
        identityKey: IdentityKey.fromBytes(trust.pinned, 0),
        recipient: recipient,
        payload: payload,
        signature: Uint8List.fromList(base64Decode(signature)),
      );
    } on FormatException {
      return null;
    }
  }
}
