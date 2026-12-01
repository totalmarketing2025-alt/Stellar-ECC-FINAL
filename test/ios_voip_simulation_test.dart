import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/ios_voip_token_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const calls = MethodChannel('ecc.stellar.app/calls');
  const voip = MethodChannel('ecc.stellar.app/ios_voip');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(calls, null);
    messenger.setMockMethodCallHandler(voip, null);
  });

  test('simulates native PushKit token handoff and binds deployment environment',
      () async {
    messenger.setMockMethodCallHandler(voip, (call) async {
      expect(call.method, 'getVoipToken');
      return {
        'token': List<String>.filled(32, 'ab').join(),
        'environment': 'development',
      };
    });

    final registration = await IosVoipRegistration.current();
    expect(registration?.token, List<String>.filled(32, 'ab').join());
    expect(registration?.environment, 'development');

    final message = DirectoryClient.buildPushAuthMessage(
      nickname: 'alice',
      deviceId: 4,
      registrationId: 9,
      platform: 'ios',
      token: 'fcm-device-token',
      challenge: 'fresh-challenge',
      voipToken: registration!.token,
      voipEnvironment: registration.environment,
    );
    final signedFields = jsonDecode(message) as List<dynamic>;
    expect(signedFields.sublist(7), [registration.token, 'development']);
  });

  test('simulates an OS answer action arriving before the call offer', () async {
    messenger.setMockMethodCallHandler(calls, (call) async {
      if (call.method == 'setCallActionHandlerReady') return null;
      return true;
    });
    final bridge = CallPlatformBridge();
    final actionFuture = bridge.actions.first;
    await Future<void>.delayed(Duration.zero);

    final action = const MethodCall('incomingCallAction', {
      'action': 'answer',
      'callId': 'incoming-call-1',
      'remoteNickname': 'bob',
      'kind': 'video',
      'chatId': 'direct_bob',
    });
    final data = const StandardMethodCodec().encodeMethodCall(action);
    await messenger.handlePlatformMessage(calls.name, data, (_) {});

    final received = await actionFuture;
    expect(received.action, 'answer');
    expect(received.callId, 'incoming-call-1');
    expect(received.remoteNickname, 'bob');
    expect(received.kind, 'video');
    expect(received.chatId, 'direct_bob');
    await bridge.dispose();
  });
}
