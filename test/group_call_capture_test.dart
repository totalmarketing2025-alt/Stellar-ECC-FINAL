import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/call_compatibility.dart';
import 'package:stellar_ecc/core/calls/call_media_state.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/calls/group_call_coordinator.dart';
import 'package:stellar_ecc/core/calls/group_call_protocol.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

class _Roster extends Fake implements ChatDao {
  @override
  Future<Map<String, Object?>?> byId(String id) async => {'chat_type': 'group'};

  @override
  Future<List<Map<String, Object?>>> groupMembers(String groupId) async =>
      [for (final name in ['alice', 'bob', 'carol']) {'nickname': name}];
}

class _Trust extends Fake implements ContactTrust {
  @override
  ContactTrustSnapshot? read(String name, int deviceId) => null;
}

class _Db extends Fake implements StellarDatabase {
  @override
  final chatDao = _Roster();
  @override
  final contactTrust = _Trust();
}

class _Audio extends Fake implements MediaStreamTrack {
  @override
  bool enabled = true;
}

class _Stream extends Fake implements MediaStream {
  final audio = _Audio();
  bool disposed = false;

  @override
  List<MediaStreamTrack> getAudioTracks() => [audio];

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _Relay extends Fake implements RelayClient {}
class _Directory extends Fake implements DirectoryClient {}

// Stop after the actual coordinator installs capture, before TURN or networking.
class _AfterCapture implements Exception {}

class _Sessions extends Fake implements SessionManager {
  @override
  StellarIdentityKeyStore get identityStore => throw _AfterCapture();
}

class _Fixture {
  _Fixture({this.upgrade = false, this.holdTransfer = false}) {
    addTearDown(router.dispose);
    addTearDown(coordinator.dispose);
    coordinator.start();
  }

  final bool upgrade;
  final bool holdTransfer;
  final router = CallSignalRouter();
  final permissions = <bool>[];
  final captureStarted = Completer<Map<String, dynamic>>();
  final capture = Completer<MediaStream>();
  final borrowed = _Stream();
  late final direct = CallMicrophone()..attach(borrowed);
  late DirectCallMicrophone current = (callId: 'direct-1', microphone: direct);
  final transferStarted = Completer<void>();
  final resumeTransfer = Completer<void>();
  bool? borrowedVideo;

  late final coordinator = GroupCallCoordinator(
    checkCallPeers: (_) async {},
    readBlocked: () async => <String>{},
    db: _Db(),
    relay: _Relay(),
    directory: _Directory(),
    sessionManager: _Sessions(),
    signalRouter: router,
    localNickname: 'bob',
    hasDirectCall: () => upgrade,
    activeDirectPeer: () => upgrade ? 'alice' : null,
    activeDirectMicrophone: () => upgrade ? current : null,
    prepareDirectMedia: ({required video}) async {
      borrowedVideo = video;
      transferStarted.complete();
      if (holdTransfer) await resumeTransfer.future;
      return CallGroupMedia(audioStream: borrowed);
    },
    onDirectUpgradeComplete: (_) async => false,
    onGroupCallHistoryEvent: (_) async {},
    requestCallPermissions: ({required video}) async {
      permissions.add(video);
      return true;
    },
    captureMedia: (constraints) {
      captureStarted.complete(constraints);
      return capture.future;
    },
  );

  Future<void> invite() async {
    const id = '0123456789abcdef0123456789abcdef';
    final ringing = coordinator.roomStream.first;
    router.dispatch(
      session: const CallSession(
        callId: id,
        chatId: 'group',
        remoteNickname: 'alice',
        kind: CallKind.video,
        state: CallState.ringing,
      ),
      type: 'group-invite',
      payload: {
        'type': 'group-invite',
        'kind': 'video',
        'callId': id,
        'roomId': id,
        'membersDigest': GroupCallProtocol.membershipDigest(
            ['alice', 'bob', 'carol']),
        'sentAt': DateTime.now().millisecondsSinceEpoch,
        'signature': 'already-verified-by-the-router-caller',
      },
    );
    expect((await ringing.timeout(const Duration(seconds: 2)))!.isIncoming,
        isTrue);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('video invite receives video without requesting local camera', () async {
    final f = _Fixture();
    await f.invite();
    final done = expectLater(
        f.coordinator.acceptInvitation(), throwsA(isA<_AfterCapture>()));
    final constraints =
        await f.captureStarted.future.timeout(const Duration(seconds: 2));
    expect(f.coordinator.activeRoom!.video, isTrue);
    expect(f.coordinator.activeRoom!.localVideo, isFalse);
    expect(f.coordinator.canSwitchVideo, isFalse);
    await f.coordinator.setVideoEnabled(true);
    expect(f.permissions, [false]);
    expect(constraints, {'audio': true, 'video': false});
    await f.coordinator.toggleMute(true);
    expect(f.coordinator.muted, isTrue);
    final stream = _Stream();
    f.capture.complete(stream);
    await done;
    expect(stream.audio.enabled, isFalse);
    expect(stream.disposed, isTrue);
    expect(f.coordinator.muted, isFalse);
  });

  for (final muted in [true, false]) {
    test('outgoing video keeps last early mute choice ($muted)', () async {
      final f = _Fixture();
      final done = expectLater(
          f.coordinator.startOutgoing(chatId: 'group', video: true),
          throwsA(isA<_AfterCapture>()));
      final constraints =
          await f.captureStarted.future.timeout(const Duration(seconds: 2));
      expect(f.permissions, [true]);
      expect(constraints['video'], isA<Map>());
      expect(f.coordinator.activeRoom!.localVideo, isTrue);
      await f.coordinator.toggleMute(!muted);
      await f.coordinator.toggleMute(muted);
      final stream = _Stream();
      f.capture.complete(stream);
      await done;
      expect(stream.audio.enabled, !muted);
      expect(stream.disposed, isTrue);
    });
  }

  test('incoming upgrade keeps a muted direct track and asks for audio only',
      () async {
    final f = _Fixture(upgrade: true);
    f.borrowed.audio.enabled = false;
    await f.invite();
    await expectLater(
        f.coordinator.acceptInvitation(), throwsA(isA<_AfterCapture>()));
    expect(f.permissions, [false]);
    expect(f.borrowedVideo, isFalse);
    expect(f.captureStarted.isCompleted, isFalse);
    expect(f.borrowed.audio.enabled, isFalse);
    expect(f.borrowed.disposed, isFalse);
  });

  for (final incoming in [true, false]) {
    test('mute reaches the live direct call during handoff (incoming=$incoming)',
        () async {
      final f = _Fixture(upgrade: true, holdTransfer: true);
      f.direct.setMuted(true);
      if (incoming) await f.invite();
      final done = expectLater(
        incoming
            ? f.coordinator.acceptInvitation()
            : f.coordinator.startOutgoing(chatId: 'group', video: false),
        throwsA(isA<_AfterCapture>()),
      );
      await f.transferStarted.future.timeout(const Duration(seconds: 2));
      expect(f.coordinator.muted, isTrue);
      await f.coordinator.toggleMute(false);
      expect(f.borrowed.audio.enabled, isTrue);
      await f.coordinator.toggleMute(true);
      expect(f.coordinator.muted, isTrue);
      expect(f.borrowed.audio.enabled, isFalse);
      f.resumeTransfer.complete();
      await done;
      expect(f.borrowed.audio.enabled, isFalse);
      expect(f.borrowed.disposed, isFalse);
      // A failed upgrade must not detach the direct call's controller.
      f.direct.setMuted(false);
      expect(f.borrowed.audio.enabled, isTrue);
    });
  }

  test('a changed call to the same peer cannot inherit pending mute taps',
      () async {
    final f = _Fixture(upgrade: true, holdTransfer: true);
    await f.invite();
    final done = expectLater(f.coordinator.acceptInvitation(),
        throwsA(CallSetupIssue.retry));
    await f.transferStarted.future.timeout(const Duration(seconds: 2));
    final replacement = _Stream();
    f.current = (
      callId: 'direct-2',
      microphone: CallMicrophone()..attach(replacement),
    );
    await f.coordinator.toggleMute(true);
    f.resumeTransfer.complete();
    await done;
    expect(f.borrowed.audio.enabled, isTrue);
    expect(replacement.audio.enabled, isTrue);
    expect(f.coordinator.activeRoom, isNull);
    expect(f.captureStarted.isCompleted, isFalse);
  });

  test('cancelling a pending handoff leaves the original microphone muted',
      () async {
    final f = _Fixture(upgrade: true, holdTransfer: true);
    await f.invite();
    final done = f.coordinator.acceptInvitation();
    await f.transferStarted.future.timeout(const Duration(seconds: 2));
    await f.coordinator.toggleMute(true);
    await f.coordinator.leaveRoom();
    f.resumeTransfer.complete();
    await done;
    expect(f.coordinator.activeRoom, isNull);
    expect(f.coordinator.isDirectUpgradeInProgress, isFalse);
    expect(f.borrowed.disposed, isFalse);
    expect(f.borrowed.audio.enabled, isFalse);
    f.direct.setMuted(false);
    expect(f.borrowed.audio.enabled, isTrue);
  });
}
