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
  final pushHandler = File(
    'lib/core/network/push_handler.dart',
  ).readAsStringSync();
  final transportOutbox = File(
    'lib/core/network/outgoing_transport_outbox_service.dart',
  ).readAsStringSync();

  test('FCM wakes sync and recovers when its offline wake queue overflows', () {
    const handler = 'override fun onDeletedMessages()';
    expect(service, contains(handler));
    final recovery = service.split(handler).last.split('private fun ').first;
    expect(recovery, contains('scheduleBackgroundMessageSync()'));
    expect(recovery, contains('StellarMessageNotifications.showRecoverySummary('));
    expect(recovery, contains('debugEvent("FCM_SYNC_REQUESTED")'));
    expect(service, isNot(contains('showGenericMessageNotification')));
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

  test('background FCM is the sole visible message alert renderer', () {
    expect(service, contains('FCM owns the background alert'));
    expect(backgroundHandler, contains('receiveDecryptedEnvelope'));
    expect(backgroundHandler, contains('markEnvelopeProcessed'));
    expect(backgroundHandler, isNot(contains("'showMessageNotification'")));
    expect(backgroundHandler, isNot(contains('messageNotificationKey(bytes)')));
    expect(backgroundRunner, isNot(contains('"showMessageNotification"')));
    expect(
      backgroundRunner,
      isNot(contains('StellarMessageNotifications.show(context, messageKey)')),
    );
  });

  test('foreground notifications use the same envelope digest after decrypt', () {
    expect(relayListener, contains('_notifyAndroidIncomingMessage(bytes)'));
    expect(relayListener, contains('messageNotificationKey(envelopeBytes)'));
    final native = File(
      'android/app/src/main/kotlin/ecc/stellar/app/StellarNativePush.kt',
    ).readAsStringSync();
    expect(native, contains('policy.shouldPost(key, foreground === channel'));
    expect(native, contains('policy.remember('));
    expect(relayListener, contains("'showMessageNotification'"));
    expect(pushHandler, contains("'wakeRelay'"));
    expect(
      File('android/app/src/main/kotlin/ecc/stellar/app/MainActivity.kt').readAsStringSync(),
      contains('StellarNativePush.opened(intent.getStringExtra("wakeId"))'),
    );
    expect(
      relayListener.indexOf('receiveDecryptedEnvelope'),
      lessThan(relayListener.lastIndexOf('_notifyAndroidIncomingMessage(')),
    );
  });

  test('sidecar envelopes use silent receipt wakes', () {
    expect(transportOutbox, contains("transportType == 'control'"));
    expect(transportOutbox, contains("transportType == 'group_distribution'"));
    expect(transportOutbox, contains("wakeKind: 'receipt'"));
  });

  test('call push stays on separate call notification path', () {
    expect(service, contains('if (data["type"] == "call")'));
    final manager = File(
      'android/app/src/main/kotlin/ecc/stellar/app/calls/StellarCallManager.kt',
    ).readAsStringSync();
    expect(service, contains('StellarCallManager.present(this, wake, sentAt)'));
    expect(manager, contains('StellarIncomingCallNotification.show('));
    expect(manager, contains('BlockedCallers.contains('));
    expect(manager, contains('beginRing(context, id, budget)'));
  });
}
