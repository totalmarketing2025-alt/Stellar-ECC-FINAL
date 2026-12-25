import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/session_manager.dart';
import '../network/directory_client.dart';
import '../network/relay_client.dart';
import 'package:flutter/services.dart';

/// FCM carries a generic wake and an opaque SHA-256 envelope digest used
/// only to deduplicate the Android notification. Sender, chat, message text,
/// ciphertext, and the delivery token are never sent through FCM.
class PushHandler {
  PushHandler({
    required this.relayClient,
    required this.messaging,
    required this.directoryClient,
    required this.sessionManager,
    required this.getLocalNickname,
  });

  final RelayClient relayClient;
  final FirebaseMessaging messaging;
  final DirectoryClient directoryClient;
  final SessionManager sessionManager;
  final Future<String?> Function() getLocalNickname;

  String? _lastRegisteredToken;
  Future<void> _registrationQueue = Future<void>.value();

  Future<void> _enqueueTokenRegistration(String token) {
    final operation = _registrationQueue.then((_) async {
      if (token == _lastRegisteredToken) {
        return;
      }

      await _registerTokenWithRetry(token);
      _lastRegisteredToken = token;
    });

    _registrationQueue = operation.catchError((_) {});
    return operation;
  }

  Future<void> initialize() async {
    // Android asks for notification permission after the first unlock, where
    // the value of notifications is clear. Keep plugin-managed permission
    // handling for iOS.
    if (!Platform.isAndroid) {
      await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: false,
      );
    }

    unawaited(_registerCurrentTokenWithRetry().catchError((error, stackTrace) {
      print('FCM token registration failed after retries: $error');
    }));

    if (Platform.isAndroid) {
      const channel = MethodChannel('ecc.stellar.app/push_foreground');
      channel.setMethodCallHandler((call) async {
        if (call.method != 'wakeRelay') throw MissingPluginException();
        await _handleWakeSafely();
        return relayClient.isConnected;
      });
      return;
    }

    messaging.onTokenRefresh.listen(
      (token) => unawaited(_enqueueTokenRegistration(token).catchError(
        (error, stackTrace) {
          print('FCM refreshed token registration failed after retries: $error');
        },
      )),
    );

    FirebaseMessaging.onMessage.listen(
      (_) => unawaited(_handleWakeSafely()),
    );
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      unawaited(_handleWakeSafely());
    });

    final initialMessage = await messaging.getInitialMessage();
    if (initialMessage != null) {
      await _handleWakeSafely();
    }
  }

  Future<void> registerTokenOnce() async {
    final token = await messaging.getToken();
    if (token == null || token.isEmpty) throw StateError('No push token');
    await _registerToken(token);
  }

  Future<void> registerCurrentToken() async {
    await _registerCurrentTokenWithRetry();
  }

  Future<void> _registerCurrentTokenWithRetry() async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        final token = await messaging.getToken();

        if (token != null && token.isNotEmpty) {
          await _enqueueTokenRegistration(token);
          // Never log the FCM token itself.
          print('FCM-11: push token registered with Directory');
          return;
        } else {
          lastError = StateError('Firebase returned no push token');
          lastStack = StackTrace.current;
        }
      } catch (error, stack) {
        lastError = error;
        lastStack = stack;

        if (attempt == 4) {
          break;
        }

        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }

    if (lastError != null && lastStack != null) {
      Error.throwWithStackTrace(lastError, lastStack);
    }
  }

  Future<void> _registerTokenWithRetry(String token) async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await _registerToken(token);
        return;
      } catch (error, stack) {
        lastError = error;
        lastStack = stack;

        if (attempt == 4) {
          break;
        }

        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }

    if (lastError != null && lastStack != null) {
      Error.throwWithStackTrace(lastError, lastStack);
    }
  }

  Future<void> _registerToken(String token) async {
    final nicknameRaw = await getLocalNickname();
    final nickname = nicknameRaw?.trim();

    if (nickname == null || nickname.isEmpty) {
      throw const DirectoryException(
        'Local nickname is not available for push registration',
        0,
      );
    }

    final platform = Platform.isAndroid
        ? 'android'
        : Platform.isIOS
        ? 'ios'
        : 'unknown';

    if (platform == 'unknown') {
      throw const DirectoryException(
        'Unsupported platform for push registration',
        0,
      );
    }

    final bundle = await sessionManager.buildLocalDirectoryBundle();

    final registrationId = bundle['registrationId'];
    final deviceId = bundle['deviceId'];

    if (registrationId is! int || deviceId is! int) {
      throw const FormatException(
        'Invalid local Signal bundle identity fields',
      );
    }

    final identityKeyPair = await sessionManager.identityStore
        .getIdentityKeyPair();

    final challenge = await directoryClient.getPushChallenge(
      nickname: nickname,
      deviceId: deviceId,
      registrationId: registrationId,
    );

    final message = DirectoryClient.buildPushAuthMessage(
      nickname: nickname,
      deviceId: deviceId,
      registrationId: registrationId,
      platform: platform,
      token: token,
      challenge: challenge,
    );

    final signature = Curve.calculateSignature(
      identityKeyPair.getPrivateKey(),
      Uint8List.fromList(utf8.encode(message)),
    );

    await directoryClient.registerPushToken(
      nickname: nickname,
      token: token,
      platform: platform,
      challenge: challenge,
      signature: base64Encode(signature),
    );
  }

  Future<void> _handleWake() async {
    final nickname = await getLocalNickname();
    if (nickname == null || nickname.trim().isEmpty) {
      return;
    }

    if (!relayClient.isConnected) {
      await relayClient.connect(peer: nickname);
    }
  }

  Future<void> _handleWakeSafely() async {
    try {
      await _handleWake();
    } catch (error) {
      print('FCM wake handling failed; relay reconnect will retry: $error');
    }
  }
}
