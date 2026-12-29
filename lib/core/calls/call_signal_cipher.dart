import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/session_manager.dart';
import '../network/delivery_scheduler.dart';
import '../network/directory_user_bundle.dart';

/// V2 is a framing change. Payload protection uses the same Signal sessions
/// and the same per-device identity pins as direct messages. The application
/// still checks the inner signature, recipient, age and room membership.
/// Never fall back to sending a V1 frame if encryption fails.
class CallSignalCipher {
  CallSignalCipher(this.sessions, this.lookup);
  final SessionManager sessions;
  final Future<DirectoryUserBundle> Function(String name) lookup;
  static const prefix = DeliveryScheduler.encryptedPrefix;
  static const _maxFrame = 256 * 1024;

  Future<Uint8List> seal(String peer, Uint8List signed) async {
    final recipient = peer.trim().toLowerCase();
    final invitation = _isInvite(signed);
    final address = SignalProtocolAddress(recipient, 1);
    if (recipient.isEmpty || signed.length > _maxFrame) {
      throw const FormatException('Invalid call signal');
    }
    final message =
        await sessions.encryptControl(address, signed, () => lookup(recipient));
    return Uint8List.fromList([
      ...prefix.codeUnits,
      invitation ? 1 : 0,
      message.getType(),
      ...message.serialize()
    ]);
  }

  static bool isEncrypted(Uint8List frame) =>
      frame.length > prefix.length + 2 &&
      frame.length <= _maxFrame + 1024 &&
      frame[prefix.length] <= 1 &&
      ascii.decode(Uint8List.sublistView(frame, 0, prefix.length),
              allowInvalid: true) ==
          prefix;

  static bool backgroundInvite(Uint8List frame) =>
      isEncrypted(frame) && frame[prefix.length] == 1;

  static bool consumesPreKey(Uint8List frame) =>
      isEncrypted(frame) &&
      frame[prefix.length + 1] == CiphertextMessage.prekeyType;

  static bool _isInvite(Uint8List signed) {
    final text = utf8.decode(signed);
    if (!text.startsWith(DeliveryScheduler.prefix)) {
      throw const FormatException('Incorrect call payload type');
    }
    final body = jsonDecode(text.substring(DeliveryScheduler.prefix.length));
    if (body is! Map ||
        body['signature'] is! String ||
        body['type'] is! String) {
      throw const FormatException('Unsigned call payload');
    }
    if (body['type'] != 'group-invite') return false;
    const inviteFields = {
      'type',
      'roomId',
      'membersDigest',
      'callId',
      'chatId',
      'kind',
      'sentAt',
      'recipient',
      'signature'
    };
    if (signed.length > 4096 ||
        body.keys.any((key) => !inviteFields.contains(key))) {
      throw const FormatException('Unexpected group invite fields');
    }
    return true;
  }

  Future<String> open(String peer, Uint8List frame) async {
    final sender = peer.trim().toLowerCase();
    if (sender.isEmpty || !isEncrypted(frame)) {
      throw const FormatException('Encrypted signaling required');
    }
    final bytes = Uint8List.sublistView(frame, prefix.length + 2);
    final address = SignalProtocolAddress(sender, 1);
    final CiphertextMessage message;
    switch (frame[prefix.length + 1]) {
      case CiphertextMessage.prekeyType:
        final first = PreKeySignalMessage(bytes);
        // Preserve the directory binding on first contact. For an established
        // identity, libsignal checks the local pin instead of trusting a new
        // directory entry. The comparison is of public keys.
        if (await sessions.identityStore.getIdentity(address) == null) {
          final remote = await lookup(sender);
          if (remote.nickname.trim().toLowerCase() != sender ||
              remote.deviceId != 1 ||
              base64Encode(first.getIdentityKey().serialize()) !=
                  remote.identityKey) {
            throw const FormatException('Unbound caller');
          }
        }
        message = first;
      case CiphertextMessage.whisperType:
        message = SignalMessage.fromSerialized(bytes);
      default:
        throw const FormatException('Invalid call ciphertext type');
    }
    final plaintext = await sessions.decryptReceived(address, message);
    if (_isInvite(plaintext) != backgroundInvite(frame)) {
      throw const FormatException('Mismatched call type');
    }
    return utf8.decode(plaintext);
  }
}
