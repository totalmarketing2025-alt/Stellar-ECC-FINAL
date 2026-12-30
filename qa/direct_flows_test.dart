import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/call_coordinator.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/call_media_state.dart';
import 'package:stellar_ecc/core/calls/call_service.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

// Two production coordinators and signal routers. The transport boundary
// starts AFTER authentication. No real Android, microphone, SDP or NAT here.
class _Bridge extends Fake implements CallPlatformBridge {
  bool busy = false;
  bool permitted = true;
  Completer<bool>? pendingVideo;

  @override
  Future<int?> presentVerifiedCall({
    required String callId,
    required String remoteNickname,
    required String kind,
    required String chatId,
    required int sentAt,
  }) async => null;

  @override
  Future<bool> setCallActive(String callId) async => true;
  @override
  Future<bool> setCallEnded(String callId) async => true;
  @override
  Future<bool> isExternalCallActive() async => busy;
  @override
  Future<bool> requestCallPermissions({required bool video}) {
    if (video && pendingVideo != null) return pendingVideo!.future;
    return Future.value(permitted);
  }

  @override
  Future<void> startOutgoingRingback(String callId) async {}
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

class _Media extends Fake implements CallService {
  _Media(this.sender);
  final String sender;
  late _Phone peer;
  CallSession? wire;
  CallMicrophone? input;
  _Capture? capture;
  Completer<void>? delayCapture;
  final received = <String>[];
  final videoTargets = <String>[];
  int revision = 0;
  int restarts = 0;

  @override
  String? get callId => wire?.callId;
  @override
  bool localVideoEnabled = false;
  @override
  void Function(RTCPeerConnectionState state)? onConnectionStateChanged;
  @override
  void Function(bool enabled)? onRemoteVideoChanged;

  void send(String type, {CallSession? session, bool? video}) {
    peer.router.dispatch(
      session: session ?? wire!,
      type: type,
      payload: {
        'type': type,
        'sentAt': DateTime.now().millisecondsSinceEpoch,
        if (video != null) 'videoEnabled': video,
        if (video != null) 'mediaRevision': ++revision,
      },
    );
  }

  CallSession envelope(String id, String chat, CallKind kind) => CallSession(
    callId: id,
    chatId: chat,
    remoteNickname: sender,
    kind: kind,
    state: CallState.ringing,
  );

  @override
  Future<void> start({
    required String remoteNickname,
    required CallDirection direction,
    required CallMicrophone microphone,
    required bool video,
    String? callId,
    String? chatId,
  }) async {
    wire = envelope(callId!, chatId!, video ? CallKind.video : CallKind.voice);
    input = microphone;
    await delayCapture?.future;
    if (wire?.callId != callId) return;
    capture = _Capture();
    microphone.attach(capture!);
    localVideoEnabled = video;
    revision = 0;
    if (direction == CallDirection.outgoing) send('offer');
  }

  @override
  Future<void> handleSignal({
    required String remoteNickname,
    required Map<String, dynamic> signal,
  }) async {
    final type = signal['type'] as String;
    received.add(type);
    if (type == 'offer') send('answer');
    if (type == 'media-state') {
      onRemoteVideoChanged?.call(signal['videoEnabled'] as bool);
    }
  }

  @override
  Future<void> setVideoEnabled(String remoteNickname, bool enabled) async {
    videoTargets.add(callId!);
    localVideoEnabled = enabled;
    send('media-state', video: enabled);
  }

  @override
  Future<void> sendIceRestartRequest({required String remoteNickname}) async {
    send('ice-restart-request');
  }

  @override
  Future<void> startIceRestart({required String remoteNickname}) async {
    restarts++;
  }

  @override
  Future<void> reject(String remoteNickname, {
    String? callId,
    String? chatId,
    CallKind? kind,
  }) async {
    send('reject', session: envelope(callId!, chatId!, kind!));
  }

  @override
  Future<void> sendBusy({
    required String remoteNickname,
    required String callId,
    required String chatId,
    required CallKind kind,
  }) async {
    send('busy', session: envelope(callId, chatId, kind));
  }

  @override
  Future<void> endForRemote(String remoteNickname) async {
    send('end');
    await end();
  }

  @override
  Future<void> end({String? expectedCallId, bool preserveMedia = false}) async {
    if (expectedCallId != null && expectedCallId != callId) return;
    input?.detach();
    input = null;
    capture = null;
    wire = null;
    localVideoEnabled = false;
  }
}

class _Phone {
  _Phone(String name) : media = _Media(name) {
    calls = CallCoordinator(
      checkCallPeers: (_) async {},
      signalRouter: router,
      callService: media,
      platformBridge: bridge,
      resolveDirectChat: (peer) async => 'direct_$peer',
    )..start();
  }

  final router = CallSignalRouter();
  final bridge = _Bridge();
  final _Media media;
  late final CallCoordinator calls;
  CallSession get session => calls.activeSession!;

  void connect() {
    media.onConnectionStateChanged!(
      RTCPeerConnectionState.RTCPeerConnectionStateConnected,
    );
  }

  Future<void> dispose() async {
    await calls.dispose();
    await router.dispose();
  }
}

// Flush broadcast streams, futures and zero-delay retries; never wait for a
// wall-clock ring timeout. Callback results are checked on both phones.
Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  late _Phone a;
  late _Phone b;

  setUp(() {
    a = _Phone('alice');
    b = _Phone('bob');
    a.media.peer = b;
    b.media.peer = a;
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  Future<void> dial(bool video) async {
    await a.calls.startOutgoing(
      remoteNickname: 'bob',
      chatId: 'direct_bob',
      video: video,
    );
    await _flush();
  }

  Future<void> connectVoice() async {
    await dial(false);
    await b.calls.answerIncomingCall();
    await _flush();
    expect(a.session.state, CallState.connecting);
    expect(b.session.state, CallState.connecting);
    a.connect();
    b.connect();
  }

  void expectIdle() {
    for (final phone in [a, b]) {
      expect(phone.calls.activeSession, isNull);
      expect(phone.media.capture, isNull);
      expect(phone.media.callId, isNull);
    }
  }

  for (final kind in [CallKind.voice, CallKind.video]) {
    final video = kind == CallKind.video;
    test('two peers $kind: answer, early mute, camera, recover and hang up', () async {
      await dial(video);
      final id = a.session.callId;
      expect(a.session.state, CallState.ringing);
      expect(b.session.state, CallState.ringing);
      expect(b.session.callId, id);
      expect(b.session.localChatId, 'direct_alice');
      expect(b.media.capture, isNull);

      final gate = b.media.delayCapture = Completer<void>();
      final answering = b.calls.answerIncomingCall();
      await _flush();
      expect(b.session.state, CallState.answering);
      final mic = b.calls.microphoneFor('direct_alice', kind);
      expect(b.media.input, same(mic));
      mic.setMuted(true);
      mic.setMuted(false);
      mic.setMuted(true);
      a.media.send('ice-candidate');
      a.media.send('media-state', video: video);
      await _flush();
      expect(b.media.received, isEmpty);
      gate.complete();
      await answering;
      await _flush();
      expect(b.media.received, ['offer', 'ice-candidate', 'media-state']);
      expect(a.media.received, ['answer']);
      expect(b.media.capture!.audio.enabled, isFalse);
      expect(a.media.capture!.audio.enabled, isTrue);

      for (final phone in [a, b]) {
        expect(phone.session.state, CallState.connecting);
        phone.connect();
        expect(phone.session.state, CallState.connected);
        expect(phone.session.localVideoEnabled, video);
        expect(phone.session.remoteVideoEnabled, video);
      }

      if (video) await b.calls.toggleCamera(true);
      await _flush();
      expect(a.session.remoteVideoEnabled, isFalse);
      b.bridge.permitted = false;
      await expectLater(b.calls.setVideoEnabled(true), throwsStateError);
      expect(b.session.localVideoEnabled, isFalse);
      expect(b.session.state, CallState.connected);
      b.bridge.permitted = true;
      await b.calls.toggleCamera(false);
      await _flush();
      expect(a.session.remoteVideoEnabled, isTrue);
      expect(b.session.localVideoEnabled, isTrue);
      expect(b.session.kind, kind);
      expect(a.session.kind, kind);

      final joined = b.session.connectedAt;
      b.media.onConnectionStateChanged!(
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
      );
      await _flush();
      expect(b.session.state, CallState.reconnecting);
      expect(a.session.state, CallState.connected);
      expect(a.media.restarts, 1);
      b.connect();
      expect(b.session.connectedAt, joined);
      expect(b.session.callId, id);
      expect(b.session.localVideoEnabled, isTrue);
      expect(b.media.capture!.audio.enabled, isFalse);
      b.calls.microphoneFor('direct_alice', kind).setMuted(false);
      expect(b.media.capture!.audio.enabled, isTrue);

      await b.calls.endActiveCall();
      await _flush();
      expectIdle();
      a.connect();
      expectIdle();
    });
  }

  test('decline, redial and ignore the old termination during a new call', () async {
    await dial(true);
    final first = a.media.wire!;
    await b.calls.rejectIncomingCall();
    await _flush();
    expectIdle();
    expect(b.media.received, isEmpty);
    await connectVoice();
    expect(a.session.callId, isNot(first.callId));
    a.media.send('end', session: first);
    await _flush();
    expect(b.session.state, CallState.connected);
    await a.calls.endActiveCall();
    await _flush();
    expectIdle();
  });

  test('native busy declines before capture and next call can connect', () async {
    b.bridge.busy = true;
    await dial(true);
    expectIdle();
    b.bridge.busy = false;
    await connectVoice();
    expect(b.session.state, CallState.connected);
    await a.calls.endActiveCall();
    await _flush();
    expectIdle();
  });

  test('caller cancels while receiver is waiting for camera permission', () async {
    await dial(true);
    final permission = b.bridge.pendingVideo = Completer<bool>();
    final answer = b.calls.answerIncomingCall();
    await _flush();
    expect(b.session.state, CallState.answering);
    await a.calls.endActiveCall();
    await _flush();
    permission.complete(true);
    await answer;
    await _flush();
    expectIdle();
    expect(b.media.received, isEmpty);
  });

  test('late camera permission must never activate a replacement call', () async {
    await connectVoice();
    final first = b.session.callId;
    final permission = b.bridge.pendingVideo = Completer<bool>();
    final change = b.calls.setVideoEnabled(true);
    await _flush();
    expect(b.media.videoTargets, isEmpty);
    await a.calls.endActiveCall();
    await _flush();
    expectIdle();
    await connectVoice();
    expect(b.session.callId, isNot(first));
    permission.complete(true);
    try {
      await change;
    } on StateError {
      // Explicitly refusing a stale camera request is a safe result.
    }
    await _flush();
    expect(b.media.videoTargets, isEmpty,
        reason: 'Old camera request reached the replacement media session');
    expect(b.media.localVideoEnabled, isFalse);
    expect(a.session.remoteVideoEnabled, isFalse);
  }, tags: 'diagnostic');

  test('denied incoming video permission should stop ringing on caller', () async {
    await dial(true);
    b.bridge.permitted = false;
    await b.calls.answerIncomingCall();
    await _flush();
    expect(b.calls.activeSession, isNull);
    expect(b.media.capture, isNull);
    expect(a.calls.activeSession?.state, isNull,
        reason: 'Receiver closed locally but caller did not get a terminal signal');
    expectIdle();
  }, tags: 'diagnostic');
}

