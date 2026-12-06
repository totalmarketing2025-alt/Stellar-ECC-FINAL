import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'pin_hash.dart';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Wraps flutter_secure_storage, which on Android is backed by the
/// AndroidKeystore-encrypted EncryptedSharedPreferences and on iOS by the
/// Keychain (optionally Secure-Enclave-gated via the accessibility flag
/// below). Only small, high-value secrets go here (identity key material,
/// the database encryption key) — never bulk message content.
class PlatformKeyStore {
  PlatformKeyStore()
      : _storage = const FlutterSecureStorage(
          aOptions: AndroidOptions(
            encryptedSharedPreferences: true,
          ),
          iOptions: IOSOptions(
            accessibility: KeychainAccessibility.first_unlock_this_device,
            synchronizable: false, // never sync identity keys via iCloud Keychain
          ),
        );

  final FlutterSecureStorage _storage;
  final Random _secureRandom = Random.secure();

  static const _dbKeyAlias = 'stellar_ecc.db_master_key';

  static const _pinRecordAlias = 'stellar_ecc.app_pin_record';
  static const _pinHashAlias = 'stellar_ecc.app_pin_hash';
  static const _pinSaltAlias = 'stellar_ecc.app_pin_salt';
  static const _pinFailedAttemptsAlias = 'stellar_ecc.pin_failed_attempts';
  static const accountDeletionWipeMarkerKey =
      'stellar_ecc.account_deletion_wipe_pending';

  // Stores the user's Wanted Mode wipe preference separately from key material.
  static const wantedModeWipeEnabledKey =
      'stellar_ecc.wanted_mode_wipe_enabled';

  Future<bool> readWantedModeWipeEnabled() async {
    return await _storage.read(key: wantedModeWipeEnabledKey) == 'true';
  }

  Future<void> writeWantedModeWipeEnabled(bool enabled) async {
    await _storage.write(
      key: wantedModeWipeEnabledKey,
      value: enabled ? 'true' : 'false',
    );
  }


  Future<bool> hasPin() async {
    final current = await _storage.read(key: _pinRecordAlias);
    final legacy = await _storage.read(key: _pinHashAlias);
    return current != null || legacy != null;
  }

  Future<void> setPin(String pin) async {
    final salt = _generateRandomKey(16);
    final hash = await derivePinVerifier(pin, salt);
    final record = jsonEncode({
      'version': 1,
      'kdf': 'pbkdf2-hmac-sha256',
      'iterations': pinKdfIterations,
      'salt': base64Encode(salt),
      'hash': base64Encode(hash),
    });

    // Commit the verifier as one value before removing legacy fields.
    await _storage.write(key: _pinRecordAlias, value: record);
    await _storage.delete(key: _pinHashAlias);
    await _storage.delete(key: _pinSaltAlias);
  }

  Future<int> getPinFailedAttempts() async {
    final raw = await _storage.read(key: _pinFailedAttemptsAlias);
    return int.tryParse(raw ?? '0') ?? 0;
  }

  Future<int> incrementPinFailedAttempts() async {
    final attempts = await getPinFailedAttempts() + 1;
    await _storage.write(
      key: _pinFailedAttemptsAlias,
      value: attempts.toString(),
    );
    return attempts;
  }

  Future<void> resetPinFailedAttempts() async {
    await _storage.delete(key: _pinFailedAttemptsAlias);
  }

  Future<bool> verifyPin(String pin) async {
    final recordRaw = await _storage.read(key: _pinRecordAlias);
    if (recordRaw != null) {
      try {
        final record = jsonDecode(recordRaw) as Map<String, dynamic>;
        if (record['version'] != 1 ||
            record['kdf'] != 'pbkdf2-hmac-sha256') return false;
        final iterations = record['iterations'];
        if (iterations is! int || iterations < 1 || iterations > pinKdfIterations) {
          return false;
        }
        final salt = base64Decode(record['salt'] as String);
        final expected = base64Decode(record['hash'] as String);
        final actual = await derivePinVerifier(
          pin, salt, iterations: iterations,
        );
        return _constantTimeEquals(actual, expected);
      } catch (_) {
        return false;
      }
    }

    // Verify existing installations and upgrade their legacy fast hash only
    // after the entered PIN has been confirmed.
    final saltRaw = await _storage.read(key: _pinSaltAlias);
    final hashRaw = await _storage.read(key: _pinHashAlias);
    if (saltRaw == null || hashRaw == null) return false;
    try {
      final salt = base64Decode(saltRaw);
      final expected = base64Decode(hashRaw);
      final actual = sha256.convert([...salt, ...utf8.encode(pin)]).bytes;
      if (!_constantTimeEquals(actual, expected)) return false;
      await setPin(pin);
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _constantTimeEquals(List<int> actual, List<int> expected) {
    if (actual.length != expected.length) return false;
    var difference = 0;
    for (var i = 0; i < actual.length; i++) {
      difference |= actual[i] ^ expected[i];
    }
    return difference == 0;
  }


  Future<Uint8List> getOrCreateDatabaseKey() async {
    final existing = await _storage.read(key: _dbKeyAlias);
    if (existing != null) {
      return base64Decode(existing);
    }
    final key = _generateRandomKey(32); // 256-bit key for SQLCipher
    await _storage.write(key: _dbKeyAlias, value: base64Encode(key));
    return key;
  }

  Future<void> writeSecret(String key, Uint8List value) =>
      _storage.write(key: key, value: base64Encode(value));

  Future<void> writeSecretText(String key, String value) =>
      _storage.write(key: key, value: value);

  Future<Uint8List?> readSecret(String key) async {
    final raw = await _storage.read(key: key);
    return raw == null ? null : base64Decode(raw);
  }

  Future<void> deleteSecret(String key) => _storage.delete(key: key);

  /// Remove only application-owned ephemeral secrets whose paired expiry
  /// marker has elapsed. Used for Story media keys; unrelated keys are kept.
  Future<void> deleteExpiredSecrets({
    required String keyPrefix,
    required String expiryPrefix,
    required int nowMs,
  }) async {
    final entries = await _storage.readAll();
    for (final entry in entries.entries) {
      if (!entry.key.startsWith(expiryPrefix)) continue;
      final expiry = int.tryParse(entry.value);
      if (expiry == null || expiry <= nowMs) {
        final id = entry.key.substring(expiryPrefix.length);
        await _storage.delete(key: entry.key);
        await _storage.delete(key: '$keyPrefix$id');
      }
    }
  }

  /// Full wipe — used by the "Reset Identity" flow and account deletion.

  /// Clears application secrets but preserves the key for the open DB.
  Future<void> wipeAllExceptDatabaseKey() async {
    final entries = await _storage.readAll();
    for (final key in entries.keys) {
      if (key != _dbKeyAlias) {
        await _storage.delete(key: key);
      }
    }
  }

  Future<void> wipeAll() => _storage.deleteAll();

  Future<bool> hasPendingAccountDeletionWipe() async =>
      await _storage.read(key: accountDeletionWipeMarkerKey) == '1';

  Future<void> markAccountDeletionWipePending() =>
      _storage.write(key: accountDeletionWipeMarkerKey, value: '1');

  Future<void> wipeAllExceptAccountDeletionMarker() async {
    final entries = await _storage.readAll();
    for (final key in entries.keys) {
      if (key != accountDeletionWipeMarkerKey) {
        await _storage.delete(key: key);
      }
    }
  }

  Future<void> clearAccountDeletionWipeMarker() =>
      _storage.delete(key: accountDeletionWipeMarkerKey);

  /// Used after local rows and media have been cleared. The deletion marker
  /// remains available until all other secrets have been removed.
  Future<void> wipeAllExceptDatabaseKeyAndAccountDeletionMarker() async {
    final entries = await _storage.readAll();
    for (final key in entries.keys) {
      if (key != _dbKeyAlias && key != accountDeletionWipeMarkerKey) {
        await _storage.delete(key: key);
      }
    }
  }

  Uint8List _generateRandomKey(int length) {
    final bytes = Uint8List(length);
    for (var i = 0; i < length; i++) {
      bytes[i] = _secureRandom.nextInt(256);
    }
    return bytes;
  }
}
