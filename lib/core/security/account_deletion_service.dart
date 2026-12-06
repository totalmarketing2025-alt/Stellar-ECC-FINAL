import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:uuid/uuid.dart';

import '../crypto/signal_stores.dart';
import '../network/directory_client.dart';

class AccountDeletionWebCode {
  const AccountDeletionWebCode({
    required this.requestId,
    required this.code,
    required this.expiresAt,
  });

  final String requestId;
  final String code;
  final DateTime expiresAt;
}

/// Authenticates account deletion with the existing Signal identity.
/// Private key material never leaves the device; the website flow stores only
/// a salted digest of its short-lived, one-time code.
class AccountDeletionService {
  AccountDeletionService({
    required DirectoryClient directoryClient,
    required StellarIdentityKeyStore identityKeyStore,
  })  : _directoryClient = directoryClient,
        _identityKeyStore = identityKeyStore;

  static const int _deviceId = 1;
  static const int _codeSpace = 100000000;

  final DirectoryClient _directoryClient;
  final StellarIdentityKeyStore _identityKeyStore;
  final Random _random = Random.secure();

  Future<String> getStatus(String nickname) async {
    final identity = await _identityKeyStore.getIdentityKeyPair();
    final registrationId = await _identityKeyStore.getLocalRegistrationId();
    final publicKey = base64Encode(identity.getPublicKey().serialize());
    final challengeResponse = await _directoryClient.getAccountDeletionChallenge(
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      action: 'status',
      identityPublicKey: publicKey,
    );
    final challenge = challengeResponse['challenge'] as String;
    final message = DirectoryClient.buildAccountDeletionAuthMessage(
      action: 'status',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      challenge: challenge,
      requestId: '',
      value: '',
    );
    final signature = base64Encode(Curve.calculateSignature(
      identity.getPrivateKey(),
      Uint8List.fromList(utf8.encode(message)),
    ));
    final result = await _directoryClient.submitAccountDeletionProof(
      action: 'status',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      identityPublicKey: publicKey,
      challenge: challenge,
      requestId: '',
      value: '',
      signature: signature,
    );
    final status = result['status'];
    if (!['active', 'pending', 'deleted'].contains(status)) {
      throw const FormatException('Invalid account-deletion status');
    }
    return status as String;
  }

  Future<void> deleteAccount(String nickname) async {
    final identity = await _identityKeyStore.getIdentityKeyPair();
    final registrationId = await _identityKeyStore.getLocalRegistrationId();
    final publicKey = base64Encode(identity.getPublicKey().serialize());
    final requestId = const Uuid().v4();
    final challengeResponse = await _directoryClient.getAccountDeletionChallenge(
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      action: 'delete',
      identityPublicKey: publicKey,
    );
    final challenge = challengeResponse['challenge'] as String;
    final message = DirectoryClient.buildAccountDeletionAuthMessage(
      action: 'delete',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      challenge: challenge,
      requestId: requestId,
      value: '',
    );
    final signature = base64Encode(Curve.calculateSignature(
      identity.getPrivateKey(),
      Uint8List.fromList(utf8.encode(message)),
    ));
    final result = await _directoryClient.submitAccountDeletionProof(
      action: 'delete',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      identityPublicKey: publicKey,
      challenge: challenge,
      requestId: requestId,
      value: '',
      signature: signature,
    );
    if (result['status'] != 'completed') {
      throw const FormatException('The server did not confirm account deletion');
    }
  }

  Future<AccountDeletionWebCode> createWebsiteCode(String nickname) async {
    final identity = await _identityKeyStore.getIdentityKeyPair();
    final registrationId = await _identityKeyStore.getLocalRegistrationId();
    final publicKey = base64Encode(identity.getPublicKey().serialize());
    final requestId = const Uuid().v4();
    final code = _random.nextInt(_codeSpace).toString().padLeft(8, '0');
    final challengeResponse = await _directoryClient.getAccountDeletionChallenge(
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      action: 'web-code',
      identityPublicKey: publicKey,
    );
    final salt = challengeResponse['salt'] as String;
    final codeHash = sha256.convert(utf8.encode('$salt:$requestId:$code')).toString();
    final challenge = challengeResponse['challenge'] as String;
    final message = DirectoryClient.buildAccountDeletionAuthMessage(
      action: 'web-code',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      challenge: challenge,
      requestId: requestId,
      value: codeHash,
    );
    final signature = base64Encode(Curve.calculateSignature(
      identity.getPrivateKey(),
      Uint8List.fromList(utf8.encode(message)),
    ));
    final result = await _directoryClient.submitAccountDeletionProof(
      action: 'web-code',
      nickname: nickname,
      deviceId: _deviceId,
      registrationId: registrationId,
      identityPublicKey: publicKey,
      challenge: challenge,
      requestId: requestId,
      value: codeHash,
      signature: signature,
    );
    final expiresAt = result['expiresAt'];
    if (result['status'] != 'code-issued' || expiresAt is! int) {
      throw const FormatException('The server did not issue a website code');
    }
    return AccountDeletionWebCode(
      requestId: requestId,
      code: code,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAt),
    );
  }
}
