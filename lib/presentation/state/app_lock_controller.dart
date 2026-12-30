import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

import 'app_providers.dart';
import 'security_providers.dart';

class AppLockController {
  AppLockController(this.ref, {LocalAuthentication? localAuth})
      : _localAuth = localAuth ?? LocalAuthentication();

  final Ref ref;
  final LocalAuthentication _localAuth;
  bool get usesWindowsHello => Platform.isWindows;

  static const _storageKey = 'stellar.biometric_lock_enabled';
  static const _pinRequiredOnOpenStorageKey =
      'stellar.pin_required_on_open';

  Future<bool> isPinRequiredOnOpen() async {
    final value = await ref
        .read(platformKeyStoreProvider)
        .readSecret(_pinRequiredOnOpenStorageKey);

    // Existing installs retain the old behavior unless the user opts out.
    return value == null || value.isEmpty || value.first != 0;
  }

  Future<void> loadPinRequirementState() async {
    final required = await isPinRequiredOnOpen();
    ref.read(pinRequiredOnOpenProvider.notifier).state = required;
  }

  Future<void> setPinRequiredOnOpen(bool required) async {
    final keyStore = ref.read(platformKeyStoreProvider);
    if (required && !await keyStore.hasPin()) {
      throw StateError('Set an app PIN before requiring it on launch.');
    }

    await keyStore.writeSecret(
      _pinRequiredOnOpenStorageKey,
      Uint8List.fromList([required ? 1 : 0]),
    );
    ref.read(pinRequiredOnOpenProvider.notifier).state = required;
  }

  Future<bool> isBiometricLockEnabled() async {
    final value =
        await ref.read(platformKeyStoreProvider).readSecret(_storageKey);

    return value != null && value.isNotEmpty && value.first == 1;
  }

  Future<void> loadEnabledState() async {
    final enabled = await isBiometricLockEnabled();
    ref.read(biometricLockEnabledProvider.notifier).state = enabled;
  }

  Future<bool> enableBiometricLock() async {
    try {
      final supported = await _localAuth.isDeviceSupported();

      if (!supported) {
        return false;
      }

      final authenticated = await _localAuth.authenticate(
        localizedReason: 'Confirm biometric lock for Stellar ECC',
        options: AuthenticationOptions(
          // Windows Hello can require a PIN or password as a device
          // credential, so allow the platform's configured authentication.
          biometricOnly: !usesWindowsHello,
          stickyAuth: true,
        ),
      );

      if (!authenticated) {
        return false;
      }

      await ref.read(platformKeyStoreProvider).writeSecret(
        _storageKey,
        Uint8List.fromList([1]),
      );

      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> disableBiometricLock() async {
    await ref.read(platformKeyStoreProvider).deleteSecret(_storageKey);
  }

  Future<bool> authenticate() async {
    try {
      final enabled = await isBiometricLockEnabled();

      if (!enabled) {
        // A stale Windows Hello retry must never count as authentication.
        if (usesWindowsHello) {
          lock();
          return false;
        }
        ref.read(isUnlockedProvider.notifier).state = true;
        return true;
      }

      final authenticated = await _localAuth.authenticate(
        localizedReason: 'Unlock Stellar ECC',
        options: AuthenticationOptions(
          biometricOnly: !usesWindowsHello,
          stickyAuth: true,
        ),
      );

      ref.read(isUnlockedProvider.notifier).state = authenticated;

      return authenticated;
    } catch (_) {
      ref.read(isUnlockedProvider.notifier).state = false;
      return false;
    }
  }

  void lock() {
    ref.read(isUnlockedProvider.notifier).state = false;
  }
}

final appLockControllerProvider = Provider<AppLockController>(
  (ref) => AppLockController(ref),
);
