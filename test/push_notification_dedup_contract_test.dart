import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final service = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarFirebaseMessagingService.kt',
  ).readAsStringSync();
  final helper = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarMessageNotifications.kt',
  ).readAsStringSync();

  final backgroundHandler = File(
    'lib/core/network/push_background_handler.dart',
  ).readAsStringSync();
  final backgroundRunner = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarPushBackgroundRunner.kt',
  ).readAsStringSync();
  final relayListener = File(
    'lib/presentation/state/relay_listener.dart',
  ).readAsStringSync();

  test('FCM wakes sync and recovers when its offline wake queue overflows', () {
    expect(service, contains('scheduleBackgroundMessageSync()'));
    expect(service, contains('StellarMessageNotifications.showRecoverySummary('));
    expect(service, isNot(contains('showGenericMessageNotification')));
    expect(service, contains('override fun onDeletedMessages()'));
    expect(service, contains('Pending FCM wakes were discarded'));
    expect(helper, contains('manager.notify(tag, 0, notification)'));
    expect(helper, contains('stableId(messageKey)'));
  });

  test('message notification is a single item without a duplicate group card', () {
    expect(helper, contains('one private message notification per verified envelope'));
    expect(helper, contains('manager.notify(tag, 0, notification)'));
    expect(helper, contains('manager.cancel(LEGACY_SUMMARY_TAG, LEGACY_SUMMARY_ID)'));
    expect(helper, isNot(contains('.setGroup(')));
    expect(helper, isNot(contains('.setGroupSummary(true)')));
    expect(helper, isNot(contains('updateSummary(')));
  });

  test('background sync updates the FCM alert with the envelope digest', () {
    expect(backgroundHandler, contains('receiveDecryptedEnvelope'));
    expect(backgroundHandler, contains('markEnvelopeProcessed'));
    expect(backgroundHandler, contains("'showMessageNotification'"));
    expect(backgroundHandler, contains('messageNotificationKey(bytes)'));
    expect(backgroundRunner, contains('"showMessageNotification"'));
    expect(
      backgroundRunner,
      contains('StellarMessageNotifications.show(context, messageKey)'),
    );
  });

  test('foreground notifications use the same envelope digest after decrypt', () {
    expect(relayListener, contains('_notifyAndroidIncomingMessage(bytes)'));
    expect(relayListener, contains('messageNotificationKey(envelopeBytes)'));
    expect(relayListener, contains('OpenedMessageNotificationWakes.consume'));
    expect(relayListener, contains("'showMessageNotification'"));
    expect(
      relayListener.indexOf('receiveDecryptedEnvelope'),
      lessThan(relayListener.lastIndexOf('_notifyAndroidIncomingMessage(')),
    );
  });

  test('call push stays on separate call notification path', () {
    expect(service, contains('if (data["type"] == "call")'));
    expect(service, contains('handleIncomingCall(data)'));
    expect(service, contains('StellarIncomingCallNotification.show('));
  });
}
