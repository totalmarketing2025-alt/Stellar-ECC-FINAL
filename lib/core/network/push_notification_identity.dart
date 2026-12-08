import 'dart:collection';

import 'package:crypto/crypto.dart';

/// Stable, opaque identity shared by the FCM system alert and the local
/// notification for the same encrypted relay envelope.
String messageNotificationKey(List<int> envelopeBytes) =>
    sha256.convert(envelopeBytes).toString();

/// Avoid reposting a system notification after the user taps it and the app
/// catches up with the corresponding relay envelope.
class OpenedMessageNotificationWakes {
  OpenedMessageNotificationWakes._();

  static const _retention = Duration(minutes: 2);
  static const _maxEntries = 128;
  static final LinkedHashMap<String, DateTime> _opened = LinkedHashMap();

  static void markOpened(String? wakeId) {
    if (wakeId == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(wakeId)) {
      return;
    }
    _prune();
    _opened.remove(wakeId);
    _opened[wakeId] = DateTime.now();
    while (_opened.length > _maxEntries) {
      _opened.remove(_opened.keys.first);
    }
  }

  static bool consume(String wakeId) {
    _prune();
    return _opened.remove(wakeId) != null;
  }

  static void _prune() {
    final cutoff = DateTime.now().subtract(_retention);
    _opened.removeWhere((_, openedAt) => openedAt.isBefore(cutoff));
  }
}
