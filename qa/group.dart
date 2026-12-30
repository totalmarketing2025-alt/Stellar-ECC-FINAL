// Disposable two-emulator harness. The real group coordinator captures
// WebRTC media and signs each signal. Roster, directory, wake and transport
// are local fixtures. No production account or relay is used.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/call_coordinator.dart';
import 'package:stellar_ecc/core/calls/call_service.dart';
import 'package:stellar_ecc/core/calls/call_signal_authenticator.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/calls/qa_group_call_coordinator.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/storage/contact_trust.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';
import 'package:stellar_ecc/domain/models/group_call_room.dart';

import 'pair.dart' show Lab;

const _chat = 'group_qa_pair';
const _prefix = 'STELLAR_CALL_V1:';

abstract class _Stub {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected QA call: ${invocation.memberName}');
}

class _Chat extends _Stub implements ChatDao {
  @override
  Future<Map<String, Object?>?> byId(String chatId) async =>
      chatId == _chat ? {'chat_type': 'group'} : null;

  @override
  Future<List<Map<String, Object?>>> groupMembers(String groupId) async => [
    if (groupId == _chat) ...[
      {'nickname': 'alice'},
      {'nickname': 'bob'},
    ],
  ];
}

class _Trust extends _Stub implements ContactTrust {
  @override
  ContactTrustSnapshot? read(String name, int deviceId) => null;
}

class _Roster extends _Stub implements StellarDatabase {
  @override
  final ChatDao chatDao = _Chat();
  @override
  final ContactTrust contactTrust = _Trust();
}

class _Identity extends _Stub implements StellarIdentityKeyStore {
  final _pair = generateIdentityKeyPair();
  final _registration = generateRegistrationId(false);

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _pair;
  @override
  Future<int> getLocalRegistrationId() async => _registration;
}

class _Sessions extends _Stub implements SessionManager {
  @override
  final StellarIdentityKeyStore identityStore = _Identity();
}

class _Directory extends _Stub implements DirectoryClient {
  _Directory(this.lab);
  final Lab lab;

  @override
  Future<String> getTurnChallenge({
    required String nickname,
    required int deviceId,
    required int registrationId,
  }) async => 'local-only-$nickname-$registrationId';

  @override
  Future<Map<String, dynamic>> getTurnCredentials({
    required String nickname,
    required int deviceId,
    required int registrationId,
    required String challenge,
    required String signature,
  }) async {
    if (nickname != lab.name || deviceId != 1 || signature.isEmpty ||
        challenge != 'local-only-$nickname-$registrationId') {
      throw StateError('Wrong local TURN fixture');
    }
    return lab.ice;
  }
}

class _Relay extends _Stub implements RelayClient {
  _Relay(this.lab);
  final Lab lab;

  @override
  Future<void> sendCallSignal({
    required String recipient,
    required Uint8List plaintext,
    Future<bool> Function()? stillAllowed,
  }) async {
    if (stillAllowed != null && !await stillAllowed()) return;
    final raw = utf8.decode(plaintext);
    if (recipient != lab.peer || !raw.startsWith(_prefix)) {
      throw StateError('Unexpected local call envelope');
    }
    final payload = jsonDecode(raw.substring(_prefix.length));
    if (payload is! Map<String, dynamic> || payload['recipient'] != recipient) {
      throw StateError('Mismatched local recipient');
    }
    await lab.sendSignal(payload);
  }

  @override
  Future<void> sendCallWake({
    required String recipient,
    required String callId,
    required String kind,
    bool group = false,
    String event = 'incoming',
    Future<bool> Function()? stillAllowed,
  }) async {
    // Both peers are in the foreground. Never send a push notification.
  }
}

/// Two disposable public identities exchanged over the local test channel.
/// Validation covers the signed messages, not production identity enrollment
/// or the Signal session layer used by the remote relay.
class QaTransport {
  QaTransport(this.lab) : directory = _Directory(lab), relay = _Relay(lab);
  final Lab lab;
  final DirectoryClient directory;
  final RelayClient relay;
  final SessionManager sessions = _Sessions();
  final router = CallSignalRouter();
  IdentityKey? _peerKey;
  late String _scope;

  Future<void> start(String scope) async {
    _scope = scope;
    final pair = await sessions.identityStore.getIdentityKeyPair();
    lab.rx = _receive;
    await lab.sync('${scope}_identity_ready');
    await lab.sendSignal({
      'type': 'qa-identity',
      'scope': scope,
      'key': base64Encode(pair.getPublicKey().serialize()),
    });
    await lab.waitFor('${scope}_identity_received', () => _peerKey != null);
    await lab.sync('${scope}_identity_pinned');
  }

  Future<void> _receive(Map<String, dynamic> incoming) async {
    final type = incoming['type'] as String;
    if (type == 'qa-identity') {
      if (incoming['scope'] != _scope) return;
      if (_peerKey != null) throw StateError('Duplicate test identity');
      _peerKey = IdentityKey.fromBytes(base64Decode(incoming['key'] as String), 0);
      return;
    }
    // A late direct ICE packet cannot enter the later group test.
    if (type.startsWith('group-') != (_scope == 'group')) return;
    final fields = Map<String, dynamic>.of(incoming);
    final signature = base64Decode(fields.remove('signature') as String);
    final payload = CallSignalAuthenticator.verifyAndPreserveSignature(
      identityKey: _peerKey!,
      recipient: lab.name,
      payload: fields,
      signature: signature,
    );
    if (payload == null) throw StateError('QA signal verification failed');
    final session = CallSession(
      callId: payload['callId'] as String,
      chatId: payload['chatId'] as String,
      remoteNickname: lab.peer,
      kind: payload['kind'] == 'video' ? CallKind.video : CallKind.voice,
      state: CallState.ringing,
    );
    router.dispatchPlaintext(
      session: session,
      plaintextBytes: Uint8List.fromList(utf8.encode('$_prefix${jsonEncode(payload)}')),
    );
  }

  Future<void> dispose() async {
    lab.rx = null;
    await router.dispose();
  }
}

/// Hold the transfer before borrowing a real connected Android audio track.
/// Cancel it while muted. The underlying 1:1 must still own that mute state.
Future<void> probeHandoff(Lab lab, QaTransport wire, CallCoordinator calls,
    CallService service, CallPlatformBridge platform) async {
  final entered = Completer<void>();
  final resume = Completer<void>();
  final id = calls.activeSession!.callId;
  final room = GroupCallCoordinator(
    checkCallPeers: (_) async {},
    readBlocked: () async => <String>{},
    db: _Roster(), relay: wire.relay, directory: wire.directory,
    sessionManager: wire.sessions, signalRouter: wire.router,
    localNickname: lab.name,
    hasDirectCall: () => calls.activeSession != null,
    activeDirectPeer: () => calls.activeSession?.remoteNickname,
    activeDirectMicrophone: () {
      final s = calls.activeSession;
      if (s == null || s.isTerminal) return null;
      return (callId:s.callId, microphone:calls.microphoneFor(s.localChatId,s.kind));
    },
    prepareDirectMedia: ({required video}) async {
      entered.complete();
      await resume.future;
      return calls.prepareMediaForGroupUpgrade(video:video);
    },
    onDirectUpgradeComplete: (_) async => false,
    onGroupCallHistoryEvent: (_) async {},
    requestCallPermissions: platform.requestCallPermissions,
    captureMedia: (_) => throw StateError('Unexpected extra capture'),
  );
  try {
    final transfer = room.startOutgoing(chatId:_chat,video:false);
    await entered.future.timeout(const Duration(seconds:8));
    final before = service.qaMic == true;
    await room.toggleMute(true);
    lab.metric('handoff_early_mute', before && room.muted &&
        room.isDirectUpgradeInProgress && service.qaMic == false);
    await room.leaveRoom();
    resume.complete();
    await transfer;
    final session = calls.activeSession!;
    final mic = calls.microphoneFor(session.localChatId, session.kind);
    lab.metric('handoff_cancel_muted', !room.isActive && session.callId == id &&
        session.state == CallState.connected && mic.muted && service.qaMic == false);
    mic.setMuted(false);
    lab.metric('handoff_resume', service.qaMic == true);
  } finally {
    if (!resume.isCompleted) resume.complete();
    await room.dispose();
  }
}

/// Participant A originates a video room. B joins with the camera off, then
/// turns it on and off. Check both the local capture and received RTP.
Future<void> runGroup(Lab lab) async {
  final alice = lab.name == 'alice';
  final wire = QaTransport(lab);
  final platform = CallPlatformBridge();
  var videoRequests = 0;
  var videoTracksOpened = 0;
  late final GroupCallCoordinator room;
  room = GroupCallCoordinator(
    checkCallPeers: (peers) async {
      if (peers.single != lab.peer) throw StateError('Unexpected group roster');
    },
    readBlocked: () async => <String>{},
    db: _Roster(),
    relay: wire.relay,
    directory: wire.directory,
    sessionManager: wire.sessions,
    signalRouter: wire.router,
    localNickname: lab.name,
    hasDirectCall: () => false,
    activeDirectPeer: () => null,
    prepareDirectMedia: ({required bool video}) async => null,
    onDirectUpgradeComplete: (_) async => false,
    onGroupCallHistoryEvent: (_) async {},
    requestCallPermissions: platform.requestCallPermissions,
    captureMedia: (constraints) async {
      if (constraints['video'] != false) videoRequests++;
      // Force the early mute edge before the real audio stream is available.
      if (constraints['audio'] == true) await room.toggleMute(true);
      final stream = await navigator.mediaDevices.getUserMedia(constraints);
      videoTracksOpened += stream.getVideoTracks().length;
      return stream;
    },
  );

  Future<void> observe(String phase, bool bobVideo, {bool aliceVideo = true}) async {
    final localVideo = alice ? aliceVideo : bobVideo;
    final remoteVideo = alice ? bobVideo : aliceVideo;
    await lab.sync('${phase}_settle');
    // Ignore frames already in network or decoder queues just after Off.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final pc = room.qaPc(lab.peer);
    if (pc == null) throw StateError('Group peer missing');
    final t0 = await lab.stats(pc);
    await Future<void>.delayed(const Duration(milliseconds: 3000));
    final t1 = await lab.stats(pc);
    final audio = t1['audioPackets']! - t0['audioPackets']!;
    final frames = t1['videoFrames']! - t0['videoFrames']!;
    final video = t1['videoPackets']! - t0['videoPackets']!;
    final sent = t1['videoSent']! - t0['videoSent']!;
    final active = room.activeRoom;
    final localTracks = room.qaCameraTracks;
    final advertised = active?.remoteVideo[lab.peer];
    final initial = phase == 'group_initial';
    final expectedOpens = (alice || !initial) ? 1 : 0;
    final captureMatches = videoRequests == expectedOpens &&
        videoTracksOpened == expectedOpens && localTracks == (localVideo ? 1 : 0);
    final mediaMatches = remoteVideo
        ? frames > 0 && video > 0
        : frames == 0 && (!initial || t1['videoFrames'] == 0);
    final binding = await lab.binding(pc,room.qaSender(lab.peer));
    lab.metric(phase,
        binding['selectedBound'] == 1 && binding['boundVideo'] == 1 &&
        binding['videoSections'] == 1 &&
        active?.phase == GroupCallPhase.connected &&
        active?.localVideo == localVideo && advertised == remoteVideo &&
        captureMatches && room.qaAudioEnabled && audio > 0 && mediaMatches &&
        (localVideo ? sent > 0 : sent == 0), {
      ...binding,
      'rxAudio': audio,
      'rxVideo': video,
      'rxFrames': frames,
      'txFrames': sent,
      'videoFramesTotal': t1['videoFrames']!,
      'cameraRequests': videoRequests,
      'tracksOpened': videoTracksOpened,
      'localTracks': localTracks,
      'uiLocal': active?.localVideo == true ? 1 : 0,
      'uiRemote': advertised == null ? -1 : (advertised ? 1 : 0),
    });
    await lab.sync('${phase}_sampled');
  }

  try {
    await wire.start('group');
    room.start();
    await lab.sync('group_ready');
    if (alice) {
      await room.startOutgoing(chatId: _chat, video: true);
    } else {
      await lab.waitFor('group_ring', () => room.activeRoom?.isIncoming == true);
      lab.metric('group_ringing', room.activeRoom?.video == true &&
          room.activeRoom?.localVideo == false && videoRequests == 0);
      await room.acceptInvitation();
    }
    await lab.waitFor('group_connect',
        () => room.activeRoom?.phase == GroupCallPhase.connected);
    lab.metric('group_connected', room.activeRoom?.connectedPeers == 1 &&
        room.muted && !room.qaAudioEnabled && room.canSwitchVideo, {
      'muted': room.muted ? 1 : 0,
      'audioEnabled': room.qaAudioEnabled ? 1 : 0,
    });
    await room.toggleMute(false);
    await observe('group_initial', false);

    if (!alice) await lab.checkTransition('group_b_on',()=>room.setVideoEnabled(true));
    await observe('group_camera_on', true);
    await observe('group_camera_late', true);
    if (!alice) await lab.checkTransition('group_b_off',()=>room.setVideoEnabled(false));
    await observe('group_camera_off', false);
    if (alice) await lab.checkTransition('group_a_off',()=>room.setVideoEnabled(false));
    await observe('group_both_off', false, aliceVideo:false);

    // B leaves first. The last connected inviter must also release the room.
    if (!alice) await room.leaveRoom();
    await lab.waitFor('group_teardown', () => room.activeRoom == null);
    await room.qaDrained;
    lab.metric('group_leave', room.qaPc(lab.peer) == null &&
        room.qaCameraTracks == 0 && !room.qaAudioEnabled && !room.isActive);
    await lab.sync('group_finished');
  } finally {
    await room.dispose();
    await wire.dispose();
    await platform.dispose();
  }
}
