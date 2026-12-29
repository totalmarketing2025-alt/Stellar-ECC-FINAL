import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

/// A Stellar-only QR envelope around libsignal's directional fingerprints.
/// No private key, raw public key or nickname is serialized in the QR.
class ContactCode {
  ContactCode._(this._value);
  final Fingerprint _value;
  static const _prefix = 'STELLAR-VERIFY-1:';

  static ContactCode create({
    required String localName,
    required Uint8List localKey,
    required String peerName,
    required Uint8List peerKey,
    required int peerDevice,
  }) {
    final local = localName.trim().toLowerCase();
    final peer = peerName.trim().toLowerCase();
    if (local.isEmpty ||
        peer.isEmpty ||
        peer == local ||
        peerDevice < 1 ||
        localKey.length != 33 ||
        peerKey.length != 33) {
      throw const FormatException('Invalid contact');
    }
    Uint8List id(String name, int device) =>
        Uint8List.fromList(utf8.encode(jsonEncode(['stellar', name, device])));
    final fp = NumericFingerprintGenerator(5200).createFor(
      1,
      id(local, 1),
      IdentityKey.fromBytes(localKey, 0),
      id(peer, peerDevice),
      IdentityKey.fromBytes(peerKey, 0),
    );
    return ContactCode._(fp);
  }

  String get digits => _value.displayableFingerprint.getDisplayText();
  String get grouped =>
      [for (var i = 0; i < 60; i += 5) digits.substring(i, i + 5)].join(' ');
  String get qr =>
      _prefix + base64UrlEncode(_value.scannableFingerprint.fingerprints);

  bool matches(String text) {
    if (text.length != qr.length || !text.startsWith(_prefix)) return false;
    try {
      final raw = base64Url.decode(text.substring(_prefix.length));
      if (_prefix + base64UrlEncode(raw) != text) return false;
      return _value.scannableFingerprint.compareTo(raw);
    } catch (_) {
      return false;
    }
  }
}
