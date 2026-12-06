import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  String read(String path) => File(path).readAsStringSync();

  test('app-level overlay restores direct and group call routes', () {
    final app = read('lib/app/app.dart');
    final overlay = read('lib/presentation/widgets/active_call_mini_overlay.dart');
    expect(app, contains('ActiveCallMiniOverlay(router: router)'));
    expect(overlay, contains("'/call/\${call.kind.name}/\$chatId'"));
    expect(overlay, contains("'/group/call/\$chatId?video=\${call.isVideo ? 1 : 0}'"));
    expect(overlay, contains("'/chat/\${Uri.encodeComponent(call.chatId)}'"));
  });

  test('direct and group call routes preserve media while minimized', () {
    for (final path in [
      'lib/presentation/screens/calls/voice_call_screen.dart',
      'lib/presentation/screens/calls/video_call_screen.dart',
    ]) {
      final source = read(path);
      expect(source, contains('minimizedCallProvider)?.callId != session.callId'));
      expect(source, contains('PopScope('));
      expect(source, contains('_minimizeCall()'));
    }
    final group = read('lib/presentation/screens/calls/group_call_screen.dart');
    expect(group, contains('minimizedCallProvider)?.callId !='));
    expect(group, contains('PopScope('));
    expect(group, contains('leaveRoom()'));
  });

  test('proximity is Android-only and released when the activity pauses', () {
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    final activity = read('android/app/src/main/kotlin/ecc/stellar/app/MainActivity.kt');
    final controller = read(
      'android/app/src/main/kotlin/ecc/stellar/app/calls/StellarCallProximityController.kt',
    );
    expect(manifest, contains('android.permission.WAKE_LOCK'));
    expect(activity, contains('ecc.stellar.app/proximity'));
    expect(activity, contains('callProximityController.onActivityPaused()'));
    expect(controller, contains('PROXIMITY_SCREEN_OFF_WAKE_LOCK'));
    expect(controller, contains('isWakeLockLevelSupported'));
    expect(controller, contains('isEarpieceRoute()'));
    expect(controller, contains('AudioDeviceCallback'));
  });
}
