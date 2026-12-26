import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/windows/windows_notifications.dart';
import 'package:stellar_ecc/core/windows/windows_call_timing.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';
import 'package:stellar_ecc/domain/models/group_call_room.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('ecc.stellar.app/windows_window');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const callId = '11223344556677889900aabbccddeeff';
  const roomId = '0123456789abcdef0123456789abcdef';
  const session = CallSession(
    callId: callId,
    chatId: 'direct_local',
    kind: CallKind.video,
    state: CallState.ringing,
    remoteNickname: 'peer',
  );
  const group = GroupCallRoom(
    roomId: roomId,
    chatId: 'private_group',
    membersDigest: 'digest',
    members: ['peer', 'local'],
    inviter: 'peer',
    video: false,
    phase: GroupCallPhase.ringing,
    joined: {'peer'},
    connectionStates: {},
    remoteVideo: {},
    localVideo: false,
  );
  const incoming = (id: callId, video: true, group: false);
  const invitation = (id: roomId, video: false, group: true);

  CallSignal offer({String type = 'offer', int age = 0}) => CallSignal(
    session: session,
    type: type,
    payload: {'sentAt': DateTime.now().millisecondsSinceEpoch - age},
  );

  test('replayed invitations only ring for their remaining time', () {
    Duration left(int age) => incomingRingTimeout(
        100000 - age, nowMs: 100000, windows: true);
    expect(left(0), const Duration(seconds: 45));
    expect(left(43000), const Duration(seconds: 2));
    expect(left(45000), Duration.zero);
    expect(left(120000), Duration.zero);
    expect(left(-1000), const Duration(seconds: 45));
    expect(left(-45000), Duration.zero);
    expect(incomingRingTimeout(null, windows: true), Duration.zero);
    expect(incomingRingTimeout(null, windows: false), const Duration(seconds: 45));
  });

  test('only a live incoming offer rings, with priority over an invitation', () {
    expect(windowsIncomingCall(session: session, offer: offer(), room: group),
        incoming);
    for (final signal in [
      null,
      offer(type: 'answer'),
      offer(age: 46000),
      offer(age: -46000),
    ]) {
      expect(windowsIncomingCall(session: session, offer: signal, room: group),
          isNull);
    }
    const differentCaller = CallSession(
      callId: callId,
      chatId: 'direct_local',
      kind: CallKind.video,
      state: CallState.ringing,
      remoteNickname: 'someone_else',
    );
    expect(windowsIncomingCall(
      session: differentCaller, offer: offer(), room: null,
    ), isNull);
    for (final state in [CallState.answering, CallState.connected]) {
      expect(windowsIncomingCall(
        session: session.copyWith(state: state), offer: offer(), room: group,
      ), isNull);
    }
    expect(windowsIncomingCall(session: null, offer: null, room: group),
        invitation);
    expect(windowsIncomingCall(
      session: null,
      offer: null,
      room: group.copyWith(phase: GroupCallPhase.connecting),
    ), isNull);
  });

  final calls = <MethodCall>[];
  final actions = <String>[];
  final resumes = <bool>[];
  late WindowsNotifications desktop;
  setUp(() {
    calls.clear();
    actions.clear();
    resumes.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    desktop = WindowsNotifications()
      ..start(
        onResume: (power) async { resumes.add(power); },
        onCallAction: (action, call) async { actions.add('$action:${call.id}'); },
      );
  });
  tearDown(() {
    desktop.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<bool> send(String method, Map<String, Object> args) async {
    late bool accepted;
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, args)),
      (reply) => accepted = channel.codec.decodeEnvelope(reply!) as bool,
    );
    return accepted;
  }

  Future<bool> tap(String id, String action) =>
      send('callAction', {'callId': id, 'action': action});

  test('desktop messages include no conversation or sender information', () async {
    await WindowsNotifications.message();
    expect(calls.single.method, 'notifyMessage');
    final args = calls.single.arguments as Map;
    expect(args.keys, unorderedEquals(['title', 'body']));
    expect(args['title'], 'Stellar');
    expect(args['body'], isNotEmpty);
  });

  test('a disabled toast or a missing runner never fails a delivery', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'NOTIFICATIONS_DISABLED');
    });
    await WindowsNotifications.message();
    messenger.setMockMethodCallHandler(channel, null);
    await WindowsNotifications.message();
  });

  test('ignore stale, invalid and repeated actions and stop ringing once', () async {
    desktop.sync(incoming);
    desktop.sync(incoming);
    expect(calls.single.method, 'notifyCall');
    final args = calls.single.arguments as Map;
    expect(args.keys, unorderedEquals(['callId', 'title', 'body', 'answer', 'decline']));
    expect(args['callId'], callId);
    expect(await tap(roomId, 'answer'), isFalse);
    expect(await tap(callId, 'other'), isFalse);
    expect(await tap(callId, 'show'), isTrue);
    expect(await tap(callId, 'answer'), isTrue);
    expect(await tap(callId, 'reject'), isFalse);
    desktop.sync(null);
    expect(actions, ['show:$callId', 'answer:$callId']);
    expect(calls.map((call) => call.method), ['notifyCall', 'stopCall']);
  });

  test('replacing and then ending a call clears both notifications', () async {
    desktop.sync(invitation);
    desktop.sync(incoming);
    expect(await tap(roomId, 'answer'), isFalse);
    desktop.sync(null);
    expect(await tap(callId, 'answer'), isFalse);
    expect(actions, isEmpty);
    expect(calls.map((call) => call.method),
        ['notifyCall', 'stopCall', 'notifyCall', 'stopCall']);
    expect(calls[1].arguments, {'callId': roomId});
    expect(calls[3].arguments, {'callId': callId});
  });

  test('decline and wake are separate from an ordinary tray restore', () async {
    desktop.sync(invitation);
    expect(await tap(roomId, 'reject'), isTrue);
    expect(await tap(roomId, 'answer'), isFalse);
    expect(actions, ['reject:$roomId']);
    await send('resumeRelay', {'powerResume': false});
    await send('resumeRelay', {'powerResume': true});
    expect(resumes, [false, true]);
  });
}
