import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Displays privacy-preserving message alerts and reports taps to the app.
/// Message text, sender names, and conversation identifiers are never shown
/// in an operating-system notification.
class StellarLocalNotifications {
  StellarLocalNotifications._();

  static final StellarLocalNotifications instance =
      StellarLocalNotifications._();

  static const String _inboxPayload = 'open_inbox';
  static const int _messageNotificationId = 73001;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  final StreamController<void> _inboxTapController =
      StreamController<void>.broadcast();

  bool _initialized = false;
  bool _pendingInboxTap = false;

  Stream<void> get inboxTaps => _inboxTapController.stream;

  Future<void> initialize() async {
    if (_initialized) return;

    await _plugin.initialize(
      const InitializationSettings(
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      ),
      onDidReceiveNotificationResponse: (response) {
        if (response.payload == _inboxPayload) _openInbox();
      },
    );

    final launchDetails = await _plugin.getNotificationAppLaunchDetails();
    if (launchDetails?.didNotificationLaunchApp == true &&
        launchDetails?.notificationResponse?.payload == _inboxPayload) {
      _openInbox();
    }
    _initialized = true;
  }

  Future<void> showNewMessage() async {
    if (!_initialized) await initialize();
    final language = ui.PlatformDispatcher.instance.locale.languageCode;
    final body = switch (language) {
      'mk' => 'Имате нова порака.',
      'sq' => 'Keni një mesazh të ri.',
      'ru' => 'У вас новое сообщение.',
      _ => 'You have a new message.',
    };

    await _plugin.show(
      _messageNotificationId,
      'Stellar ECC',
      body,
      const NotificationDetails(
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: false,
          presentSound: true,
          threadIdentifier: 'stellar-messages',
        ),
      ),
      payload: _inboxPayload,
    );
  }

  void _openInbox() {
    if (!_inboxTapController.hasListener) {
      _pendingInboxTap = true;
      return;
    }
    _inboxTapController.add(null);
  }

  void notifyInboxOpened() => _openInbox();

  void flushPendingTap() {
    if (!_pendingInboxTap || !_inboxTapController.hasListener) return;
    _pendingInboxTap = false;
    _inboxTapController.add(null);
  }
}
