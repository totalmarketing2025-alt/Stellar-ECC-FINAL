import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/call_coordinator.dart';
import 'package:stellar_ecc/core/calls/call_compatibility.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/call_media_state.dart';
import 'package:stellar_ecc/core/calls/call_service.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

class _Bridge extends Fake implements CallPlatformBridge {
  final accepted = Completer<bool>();
  Completer<bool>? permission;
  int permissions = 0;
  int rings = 0;
  @override
  Future<int?> presentVerifiedCall({
    required String callId, required String remoteNickname,
    required String kind, required String chatId, required int sentAt,
  }) async => null;
  @override
  Future<bool> setCallActive(String callId) => accepted.future;
  @override
  Future<bool> isExternalCallActive() async => false;
  @override
  Future<bool> requestCallPermissions({required bool video}) {
    permissions++;
    return permission?.future ?? Future.value(true);
  }
  @override
  Future<void> requestFullScreenCallAccess() async {}
  @override
  Future<void> startOutgoingRingback(String callId) async { rings++; }
  @override
  Future<void> stopCallRingtone(String callId) async {}
}

class _AudioTrack extends Fake implements MediaStreamTrack {
  @override
  bool enabled = true;
}

class _Capture extends Fake implements MediaStream {
  final audio = _AudioTrack();

  @override
  List<MediaStreamTrack> getAudioTracks() => [audio];
}

class _Service extends Fake implements CallService {
  CallMicrophone? input;
  @override
  String? callId;
  @override
  bool localVideoEnabled = false;
  final cameraChanges = <bool>[];
  int groupPreparations = 0;

  @override
  Future<void> setVideoEnabled(String remoteNickname, bool enabled) async {
    cameraChanges.add(enabled);
    localVideoEnabled = enabled;
  }

  @override
  Future<CallGroupMedia?> prepareGroupUpgradeMedia({
    required String remoteNickname,
    required bool video,
  }) async {
    groupPreparations++;
    return CallGroupMedia(audioStream: _Capture());
  }

  int starts = 0;
  int restarts = 0;
  int ends = 0;
  bool failEnd = false;
  Completer<void>? delayedRestart;
  @override
  Future<void> endForRemote(String remoteNickname) async {
    ends++;
    if (failEnd) throw StateError('native call already closed');
  }
  int rejections = 0;
  (String, String?, String?, CallKind?)? rejectedOffer;
  @override
  Future<void> reject(String remoteNickname, {
    String? callId,
    String? chatId,
    CallKind? kind,
  }) async {
    rejections++;
    rejectedOffer = (remoteNickname, callId, chatId, kind);
  }
  int answers = 0;
  @override
  void Function(RTCPeerConnectionState state)? onConnectionStateChanged;
  @override
  void Function(bool enabled)? onRemoteVideoChanged;
  @override
  Future<void> start({
    required String remoteNickname,
    required CallDirection direction,
    required CallMicrophone microphone,
    required bool video,
    String? callId,
    String? chatId,
  }) async {
    this.callId = callId;
    input = microphone;
    starts++;
  }

  @override
  Future<void> handleSignal({
    required String remoteNickname,
    required Map<String, dynamic> signal,
  }) async {
    if (signal['type'] == 'answer') answers++;
    if (signal['type'] == 'ice-candidate') throw StateError('stale path');
  }

  @override
  Future<void> startIceRestart({required String remoteNickname}) async {
    restarts++;
    await delayedRestart?.future;
  }

  @override
  Future<void> end({String? expectedCallId, bool preserveMedia = false}) async {}
}

void main() {
  const incoming = CallSession(
    callId: 'one',
    chatId: 'direct_recipient',
    remoteNickname: 'Caller',
    kind: CallKind.voice,
    state: CallState.ringing,
  );
  late CallCoordinator calls;
  late CallSignalRouter router;
  late _Bridge bridge;
  late _Service service;
  late CheckCallPeers checkPeers;

  Future<void> deliver(CallSession session, String type) async {
    router.dispatch(session: session, type: type, payload: {'type': type, 'sentAt': DateTime.now().millisecondsSinceEpoch});
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    router = CallSignalRouter();
    bridge = _Bridge();
    service = _Service();
    checkPeers = (peers) async {};
    calls = CallCoordinator(
      checkCallPeers: (peers) => checkPeers(peers),
      signalRouter: router,
      callService: service,
      platformBridge: bridge,
      resolveDirectChat: (peer) async => 'saved_$peer',
    )..start();
  });

  tearDown(() async {
    await calls.dispose();
    await router.dispose();
  });

  CallPlatformAction tap(String action, {String remote = 'Caller'}) =>
      CallPlatformAction(
        action: action,
        callId: incoming.callId,
        remoteNickname: remote,
        kind: 'voice',
        chatId: incoming.chatId,
      );

  test('notification Answer before offer opens exactly one authenticated session', () async {
    final events = <CallState>[];
    final sub = calls.sessionStream.listen((session) {
      if (session != null) events.add(session.state);
    });
    await calls.handlePlatformAction(tap('answer'));
    expect(service.starts, 0);
    await deliver(incoming, 'offer');
    expect(calls.incomingOffer?.session.callId, incoming.callId);
    expect(service.starts, 0);
    bridge.accepted.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(events.where((state) => state == CallState.answering), hasLength(1));
    expect(service.starts, 1);
    await sub.cancel();
  });

  test('notification Decline before offer rejects without opening media', () async {
    await calls.handlePlatformAction(tap('reject'));
    await deliver(incoming, 'offer');
    expect(service.rejections, 1);
    expect(service.starts, 0);
    expect(calls.activeSession, isNull);
  });

  test('a different caller cannot consume a queued notification answer', () async {
    bridge.accepted.complete(true);
    await calls.handlePlatformAction(tap('answer', remote: 'unrelated'));
    await deliver(incoming, 'offer');
    expect(service.starts, 0);
    expect(calls.activeSession?.state, CallState.ringing);
  });

  test('local chat follows the caller and preserves the signed wire ID', () async {
    expect(incoming.localChatId, 'direct_caller');
    await deliver(incoming, 'offer');
    final session = calls.activeSession!.copyWith(state: CallState.connected);
    expect(session.localChatId, 'saved_caller');
    expect(session.chatId, 'direct_recipient');
  });

  test('wrong chat or call kind cannot terminate a ringing call', () async {
    await deliver(incoming, 'offer');
    for (final wrong in [
      const CallSession(
        callId: 'one', chatId: 'direct_caller', remoteNickname: 'Caller',
        kind: CallKind.voice, state: CallState.ringing,
      ),
      const CallSession(
        callId: 'one', chatId: 'direct_recipient', remoteNickname: 'Caller',
        kind: CallKind.video, state: CallState.ringing,
      ),
    ]) {
      await deliver(wrong, 'end');
      expect(calls.activeSession?.state, CallState.ringing);
    }
  });

  test('hangup during native answer cannot resurrect media', () async {
    await deliver(incoming, 'offer');
    final answer = calls.answerIncomingCall();
    await deliver(incoming, 'end');
    bridge.accepted.complete(true);
    await answer;
    expect(service.starts, 0);
    expect(calls.activeSession, isNull);
  });

  for (final video in [false, true]) {
    test('unsupported peer never starts media, history or ringing (video=$video)', () async {
      checkPeers = (peers) async {
        expect(peers, ['caller']);
        throw CallSetupIssue.update;
      };
      await expectLater(calls.startOutgoing(remoteNickname: 'caller',
          chatId: 'direct_caller', video: video), throwsA(CallSetupIssue.update));
      expect(calls.activeSession, isNull);
      expect(bridge.permissions, 0);
      expect(bridge.rings, 0);
      expect(service.starts, 0);
    });
  }

  for (final kind in CallKind.values) {
    test('early mute survives setup and screen restoration for ${kind.name}', () async {
      final wait = Completer<void>();
      checkPeers = (_) => wait.future;
      final mic = calls.microphoneFor('direct_caller', kind);
      final start = calls.startOutgoing(
        remoteNickname: 'caller',
        chatId: 'direct_caller',
        video: kind == CallKind.video,
        microphone: mic,
      );

      // The UI can be tapped even while peer checks are pending.
      mic.setMuted(true);
      wait.complete();
      await start;
      final capture = _Capture();
      service.input!.attach(capture);
      expect(capture.audio.enabled, isFalse);

      final restored = calls.microphoneFor('direct_caller', kind);
      expect(restored.muted, isTrue);
      restored.setMuted(false);
      expect(capture.audio.enabled, isTrue);
      restored.setMuted(true);
      expect(capture.audio.enabled, isFalse);
      service.input!.detach();
      await calls.endActiveCall();
      final next = calls.microphoneFor('direct_caller', kind);
      expect(next.muted, isFalse);
      // The detached controller cannot re-enable a transferred audio track.
      restored.setMuted(false);
      expect(capture.audio.enabled, isFalse);
    });
  }

  test('incoming mute uses the latest choice while capture is delayed', () async {
    await deliver(incoming, 'offer');
    bridge.accepted.complete(true);
    await calls.answerIncomingCall();
    final mic = calls.microphoneFor('saved_caller', CallKind.voice);
    mic.setMuted(true);
    mic.setMuted(false);
    final capture = _Capture();
    service.input!.attach(capture);
    expect(capture.audio.enabled, isTrue);
    mic.setMuted(true);
    expect(capture.audio.enabled, isFalse);
    calls.microphoneFor('unrelated', CallKind.voice).setMuted(false);
    expect(capture.audio.enabled, isFalse);
  });

  test('dismissal while checking a contact cannot start a late call', () async {
    final wait = Completer<void>();
    checkPeers = (_) => wait.future;
    var requested = true;
    final start = calls.startOutgoing(remoteNickname: 'caller',
        chatId: 'direct_caller', video: true, stillRequested: () => requested);
    requested = false;
    wait.complete();
    await start;
    expect(bridge.permissions, 0);
    expect(bridge.rings, 0);
    expect(calls.activeSession, isNull);
    expect(service.starts, 0);
  });

  test('duplicate answer, stale screen and remote retry preserve call', () async {
    await calls.startOutgoing(
      remoteNickname: 'caller',
      chatId: 'direct_caller',
      video: false,
    );
    final session = calls.activeSession!;
    await deliver(session, 'answer');
    await deliver(session, 'answer');
    expect(service.answers, 1);
    service.onConnectionStateChanged!(
      RTCPeerConnectionState.RTCPeerConnectionStateConnected,
    );
    await deliver(session, 'ice-candidate');
    await deliver(const CallSession(
      callId: 'previous',
      chatId: 'direct_caller',
      remoteNickname: 'caller',
      kind: CallKind.voice,
      state: CallState.connected,
    ), 'end');
    await calls.endActiveCall(expectedCallId: 'previous');
    await deliver(session, 'ice-restart-request');
    expect(service.restarts, 1);
    expect(calls.activeSession?.state, CallState.connected);
    expect(calls.activeSession?.callId, session.callId);
  });

  Future<void> connect() async {
    await calls.startOutgoing(remoteNickname: 'caller', chatId: 'direct_caller', video: false);
    service.onConnectionStateChanged!(
      RTCPeerConnectionState.RTCPeerConnectionStateConnected,
    );
  }

  for (final kind in [CallKind.voice, CallKind.video]) {
    test('denied ${kind.name} permission rejects only the accepted offer', () async {
      final offer = CallSession(
        callId: incoming.callId,
        chatId: incoming.chatId,
        remoteNickname: incoming.remoteNickname,
        kind: kind,
        state: CallState.ringing,
      );
      await deliver(offer, 'offer');
      bridge.accepted.complete(true);
      bridge.permission = Completer<bool>()..complete(false);
      await calls.answerIncomingCall();
      expect(service.starts, 0);
      expect(service.rejections, 1);
      expect(service.rejectedOffer,
          (offer.remoteNickname, offer.callId, offer.chatId, kind));
      expect(calls.activeSession, isNull);
      expect(calls.incomingOffer, isNull);
    });
  }

  test('late permission denial cannot reject a replacement call', () async {
    await deliver(incoming, 'offer');
    bridge.accepted.complete(true);
    final prompt = bridge.permission = Completer<bool>();
    final answering = calls.answerIncomingCall();
    await Future<void>.delayed(Duration.zero);
    expect(calls.activeSession?.state, CallState.answering);
    await deliver(incoming, 'end');
    bridge.permission = null;
    await connect();
    prompt.complete(false);
    await answering;
    expect(service.rejections, 0);
    expect(calls.activeSession?.state, CallState.connected);
  });

  for (final group in [false, true]) {
    test('late camera grant cannot access a redial (group=$group)', () async {
      await connect();
      final previous = calls.activeSession!.callId;
      final prompt = bridge.permission = Completer<bool>();
      final change = group
          ? calls.prepareMediaForGroupUpgrade(video: true)
          : calls.setVideoEnabled(true);
      await Future<void>.delayed(Duration.zero);
      expect(bridge.permissions, 2);
      await calls.endActiveCall();
      bridge.permission = null;
      await connect();
      expect(calls.activeSession!.callId, isNot(previous));
      prompt.complete(true);
      await change;
      expect(service.cameraChanges, isEmpty);
      expect(service.groupPreparations, 0);
      expect(calls.activeSession?.localVideoEnabled, isFalse);
    });
  }

  test('turning camera off supersedes an earlier permission request', () async {
    await connect();
    final prompt = bridge.permission = Completer<bool>();
    final enable = calls.setVideoEnabled(true);
    await calls.setVideoEnabled(false);
    prompt.complete(true);
    await enable;
    expect(service.cameraChanges, [false]);
    expect(calls.activeSession?.localVideoEnabled, isFalse);
  });

  void disconnect() => service.onConnectionStateChanged!(
    RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
  );

  testWidgets('repeated disconnections share three attempts and one deadline', (tester) async {
    await connect();
    disconnect();
    await tester.pump(Duration.zero);
    expect(service.restarts, 1);
    for (var i = 0; i < 29; i++) {
      disconnect();
      await tester.pump(const Duration(seconds: 1));
    }
    expect(service.restarts, 3);
    expect(calls.activeSession?.state, CallState.reconnecting);
    await tester.pump(const Duration(seconds: 1));
    expect(calls.activeSession, isNull);
    expect(service.ends, 1);
  });

  testWidgets('late restart from an earlier outage cannot schedule extra retries', (tester) async {
    await connect();
    final first = Completer<void>();
    service.delayedRestart = first;
    disconnect();
    await tester.pump(Duration.zero);
    service.onConnectionStateChanged!(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
    service.delayedRestart = null;
    disconnect();
    await tester.pump(Duration.zero);
    first.complete();
    await tester.pump(Duration.zero);
    await tester.pump(const Duration(seconds: 9));
    expect(service.restarts, 3);
    service.onConnectionStateChanged!(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
    await tester.pump(const Duration(seconds: 35));
    expect(calls.activeSession?.state, CallState.connected);
    expect(service.ends, 0);
    await calls.endActiveCall();
  });

  testWidgets('native cleanup failure does not prevent the next call', (tester) async {
    await connect();
    service.failEnd = true;
    await calls.endActiveCall();
    expect(calls.activeSession, isNull);
    service.failEnd = false;
    await connect();
    expect(service.starts, 2);
    await calls.endActiveCall();
  });
}
