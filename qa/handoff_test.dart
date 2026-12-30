// Derived from test/group_call_capture_test.dart at c6a7916.
// Pause where the direct call still owns its existing live audio track.
import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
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
  _Fixture({this.upgrade = false}) {
    addTearDown(router.dispose);
    addTearDown(coordinator.dispose);
    coordinator.start();
  }

  final bool upgrade;
  final router = CallSignalRouter();
  final permissions = <bool>[];
  final captureStarted = Completer<Map<String, dynamic>>();
  final capture = Completer<MediaStream>();
  final borrowed = _Stream();
  late final direct = CallMicrophone()..attach(borrowed);
  bool? borrowedVideo;
  final waiting = Completer<void>();
  final resume = Completer<void>();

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
    activeDirectMicrophone: () =>
        upgrade ? (callId: 'direct-1', microphone: direct) : null,
    prepareDirectMedia: ({required video}) async {
      borrowedVideo = video;
      waiting.complete();
      await resume.future;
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

  for (final alreadyMuted in [true, false]) {
    test('handoff retains mute during media transfer (pre-muted=$alreadyMuted)', () async {
      final f = _Fixture(upgrade: true);
      final direct = f.direct;
      direct.setMuted(alreadyMuted);
      await f.invite();
      final done = expectLater(
          f.coordinator.acceptInvitation(), throwsA(isA<_AfterCapture>()));
      await f.waiting.future.timeout(const Duration(seconds: 3));
      // At this point the group screen can render a Mute control.
      expect(f.coordinator.isActive, isTrue);
      expect(f.coordinator.isDirectUpgradeInProgress, isTrue);
      await f.coordinator.toggleMute(true);
      final groupSaysMuted = f.coordinator.muted;
      final directStillEnabled = f.borrowed.audio.enabled;
      f.resume.complete();
      await done;
      expect(groupSaysMuted, isTrue);
      expect(f.borrowed.audio.enabled, isFalse);
      expect(f.borrowed.disposed, isFalse);
      expect(direct.muted, isTrue);
      expect(directStillEnabled, isFalse,
          reason: 'Group shows muted before acquiring the live direct microphone');
    },tags: alreadyMuted ? 'control' : 'diagnostic');
  }
}
