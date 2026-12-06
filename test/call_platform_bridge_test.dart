import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('ecc.stellar.app/calls');
  const proximityChannel = MethodChannel('ecc.stellar.app/proximity');
  final invocations = <MethodCall>[];
  final proximityInvocations = <MethodCall>[];
  var externalActive = false;

  setUp(() {
    invocations.clear();
    proximityInvocations.clear();
    externalActive = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      invocations.add(call);
      if (call.method == 'startOutgoingCallForeground') return true;
      if (call.method == 'stopOutgoingCallForeground') return true;
      if (call.method == 'isExternalCallActive') return externalActive;
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(proximityChannel, (call) async {
      proximityInvocations.add(call);
      return true;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(proximityChannel, null);
  });

  test('queries Android for an active external call', () async {
    final bridge = CallPlatformBridge();
    externalActive = true;
    expect(await bridge.isExternalCallActive(), isTrue);
    expect(
      invocations.any((call) => call.method == 'isExternalCallActive'),
      isTrue,
    );
    await bridge.dispose();
  });

  test('enables Android proximity screen-off for earpiece call audio', () async {
    final bridge = CallPlatformBridge();

    expect(await bridge.setCallProximityEnabled(true), isTrue);
    expect(proximityInvocations.single.method, 'setEnabled');
    expect(proximityInvocations.single.arguments, {'enabled': true});

    await bridge.setCallProximityEnabled(false);
    expect(proximityInvocations.last.arguments, {'enabled': false});
    await bridge.dispose();
  });

  test('proximity bridge safely handles platforms without Android support',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(proximityChannel, null);
    final bridge = CallPlatformBridge();

    expect(await bridge.setCallProximityEnabled(true), isFalse);
    await bridge.dispose();
  });

  test('defaults external-call query to false when unsupported', () async {
    final bridge = CallPlatformBridge();
    expect(await bridge.isExternalCallActive(), isFalse);
    await bridge.dispose();
  });

  test('starts outgoing foreground service with call media kind', () async {
    final bridge = CallPlatformBridge();

    final started = await bridge.startOutgoingCallForeground(
      callId: 'call-123',
      remoteNickname: 'alice',
      kind: 'video',
    );

    expect(started, isTrue);
    final request = invocations.singleWhere(
      (call) => call.method == 'startOutgoingCallForeground',
    );
    expect(request.arguments, {
      'callId': 'call-123',
      'remoteNickname': 'alice',
      'kind': 'video',
    });

    await bridge.dispose();
  });

  test('stops only the requested call foreground service', () async {
    final bridge = CallPlatformBridge();

    final stopped = await bridge.stopOutgoingCallForeground('call-123');

    expect(stopped, isTrue);
    final request = invocations.singleWhere(
      (call) => call.method == 'stopOutgoingCallForeground',
    );
    expect(request.arguments, {'callId': 'call-123'});

    await bridge.dispose();
  });

  test('does not dispatch foreground actions with an empty call ID', () async {
    final bridge = CallPlatformBridge();

    expect(
      await bridge.startOutgoingCallForeground(
        callId: '',
        remoteNickname: 'alice',
        kind: 'voice',
      ),
      isFalse,
    );
    expect(await bridge.stopOutgoingCallForeground(''), isFalse);
    expect(
      invocations.where(
        (call) => call.method == 'startOutgoingCallForeground' ||
            call.method == 'stopOutgoingCallForeground',
      ),
      isEmpty,
    );

    await bridge.dispose();
  });
}
