import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Regression contract for Android heads-up call notification actions.
///
/// These checks do not replace device-level background and lock-screen tests.
/// They prevent accidentally reverting to BroadcastReceiver -> startActivity,
/// which Android may block while another application is in the foreground.
void main() {
  final notification = File(
    'android/app/src/main/kotlin/ecc/stellar/app/calls/'
    'StellarIncomingCallNotification.kt',
  ).readAsStringSync();
  final activity = File(
    'android/app/src/main/kotlin/ecc/stellar/app/calls/'
    'StellarIncomingCallActivity.kt',
  ).readAsStringSync();

  test('notification actions use user-initiated Activity PendingIntents', () {
    expect(notification, contains('val answerPending = PendingIntent.getActivity('));
    expect(notification, contains('val rejectPending = PendingIntent.getActivity('));
    expect(notification, isNot(contains('PendingIntent.getBroadcast(')));
    expect(notification, contains('StellarIncomingCallActivity::class.java'));
  });

  test('tapping the notification body opens the incoming screen without answering', () {
    expect(notification, contains('val contentPending = PendingIntent.getActivity('));
    expect(notification, contains('id(callId) + 3'));
    expect(notification, contains('Intent(fullScreen)'));
    expect(notification, contains('.setContentIntent(contentPending)'));
    expect(notification, contains('action = StellarIncomingCallActivity.ACTION_INCOMING'));
    expect(notification, contains('PendingIntent.FLAG_IMMUTABLE'));

    final incomingStart = activity.indexOf('ACTION_INCOMING -> {');
    final incomingEnd = activity.indexOf('else -> finish()', incomingStart);
    expect(incomingStart, greaterThanOrEqualTo(0));
    expect(incomingEnd, greaterThan(incomingStart));
    final incomingBranch = activity.substring(incomingStart, incomingEnd);
    expect(incomingBranch, contains('showIncomingCall(callId, remote, kind, chatId)'));
    expect(incomingBranch, isNot(contains('forwardAction(')));
  });

  test('Android CallStyle owns the two buttons on API 31+', () {
    expect(notification, contains('if (Build.VERSION.SDK_INT < 31) {'));
    expect(notification, contains('Notification.CallStyle.forIncomingCall('));
    expect(notification, contains('context.getString(R.string.notification_reject), rejectPending'));
    expect(notification, contains('context.getString(R.string.notification_answer), answerPending'));
  });

  test('PIN unlock restores matching live call before chats', () {
    final pin = File('lib/presentation/screens/onboarding/pin_unlock_screen.dart')
        .readAsStringSync();
    final app = File('lib/app/app.dart').readAsStringSync();
    expect(pin, contains('pendingIncomingCallNavigationProvider'));
    expect(pin, contains("offer?.session.callId == pendingCallId"));
    expect(pin, contains("session.state == CallState.ringing"));
    expect(pin, contains('?incoming=1'));
    expect(app, contains("action.action == 'open_incoming_call'"));
    expect(app, contains('if (!mounted || !ref.read(isUnlockedProvider)) return;'));
  });

  test('locked call route checks authenticated offer before PIN setup', () {
    final router = File('lib/app/router.dart').readAsStringSync();
    final callGuard = router.indexOf(
      "if (path.startsWith('/call/') &&",
    );
    final pinSetupGuard = router.indexOf(
      'if (ref.read(pinSetupRequiredProvider))',
    );
    expect(callGuard, greaterThanOrEqualTo(0));
    expect(pinSetupGuard, greaterThan(callGuard));
    expect(router, contains("offer?.session.callId == session.callId"));
    expect(router, contains("state.uri.queryParameters['incoming'] == '1'"));
  });

  test('incoming-call Activity hides system bars and reapplies immersive mode', () {
    expect(activity, contains('WindowInsets.Type.statusBars()'));
    expect(activity, contains('WindowInsets.Type.navigationBars()'));
    expect(activity, contains('BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE'));
    expect(activity, contains('SYSTEM_UI_FLAG_IMMERSIVE_STICKY'));
    expect(activity, contains('override fun onResume()'));
    expect(activity, contains('override fun onWindowFocusChanged(hasFocus: Boolean)'));
  });

  test('all Android call routes hide bars and restore them on exit', () {
    final helper = File('lib/core/calls/call_system_ui.dart').readAsStringSync();
    expect(helper, contains('SystemUiMode.immersiveSticky'));
    expect(helper, contains('SystemUiMode.manual'));
    expect(helper, contains('SystemUiOverlay.values'));
    for (final path in [
      'lib/presentation/screens/calls/voice_call_screen.dart',
      'lib/presentation/screens/calls/video_call_screen.dart',
      'lib/presentation/screens/calls/group_call_screen.dart',
    ]) {
      final screen = File(path).readAsStringSync();
      expect(screen, contains('CallSystemUi.enter()'));
      expect(screen, contains('CallSystemUi.leave()'));
    }
  });

  test('remote call end closes only the matching incoming Activity', () {
    final manager = File(
      'android/app/src/main/kotlin/ecc/stellar/app/calls/StellarCallManager.kt',
    ).readAsStringSync();
    expect(activity, contains('ACTION_CALL_ENDED'));
    expect(activity, contains('endedCallId == displayedIncomingCallId'));
    expect(manager, contains('setPackage(context.packageName)'));
    expect(manager, contains('putExtra(EXTRA_CALL_ID, callId)'));
  });

  test('Answer and reject buttons forward their explicit call actions', () {
    expect(activity, contains('forwardAction("answer", callId, remote, kind, chatId)'));
    expect(activity, contains('forwardAction("reject", callId, remote, kind, chatId)'));
    expect(activity, contains('forwardAction(action, callId, remote, kind, chatId)'));
    expect(activity, isNot(contains('StellarCallManager.setCallEnded(this, callId)')));
    expect(activity, contains('callId.isBlank() || remote.isBlank()'));
  });

  test('full screen, body and buttons reuse the incoming activity', () {
    expect(notification, contains('addFlags(StellarIncomingCallActivity.LAUNCH_FLAGS)'));
    expect(notification, contains('Intent(fullScreen).setAction(StellarIncomingCallActivity.ACTION_ANSWER)'));
    expect(notification, contains('Intent(fullScreen).setAction(StellarIncomingCallActivity.ACTION_REJECT)'));
    expect(activity, contains('override fun onNewIntent'));
    expect(activity, contains('Intent.FLAG_ACTIVITY_NEW_TASK'));
    expect(activity, contains('Intent.FLAG_ACTIVITY_SINGLE_TOP'));
    expect(activity, contains('Intent(this, ecc.stellar.app.MainActivity::class.java)'));
  });

  test('an accepted answer opens the authenticated session even after cold start', () {
    final app = File('lib/app/app.dart').readAsStringSync();
    final router = File('lib/app/router.dart').readAsStringSync();
    expect(app, contains('_showAnsweredCall(coordinator, session)'));
    expect(app, contains('event.state != CallState.answering'));
    expect(app, contains('session.callId != event.callId'));
    expect(router, contains('final offer = coordinator.incomingOffer;'));
    expect(app, contains('offer?.session.callId != session.callId'));
  });
}
