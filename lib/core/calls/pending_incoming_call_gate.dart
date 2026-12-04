import '../../domain/models/call_session.dart';
import 'call_signal_router.dart';

/// Keeps incoming-call termination signals that race Android's asynchronous
/// external-call check. Call IDs are unique; identity checks also bind the
/// marker to the authenticated chat, call kind, and peer.
class PendingIncomingCallGate {
  PendingIncomingCallGate({DateTime Function()? now})
      : _now = now ?? DateTime.now;

  static const Duration _terminalRetention = Duration(minutes: 2);
  static const int _maxTerminalMarkers = 256;

  final DateTime Function() _now;
  final Map<String, CallSession> _checkingOffers = <String, CallSession>{};
  final Map<String, _TerminalMarker> _terminalMarkers =
      <String, _TerminalMarker>{};

  bool begin(CallSession offer) {
    _purgeExpiredMarkers();
    if (_checkingOffers.containsKey(offer.callId)) return false;

    final marker = _terminalMarkers[offer.callId];
    if (marker != null) {
      if (_sameIdentity(marker.session, offer)) return false;
      _terminalMarkers.remove(offer.callId);
    }

    _checkingOffers[offer.callId] = offer;
    return true;
  }

  /// Records end/reject even if it arrived just before the offer. That handles
  /// relay reordering too; the short-lived marker is keyed to the call UUID.
  bool captureTermination(CallSignal signal) {
    if (signal.type != 'end' && signal.type != 'reject') return false;
    _purgeExpiredMarkers();

    final offer = _checkingOffers[signal.session.callId];
    final matches = offer != null && _sameIdentity(offer, signal.session);
    if (matches || offer == null) {
      _terminalMarkers[signal.session.callId] =
          _TerminalMarker(signal.session, _now());
      _trimMarkers();
    }
    return matches;
  }

  bool isPending(CallSession session) {
    final offer = _checkingOffers[session.callId];
    return offer != null && _sameIdentity(offer, session);
  }

  bool wasTerminated(CallSession session) {
    _purgeExpiredMarkers();
    final marker = _terminalMarkers[session.callId];
    return marker != null && _sameIdentity(marker.session, session);
  }

  void finish(CallSession session) {
    final offer = _checkingOffers[session.callId];
    if (offer != null && _sameIdentity(offer, session)) {
      _checkingOffers.remove(session.callId);
    }
  }

  void clear() {
    _checkingOffers.clear();
    _terminalMarkers.clear();
  }

  bool _sameIdentity(CallSession left, CallSession right) {
    final leftPeer = left.remoteNickname?.trim().toLowerCase();
    final rightPeer = right.remoteNickname?.trim().toLowerCase();
    return left.callId == right.callId &&
        left.chatId == right.chatId &&
        left.kind == right.kind &&
        leftPeer == rightPeer;
  }

  void _purgeExpiredMarkers() {
    final cutoff = _now().subtract(_terminalRetention);
    _terminalMarkers.removeWhere((_, marker) => marker.receivedAt.isBefore(cutoff));
  }

  void _trimMarkers() {
    while (_terminalMarkers.length > _maxTerminalMarkers) {
      _terminalMarkers.remove(_terminalMarkers.keys.first);
    }
  }
}

class _TerminalMarker {
  const _TerminalMarker(this.session, this.receivedAt);

  final CallSession session;
  final DateTime receivedAt;
}
