import 'dart:typed_data';

import 'package:crypto/crypto.dart' as std_crypto;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

/// Standalone key display in the Security Center. Contact verification
/// uses libsignal's directional fingerprint in ContactCode.
class FingerprintFormatter {
  static String forIdentityKey(IdentityKey identityKey) {
    final hash = std_crypto.sha256.convert(identityKey.serialize());
    return _formatGrouped(Uint8List.fromList(hash.bytes));
  }

  static String _formatGrouped(Uint8List bytes) {
    // Preserve the existing standalone display across upgrades.
    final groups = <String>[];
    for (var i = 0; i < 12 && i * 2 < bytes.length; i++) {
      final chunk = (bytes[(i * 2) % bytes.length] << 8) |
          bytes[(i * 2 + 1) % bytes.length];
      groups.add((chunk % 100000).toString().padLeft(5, '0'));
    }
    return groups.join(' ');
  }
}
