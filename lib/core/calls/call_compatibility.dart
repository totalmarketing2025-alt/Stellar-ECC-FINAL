import 'dart:async';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/call_capability.dart';
import '../crypto/directory_signal_adapter.dart';
import '../network/directory_user_bundle.dart';
import '../storage/contact_trust.dart';
import 'group_call_protocol.dart';

enum CallSetupIssue implements Exception { update, retry, verify, blocked }

typedef CheckCallPeers = Future<void> Function(Iterable<String> peers);

/// A fresh check for every outgoing call, including established chat sessions.
/// Sending a receipt to the relay does not prove that the peer can read it.
class CallCompatibility {
  const CallCompatibility({
    required this.lookup,
    required this.trust,
    required this.blocked,
    this.timeout = const Duration(seconds: 8),
  });

  final Future<DirectoryUserBundle> Function(String) lookup;
  final ContactTrust trust;
  final Future<Set<String>> Function() blocked;
  final Duration timeout;

  // An invitation authenticates its sender, but every device in the mesh
  // will exchange control messages with every other participant. Apply each
  // device's own policy before showing an invitation or contacting anyone.
  // First contact still uses the normal Signal identity check when sealing.
  static bool allowsLocalPeers(Iterable<String> peers, Set<String> denied,
          ContactTrust trust) =>
      peers.every((name) =>
          !denied.contains(name) && trust.read(name, 1)?.changed != true);

  Future<void> requireAll(Iterable<String> peers) async {
    final members = GroupCallProtocol.members(peers);
    if (members.isEmpty ||
        members.length >= GroupCallProtocol.maxParticipants ||
        members.any((name) => !RegExp(r'^[a-z0-9_]{3,32}$').hasMatch(name))) {
      throw CallSetupIssue.retry;
    }
    try {
      final denied = await blocked().timeout(timeout);
      if (members.any(denied.contains)) throw CallSetupIssue.blocked;
      // Complete all lookups before making any decision or sending invitations.
      final bundles = await Future.wait(members.map(lookup)).timeout(timeout);
      final issues = <CallSetupIssue>{};
      for (var i = 0; i < members.length; i++) {
        final issue = _check(members[i], bundles[i]);
        if (issue != null) issues.add(issue);
      }
      for (final issue in [
        CallSetupIssue.verify,
        CallSetupIssue.retry,
        CallSetupIssue.update
      ]) {
        if (issues.contains(issue)) throw issue;
      }
    } on CallSetupIssue {
      rethrow;
    } catch (_) {
      throw CallSetupIssue.retry;
    }
  }

  CallSetupIssue? _check(String name, DirectoryUserBundle remote) {
    if (remote.nickname.trim().toLowerCase() != name ||
        remote.deviceId != 1 ||
        remote.registrationId < 1 ||
        remote.registrationId > 0x7fffffff) {
      return CallSetupIssue.retry;
    }
    final bundle = const DirectorySignalAdapter().toPreKeyBundle(remote);
    final preKey = bundle.getSignedPreKey();
    final identity = bundle.getIdentityKey();
    if (preKey == null ||
        !Curve.verifySignature(identity.publicKey, preKey.serialize(),
            bundle.getSignedPreKeySignature())) {
      return CallSetupIssue.retry;
    }
    final key = identity.serialize();
    if (!trust.allows(name, 1, key, sending: true)) {
      return CallSetupIssue.verify;
    }
    if (remote.callCapability == null) return CallSetupIssue.update;
    if (!CallCapability.supportsEncryptedCalls(remote.callCapability,
        nickname: name,
        deviceId: remote.deviceId,
        registrationId: remote.registrationId,
        identity: identity)) {
      return CallSetupIssue.retry;
    }
    // Pin the same key used for the compatibility check, without marking it
    // verified. A later session lookup must not substitute a different identity.
    if (!trust.pin(name, 1, key) ||
        !trust.allows(name, 1, key, sending: true)) {
      return CallSetupIssue.verify;
    }
    return null;
  }
}
