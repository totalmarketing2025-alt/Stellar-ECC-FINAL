import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final service = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarFirebaseMessagingService.kt',
  ).readAsStringSync();
  final runner = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarPushBackgroundRunner.kt',
  ).readAsStringSync();
  final helper = File(
    'android/app/src/main/kotlin/ecc/stellar/app/'
    'StellarMessageNotifications.kt',
  ).readAsStringSync();

  final backgroundHandler = File(
    'lib/core/network/push_background_handler.dart',
  ).readAsStringSync();

  test('FCM wakes sync without posting a duplicate local message alert', () {
    expect(service, contains('scheduleBackgroundMessageSync()'));
    expect(service, isNot(contains('StellarMessageNotifications.show(')));
    expect(service, isNot(contains('showGenericMessageNotification')));
    expect(helper, contains('Local message notification suppressed'));
    expect(helper, contains('return false;'));
    expect(helper, isNot(contains('manager.notify(')));
    expect(helper, isNot(contains('.setGroupSummary(true)')));
    expect(helper, contains('POST_NOTIFICATIONS'));
  });

  test('background message sync does not post local system notifications', () {
    expect(backgroundHandler, contains('envelope.deliveryToken'));
    expect(backgroundHandler, isNot(contains("'showMessageNotification'")));
    expect(runner, isNot(contains('StellarMessageNotifications.show(context, messageKey)')));
  });

  test('call push stays on separate call notification path', () {
    expect(service, contains('if (data["type"] == "call")'));
    expect(service, contains('handleIncomingCall(data)'));
    expect(service, contains('StellarIncomingCallNotification.show('));
  });
}
