import 'dart:convert';
import 'dart:typed_data';

import '../security/platform_key_store.dart';

/// The preference is read once per call. Never downgrade an active call on
/// network changes, ICE restarts or a change to the next-call preference.
class CallPrivacy {
  CallPrivacy({PlatformKeyStore? store}) : _store = store ?? PlatformKeyStore();

  final PlatformKeyStore _store;
  static const _key = 'stellar_ecc.calls_relay_only_v1';
  // flutter_webrtc 0.11.7, libwebrtc/include/rtc_types.h, kMaxIceServerSize.
  static const _maxTurnServers = 8;

  Future<bool> readEnabled() async {
    final bytes = await _store.readSecret(_key);
    if (bytes == null) return false; // New install, opt-in.
    if (bytes.length != 1 || bytes.single > 1) {
      throw StateError('Call privacy setting unavailable');
    }
    return bytes.single == 1;
  }

  Future<void> setEnabled(bool enabled) async {
    await _store.writeSecret(_key, Uint8List.fromList([enabled ? 1 : 0]));
    if (await readEnabled() != enabled) {
      throw StateError('Call privacy setting not saved');
    }
  }

  static final _turnUrl = RegExp(
    r'^turns?:(?:[a-z0-9][a-z0-9.-]*|\[[0-9a-f:]+\])(?::([0-9]{1,5}))?(?:\?transport=(?:udp|tcp))?$',
    caseSensitive: false,
  );

  /// STUN-only servers and unauthenticated TURN endpoints cannot provide
  /// private calling. Only send known configuration fields to the plugin.
  static Map<String, dynamic> iceConfiguration(
    List<dynamic> servers, {
    required bool relayOnly,
  }) {
    if (!relayOnly) return {'iceServers': servers};
    final turns = <Map<String, dynamic>>[];
    for (final entry in servers) {
      if (entry is! Map) continue;
      final user = entry['username'];
      final password = entry['credential'];
      if (user is! String ||
          user.trim().isEmpty ||
          password is! String ||
          password.trim().isEmpty) {
        continue;
      }
      final urls = entry['urls'];
      for (final url in urls is List ? urls : [urls]) {
        if (url is! String) continue;
        final match = _turnUrl.firstMatch(url);
        if (match == null) continue;
        final port = int.tryParse(match.group(1) ?? '3478') ?? 0;
        if (port == 0 || port > 65535) continue;
        // Desktop WebRTC stores one URI per ICE server. Keep UDP and TCP
        // alternatives in separate entries and bound the native server list.
        turns.add({'urls': url, 'username': user, 'credential': password});
        if (turns.length == _maxTurnServers) break;
      }
      if (turns.length == _maxTurnServers) break;
    }
    if (turns.isEmpty) {
      throw StateError('Private calls require an authenticated TURN relay');
    }
    return {'iceServers': turns, 'iceTransportPolicy': 'relay'};
  }

  // The native relay policy is the transport boundary. Also protect the
  // signaling path on renegotiation, including candidates embedded in SDP.
  static String? _relayCandidate(Object? raw) {
    if (raw is! String || raw.contains(RegExp(r'[\r\n]'))) return null;
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 8 ||
        !parts.first.startsWith('candidate:') ||
        parts[6] != 'typ' ||
        parts[7] != 'relay') {
      return null;
    }
    for (var i = 8; i < parts.length; i += 2) {
      if (i + 1 >= parts.length) return null;
      // A TURN related address can be the caller's public IP.
      if (parts[i] == 'raddr') {
        parts[i + 1] = parts[i + 1].contains(':') ? '::' : '0.0.0.0';
      } else if (parts[i] == 'rport') {
        parts[i + 1] = '0';
      }
    }
    return parts.join(' ');
  }

  /// Call before signing. A null result drops a non-relayed trickle
  /// candidate. Reject malformed SDP rather than sending an unsafe offer.
  static Map<String, dynamic>? protectOutgoing(Map<String, dynamic> fields) {
    if (fields.containsKey('candidate')) {
      if (fields.containsKey('sdp')) {
        throw const FormatException('Ambiguous private call signal');
      }
      final ice = fields['candidate'];
      if (ice is! Map) return null;
      final safe = _relayCandidate(ice['candidate']);
      if (safe == null) return null;
      return {
        ...fields,
        'candidate': {...ice, 'candidate': safe}
      };
    }
    if (!fields.containsKey('sdp')) return fields;
    final sdp = fields['sdp'];
    if (sdp is! String || sdp.isEmpty) {
      throw const FormatException('Missing private call description');
    }
    final lines = const LineSplitter().convert(sdp);
    final allowed = {'0.0.0.0', '127.0.0.1', '::', '::1'};
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.startsWith('a=remote-candidates:')) {
        throw const FormatException('Unexpected remote candidate list');
      }
      if (!line.startsWith('a=candidate:')) continue;
      final candidate = _relayCandidate(line.substring(2));
      if (candidate == null) {
        throw const FormatException('Non-relayed candidate in private call');
      }
      allowed.add(candidate.split(' ')[4]);
      lines[i] = 'a=$candidate';
    }
    for (final line in lines) {
      final address = RegExp(r'\bIN\s+IP[46]\s+(\S+)').firstMatch(line);
      if (address != null && !allowed.contains(address.group(1))) {
        throw const FormatException('Unexpected private call address');
      }
    }
    return {...fields, 'sdp': '${lines.join('\r\n')}\r\n'};
  }
}
