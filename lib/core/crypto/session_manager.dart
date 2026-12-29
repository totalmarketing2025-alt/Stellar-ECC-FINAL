import 'dart:async';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import 'signal_stores.dart';
import '../storage/contact_trust.dart';
import 'signal_bundle_serializer.dart';
import 'directory_signal_adapter.dart';
import '../network/directory_user_bundle.dart';

/// Thin orchestration over libsignal's SessionBuilder/SessionCipher/
/// GroupCipher — this class does not implement any cryptographic primitive
/// itself; it only sequences calls into the audited library. Mirrors the
/// Kotlin SessionManager from the earlier native-implementation phase,
/// ported to the Flutter/Dart stack.
class SessionManager {
  SessionManager({
    required this.identityStore,
    required this.preKeyStore,
    required this.signedPreKeyStore,
    required this.sessionStore,
  });

  final StellarIdentityKeyStore identityStore;
  final StellarPreKeyStore preKeyStore;
  final StellarSignedPreKeyStore signedPreKeyStore;
  final StellarSessionStore sessionStore;

  // Process-local hint only. A new launch must advertise its own capabilities.
  String? _publishedFor;
  DateTime? _publishedAt;
  void markBundlePublished(String nickname) {
    _publishedFor = nickname;
    _publishedAt = DateTime.now();
  }

  bool needsBundleRefresh(String nickname) =>
      _publishedFor != nickname || _publishedAt == null ||
      DateTime.now().difference(_publishedAt!).abs() >= const Duration(days: 7);

  // Signal Double Ratchet state is mutable. Every operation touching the
  // same remote Signal address must be serialized so concurrent encrypt/
  // decrypt operations cannot race on the persisted session state.
  final Map<String, Future<void>> _sessionLocks = {};

  Future<T> _withSessionLock<T>(
    SignalProtocolAddress address,
    Future<T> Function() operation,
  ) async {
    final key = '${address.getName()}:${address.getDeviceId()}';
    final previous = _sessionLocks[key] ?? Future<void>.value();
    final gate = Completer<void>();

    _sessionLocks[key] = gate.future;

    try {
      await previous;
      return await operation();
    } finally {
      if (!gate.isCompleted) {
        gate.complete();
      }

      if (identical(_sessionLocks[key], gate.future)) {
        _sessionLocks.remove(key);
      }
    }
  }

  Future<bool> confirmContact(ContactTrustSnapshot shown, Uint8List localKey,
      bool Function() stillActive) {
    final address = SignalProtocolAddress(shown.name, shown.deviceId);
    return _withSessionLock(address, () =>
        identityStore.confirmContact(shown, localKey, stillActive));
  }

  Future<PreKeyBundle> buildLocalPreKeyBundle() async {
    const deviceId = 1;

    final registrationId =
        await identityStore.getLocalRegistrationId();

    final identityKeyPair =
        await identityStore.getIdentityKeyPair();

    final preKey =
        await preKeyStore.loadFirstPreKey();

    if (preKey == null) {
      throw StateError('No one-time prekey available');
    }

    const signedPreKeyId = 0;
    final signedPreKey =
        await signedPreKeyStore.loadSignedPreKey(signedPreKeyId);

    return PreKeyBundle(
      registrationId,
      deviceId,
      preKey.id,
      preKey.getKeyPair().publicKey,
      signedPreKey.id,
      signedPreKey.getKeyPair().publicKey,
      signedPreKey.signature,
      identityKeyPair.getPublicKey(),
    );
  }

  /// Establishes a new session with a remote party via X3DH, given a
  /// prekey bundle fetched from the directory server.
  Future<void> establishSessionFromDirectory({
    required SignalProtocolAddress remoteAddress,
    required DirectoryUserBundle remoteBundle,
  }) async {
    final bundle =
        const DirectorySignalAdapter().toPreKeyBundle(remoteBundle);

    await establishSession(
      remoteAddress,
      bundle,
    );
  }

  /// Builds the public Signal prekey bundle that may be
  /// published to the Directory server.
  ///
  /// Private identity/prekey material never leaves the local stores.
  Future<Map<String, dynamic>> buildLocalDirectoryBundle({required String nickname}) async {
    const serializer = SignalBundleSerializer();

    return serializer.buildBundle(
      nickname: nickname,
      identityStore: identityStore,
      preKeyStore: preKeyStore,
      signedPreKeyStore: signedPreKeyStore,
      deviceId: 1,
    );
  }

  Future<void> ensureMinimumPreKeys({int minimum = 20}) =>
      preKeyStore.ensureMinimumPreKeys(minimum: minimum);

  Future<void> establishSession(
    SignalProtocolAddress remoteAddress,
    PreKeyBundle bundle,
  ) async {
    final builder = SessionBuilder(
      sessionStore,
      preKeyStore,
      signedPreKeyStore,
      identityStore,
      remoteAddress,
    );
    await _withSessionLock(remoteAddress, () async {
      await builder.processPreKeyBundle(bundle);
    });
  }

  // Serialize first-use lookup and encryption together. Multiple ICE
  // candidates may arrive before the first offer has finished sending.
  Future<CiphertextMessage> encryptControl(
    SignalProtocolAddress address,
    Uint8List signed,
    Future<DirectoryUserBundle> Function() lookup,
  ) => _withSessionLock(address, () async {
    if (!await sessionStore.containsSession(address)) {
      final remote = await lookup();
      if (remote.nickname.trim().toLowerCase() != address.getName() ||
          remote.deviceId != address.getDeviceId()) {
        throw const FormatException('Directory address mismatch');
      }
      final bundle = const DirectorySignalAdapter().toPreKeyBundle(remote);
      await SessionBuilder(sessionStore, preKeyStore, signedPreKeyStore,
          identityStore, address).processPreKeyBundle(bundle);
    }
    return SessionCipher(sessionStore, preKeyStore, signedPreKeyStore,
        identityStore, address).encrypt(signed);
  });

  Future<CiphertextMessage> encryptForSend(
    SignalProtocolAddress recipient,
    Uint8List plaintext,
  ) async {
    return _withSessionLock(recipient, () async {
      final cipher = SessionCipher(
        sessionStore,
        preKeyStore,
        signedPreKeyStore,
        identityStore,
        recipient,
      );

      // libsignal internally advances the Double Ratchet chain and selects
      // the configured AEAD (AES-256-GCM) for the derived message key.
      return cipher.encrypt(plaintext);
    });
  }

  Future<Uint8List> decryptReceived(
    SignalProtocolAddress sender,
    CiphertextMessage ciphertext,
  ) async {
    return _withSessionLock(sender, () async {
      final cipher = SessionCipher(
        sessionStore,
        preKeyStore,
        signedPreKeyStore,
        identityStore,
        sender,
      );

      if (ciphertext is PreKeySignalMessage) {
        // Check availability before libsignal starts parallel key loads.
        // Invalid identifiers must surface as an awaited delivery failure.
        if (!await signedPreKeyStore.containsSignedPreKey(
            ciphertext.getSignedPreKeyId())) {
          throw const FormatException('Unknown local signed prekey');
        }
        // First message from this sender — establishes the session inline
        // via X3DH if one doesn't already exist.
        return cipher.decrypt(ciphertext);
      } else if (ciphertext is SignalMessage) {
        return cipher.decryptFromSignal(ciphertext);
      }

      throw ArgumentError(
        'Unsupported ciphertext message type: ${ciphertext.runtimeType}',
      );
    });
  }

  Future<bool> hasSession(SignalProtocolAddress address) =>
      sessionStore.containsSession(address);

  Future<void> deleteSession(SignalProtocolAddress address) async {
    await _withSessionLock(address, () async {
      await sessionStore.deleteSession(address);
    });
  }
}
