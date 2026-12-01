import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/session_manager.dart';
import '../network/directory_client.dart';
import '../network/relay_client.dart';
import 'ios_voip_token_bridge.dart';
import 'stellar_local_notifications.dart';

/// FCM is used only as a generic wake signal.
/// No sender, chat, message text, ciphertext, or delivery token is sent
/// through FCM.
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
  String? _lastRegisteredVoipToken;
  Future<void> _registrationQueue = Future<void>.value();

  Future<void> _enqueueTokenRegistration(String token, {bool force = false}) {
    final operation = _registrationQueue.then((_) async {
      final voip = Platform.isIOS ? await IosVoipRegistration.current() : null;
      if (!force && token == _lastRegisteredToken &&
          voip?.token == _lastRegisteredVoipToken) {
        return;
      }

      await _registerTokenWithRetry(token, voip: voip);
      _lastRegisteredToken = token;
      _lastRegisteredVoipToken = voip?.token;
    });

    _registrationQueue = operation.catchError((_) {});
    return operation;
  }

  Future<void> initialize() async {
    // Android notification permission is requested together with the
    // other startup permissions by MainActivity. Keep this request for iOS.
    if (!Platform.isAndroid) {
      await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
    }

    if (Platform.isIOS) {
      try {
        await StellarLocalNotifications.instance.initialize();
      } catch (error) {
        // Push-token registration and relay sync must still start if local
        // notification setup is unavailable on this device.
        print('IOS_LOCAL_NOTIFICATION_SETUP_FAILED: $error');
      }
    }

    unawaited(_registerCurrentTokenWithRetry());
    if (Platform.isIOS) {
      IosVoipRegistration.listen(() {
        unawaited(_registerCurrentTokenWithRetry(force: true));
      });
    }

    messaging.onTokenRefresh.listen(
      (token) => unawaited(_enqueueTokenRegistration(token)),
    );

    FirebaseMessaging.onMessage.listen((_) {
      unawaited(_handleWake());
      if (Platform.isIOS) unawaited(_showIOSMessageNotification());
    });
    FirebaseMessaging.onMessageOpenedApp.listen((_) {
      unawaited(_handleWake());
      if (Platform.isIOS) {
        StellarLocalNotifications.instance.notifyInboxOpened();
      }
    });

    final initialMessage = await messaging.getInitialMessage();
    if (initialMessage != null) {
      await _handleWake();
      if (Platform.isIOS) {
        StellarLocalNotifications.instance.notifyInboxOpened();
      }
    }
  }

  Future<void> registerCurrentToken() async {
    await _registerCurrentTokenWithRetry();
  }

  Future<void> _registerCurrentTokenWithRetry({bool force = false}) async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        final token = await messaging.getToken();

        if (token != null && token.isNotEmpty) {
          await _enqueueTokenRegistration(token, force: force);
          // Never log the FCM token itself.
          print('FCM-11: push token registered with Directory');
        } else {
          print('FCM-11: Firebase returned no push token');
        }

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

  Future<void> _registerTokenWithRetry(
    String token, {
    IosVoipRegistration? voip,
  }) async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await _registerToken(token, voip: voip);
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

  Future<void> _registerToken(
    String token, {
    IosVoipRegistration? voip,
  }) async {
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
      voipToken: voip?.token,
      voipEnvironment: voip?.environment,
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
      voipToken: voip?.token,
      voipEnvironment: voip?.environment,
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

  Future<void> _showIOSMessageNotification() async {
    try {
      await StellarLocalNotifications.instance.showNewMessage();
    } catch (_) {
      // Notification permission is optional. Message sync continues even
      // when the user or iOS has disabled alerts.
    }
  }
}
