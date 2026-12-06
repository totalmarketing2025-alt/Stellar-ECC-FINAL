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
    expect(helper, contains('.setGroupSummary(true)'));
    expect(helper, contains('stableId(messageKey)'));
  });

  test('background relay sync does not duplicate the FCM system notification', () {
    expect(backgroundHandler, contains('receiveDecryptedEnvelope'));
    expect(backgroundHandler, contains('markEnvelopeProcessed'));
    expect(backgroundHandler, isNot(contains("'showMessageNotification'")));
  });

  test('foreground notifications follow persisted, decrypted messages', () {
    expect(relayListener, contains('_notifyAndroidIncomingMessage('));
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
