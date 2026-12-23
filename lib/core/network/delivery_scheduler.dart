import 'dart:typed_data';

/// Calls and chat each preserve FIFO. The prefix only chooses a queue.
/// The listener still checks identity, signature, replay and blocking.
class DeliveryScheduler {
  Future<void> _calls = Future<void>.value();
  Future<void> _messages = Future<void>.value();

  static const prefix = 'STELLAR_CALL_V1:';

  static bool isCall(Uint8List bytes) {
    if (bytes.length < 14 || bytes[0] != 0 || bytes[1] != 1) return false;
    final data = ByteData.sublistView(bytes);
    final route = 8 + data.getUint16(6);
    if (route + 2 > bytes.length) return false;
    final start = route + 2 + data.getUint16(route) + 4;
    if (start + prefix.length > bytes.length ||
        data.getUint32(start - 4) != bytes.length - start) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (bytes[start + i] != prefix.codeUnitAt(i)) return false;
    }
    return true;
  }

  Future<void> add({
    required bool call,
    required Future<void> Function() process,
  }) {
    final next = (call ? _calls : _messages).then((_) => process());
    final tail = next.catchError((Object _) {});
    if (call) {
      _calls = tail;
    } else {
      _messages = tail;
    }
    return next;
  }
}
