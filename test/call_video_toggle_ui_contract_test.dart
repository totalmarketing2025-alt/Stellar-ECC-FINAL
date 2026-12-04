import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final voiceScreen =
      File('lib/presentation/screens/calls/voice_call_screen.dart')
          .readAsStringSync();
  final videoScreen =
      File('lib/presentation/screens/calls/video_call_screen.dart')
          .readAsStringSync();
  final controlDock =
      File('lib/presentation/widgets/call_control_dock.dart')
          .readAsStringSync();

  test('voice and video call screens keep the camera toggle visible', () {
    expect(voiceScreen, contains('showCameraControls: true'));
    expect(videoScreen, contains('showCameraControls: true'));
    expect(voiceScreen, contains('onToggleCamera: _toggleVideo'));
    expect(videoScreen, contains('onToggleCamera: _toggleVideo'));
  });

  test('camera control stays disabled until connected and while switching', () {
    expect(
      voiceScreen,
      contains(
        'cameraBusy: _cameraSwitching || session?.state != CallState.connected',
      ),
    );
    expect(
      videoScreen,
      contains('_cameraSwitching ||\n                         _session?.state != CallState.connected'),
    );
  });

  test('camera action uses a compact camera icon and localized state tooltip', () {
    expect(controlDock, contains('size: 44'));
    expect(controlDock, contains('Icons.videocam_off : Icons.videocam'));
    expect(controlDock, contains('l10n.turnVideoOn : l10n.turnVideoOff'));
  });

  test('local preview only appears for a connected call with camera enabled', () {
    expect(videoScreen, contains(
      'bool get _showLocalPreview =>\n'
      '      _session?.state == CallState.connected &&\n'
      '      _session?.localVideoEnabled == true;',
    ));
    expect(videoScreen, contains('if (_showLocalPreview) Positioned('));
  });

  test('call identity and status remain visible when local video is disabled', () {
    expect(videoScreen, contains('bool get _showCallHeader => _session != null;'));
    final headerStart = videoScreen.indexOf('if (_showCallHeader) Positioned(');
    final headerEnd = videoScreen.indexOf(
      'if (_showLocalPreview) Positioned(',
      headerStart,
    );
    expect(headerStart, greaterThanOrEqualTo(0));
    expect(headerEnd, greaterThan(headerStart));
    final header = videoScreen.substring(headerStart, headerEnd);
    expect(header, contains('_identity'));
    expect(header, contains('_stateLabel(_session?.state, l10n)'));
    expect(header, contains('_formatElapsed()'));
    expect(header, isNot(contains('localVideoEnabled')));
  });
}
