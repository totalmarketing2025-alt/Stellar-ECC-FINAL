import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

/// A signed statement of supported signaling, never permission to accept
/// cleartext. Coarse UTC days keep exact activity times out of the directory.
class CallCapability {
  static const version = 2;
  static const lifetimeDays = 30;
  static const _domain = 'stellar-call-capability-v1';

  static int _day(DateTime now) =>
      now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  static Uint8List _statement(String nickname, int deviceId, int registrationId,
          IdentityKey identity, int day) =>
      utf8.encode(jsonEncode([
        _domain,
        nickname.trim().toLowerCase(),
        deviceId,
        registrationId,
        base64Encode(identity.serialize()),
        version,
        day,
      ]));

  static Map<String, dynamic> issue({
    required String nickname,
    required int deviceId,
    required int registrationId,
    required IdentityKeyPair identity,
    DateTime? now,
  }) {
    final day = _day(now ?? DateTime.now());
    final proof = Curve.calculateSignature(
        identity.getPrivateKey(),
        _statement(
            nickname, deviceId, registrationId, identity.getPublicKey(), day));
    return {'version': version, 'day': day, 'signature': base64Encode(proof)};
  }

  static bool supportsEncryptedCalls(
    Object? record, {
    required String nickname,
    required int deviceId,
    required int registrationId,
    required IdentityKey identity,
    DateTime? now,
  }) {
    if (record is! Map ||
        record['version'] is! int ||
        record['version'] != version) {
      return false;
    }
    final day = record['day'];
    final proof = record['signature'];
    if (day is! int || proof is! String || proof.length != 88) return false;
    final age = _day(now ?? DateTime.now()) - day;
    if (age < -1 || age >= lifetimeDays) return false;
    try {
      final bytes = base64Decode(proof);
      return bytes.length == 64 &&
          base64Encode(bytes) == proof &&
          Curve.verifySignature(
              identity.publicKey,
              _statement(nickname, deviceId, registrationId, identity, day),
              bytes);
    } catch (_) {
      return false;
    }
  }
}
