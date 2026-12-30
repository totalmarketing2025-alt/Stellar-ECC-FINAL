import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../../domain/models/call_event.dart';
import '../../domain/models/group_call_room.dart';
import '../crypto/session_manager.dart';
import '../network/directory_client.dart';
import '../network/relay_client.dart';
import '../storage/database.dart';
import '../windows/windows_call_timing.dart';
import 'answer_video_sender.dart';
import 'call_camera_release.dart';
import 'call_media_state.dart';
import 'call_compatibility.dart';
import 'call_privacy.dart';
import 'call_signal_authenticator.dart';
import 'call_signal_router.dart';
import 'group_call_protocol.dart';
import '../security/debug_event.dart';

typedef DirectCallMicrophone = ({String callId, CallMicrophone microphone});

/// Maximum four participants, direct DTLS-SRTP media between each pair.
/// This first release handles in-app invitations; native background group
/// ringing is deliberately separate from the existing 1:1 call service.
class GroupCallCoordinator {
  final CheckCallPeers checkCallPeers;
  final Future<Set<String>> Function() readBlocked;

  GroupCallCoordinator({
    required this.checkCallPeers,
    required this.readBlocked,
    required this.db,
    required this.relay,
    required this.directory,
    required this.sessionManager,
    required this.signalRouter,
    required this.localNickname,
    required this.hasDirectCall,
    required this.activeDirectPeer,
    this.activeDirectMicrophone,
    required this.prepareDirectMedia,
    required this.onDirectUpgradeComplete,
    required this.onGroupCallHistoryEvent,
    required this.requestCallPermissions,
    Future<MediaStream> Function(Map<String, dynamic>)? captureMedia,
  }) : _captureMedia = captureMedia ??
            ((constraints) => navigator.mediaDevices.getUserMedia(constraints));

  final StellarDatabase db;
  final RelayClient relay;
  final DirectoryClient directory;
  final SessionManager sessionManager;
  final CallSignalRouter signalRouter;
  final String localNickname;
  final bool Function() hasDirectCall;
  final String? Function() activeDirectPeer;
  final DirectCallMicrophone? Function()? activeDirectMicrophone;
  final Future<CallGroupMedia?> Function({required bool video}) prepareDirectMedia;
  final Future<bool> Function(String roomId) onDirectUpgradeComplete;
  final Future<void> Function(CallEventPayload event) onGroupCallHistoryEvent;
  final Future<bool> Function({required bool video}) requestCallPermissions;
  final Future<MediaStream> Function(Map<String, dynamic>) _captureMedia;

  final _roomController = StreamController<GroupCallRoom?>.broadcast();
  Stream<GroupCallRoom?> get roomStream => _roomController.stream;
  GroupCallRoom? get activeRoom => _room;

  static const _nativeGroupCalls = MethodChannel('ecc.stellar.app/group_calls');

  Future<void> _nativeInvitation(String method, String roomId) async {
    try {
      await _nativeGroupCalls.invokeMethod<bool>(method, {'roomId': roomId});
    } on MissingPluginException {
      // Foreground Flutter calls remain available on other platforms.
    } on PlatformException {
      // Native registry is advisory; signed Flutter state is authoritative.
    }
  }

  Future<void> _groupForeground(String method, String roomId,
      {bool video = false}) async {
    try {
      final accepted = await _nativeGroupCalls.invokeMethod<bool>(method, {
        'roomId': roomId,
        'video': video,
      });
      if (accepted != true) debugEvent('GROUP_FOREGROUND_REQUEST_REJECTED');
    } on MissingPluginException {
      // Native foreground service is Android-only.
    } on PlatformException catch (_) {
      debugEvent('GROUP_FOREGROUND_FAILED');
    }
  }

  GroupCallRoom? _room;
  final Map<String, _MeshPeer> _peers = {};
  final Map<String, Future<_MeshPeer>> _creatingPeers = {};
  final Map<String, List<RTCIceCandidate>> _earlyIce = {};
  final Map<String, int> _remoteMediaRevisions = {};
  MediaStream? _localStream;
  MediaStream? _cameraCaptureStream;
  RTCVideoRenderer? _localRenderer;
  Map<String, dynamic>? _iceConfiguration;
  StreamSubscription<CallSignal>? _subscription;
  Future<void> _incomingQueue = Future<void>.value();
  final Map<String, int> _seenGroupSignals = {};
  final Map<String, _CancelledGroupRoom> _cancelledGroupRooms = {};
  static const _maxSeenGroupSignals = 8192;
  int _queuedSignals = 0;
  static const _maxQueuedSignals = 256;
  Timer? _invitationTimeout;
  int? _incomingSentAt;
  Timer? _presenceTimer;
  bool _changingVideo = false;
  bool _mediaReady = false;
  CallMicrophone _microphone = CallMicrophone();
  // The direct call keeps sending while permissions and transfer are pending.
  // Pin that exact call's control until our own control has the shared tracks.
  DirectCallMicrophone? _pendingDirectMicrophone;
  Completer<void>? _cameraSwap;

  CallMicrophone get _liveMicrophone =>
      _pendingDirectMicrophone?.microphone ?? _microphone;
  bool get muted => _liveMicrophone.muted;
  bool get canSwitchVideo =>
      isActive && _mediaReady && !isDirectUpgradeInProgress;
  bool _ownsLocalMedia = true;
  bool _ownsCameraMedia = true;
  String? _directUpgradeRoomId;
  bool _finishingDirectUpgrade = false;
  bool _disposed = false;
  int _generation = 0;
  int _mediaRevision = 0;
  final Set<String> _historyEvents = <String>{};
  final Map<String, Timer> _historyRetryTimers = <String, Timer>{};
  final Map<String, int> _historyRetryAttempts = <String, int>{};
  bool _historyTerminalRecorded = false;

  void _recordHistoryEvent(
    GroupCallRoom room, {
    required String phase,
    String? outcome,
    String? remoteNickname,
  }) {
    if (phase == 'ended' && remoteNickname == null) {
      if (_historyTerminalRecorded) return;
      _historyTerminalRecorded = true;
    }
    final eventKey =
        '${room.roomId}:$phase:${outcome ?? ''}:${remoteNickname ?? ''}';
    if (!_historyEvents.add(eventKey)) return;
    final event = CallEventPayload(
      callId: room.roomId,
      chatId: room.chatId,
      phase: phase,
      kind: room.video ? 'video' : 'voice',
      groupCall: true,
      outcome: outcome,
      remoteNickname: remoteNickname,
    );
    unawaited(_deliverHistoryEvent(event, eventKey));
  }

  Future<void> _deliverHistoryEvent(
      CallEventPayload event, String eventKey) async {
    try {
      await onGroupCallHistoryEvent(event);
      _historyRetryTimers.remove(eventKey)?.cancel();
      _historyRetryAttempts.remove(eventKey);
    } catch (_) {
      final attempt = _historyRetryAttempts[eventKey] ?? 0;
      if (_disposed || attempt >= 4) {
        debugEvent('GROUP_CALL_HISTORY_EVENT_FAILED');
        return;
      }
      final delay = Duration(seconds: 1 << attempt);
      _historyRetryAttempts[eventKey] = attempt + 1;
      _historyRetryTimers[eventKey] = Timer(delay, () {
        _historyRetryTimers.remove(eventKey);
        unawaited(_deliverHistoryEvent(event, eventKey));
      });
    }
  }

  bool _allInviteesFinished(GroupCallRoom room) => room.members
      .where((member) => member != _local)
      .every((member) {
        final state = room.connectionStates[member];
        return state == GroupMemberCallState.declined ||
            state == GroupMemberCallState.failed ||
            state == GroupMemberCallState.left;
      });

  String get _local => GroupCallProtocol.normalize(localNickname);
  bool get isActive => _room != null &&
      _room!.phase != GroupCallPhase.ringing &&
      _room!.phase != GroupCallPhase.ended &&
      _room!.phase != GroupCallPhase.failed;

  bool get isDirectUpgradeInProgress => _directUpgradeRoomId != null;

  String? groupUpgradeRoomForPeer(String peer) {
    final room = _room;
    final roomId = _directUpgradeRoomId;
    final normalized = GroupCallProtocol.normalize(peer);
    if (room == null || roomId == null || room.roomId != roomId ||
        !room.members.contains(normalized)) return null;
    return roomId;
  }

  bool isGroupUpgradeReady(String roomId) =>
      _room?.roomId == roomId && _directUpgradeRoomId == roomId &&
      _allMembersConnected(_room!);

  bool _allMembersConnected(GroupCallRoom room) =>
      room.members.where((member) => member != _local)
          .every((member) =>
              room.connectionStates[member] == GroupMemberCallState.connected);

  bool _drainingNativeActions = false;
  bool _nativeDrainRequested = false;
  final Map<String, MapEntry<String, DateTime>> _deferredNativeActions = {};

  Future<void> _drainNativeActions() async {
    _nativeDrainRequested = true;
    if (_drainingNativeActions || _disposed) return;
    _drainingNativeActions = true;
    try {
      while (_nativeDrainRequested && !_disposed) {
        _nativeDrainRequested = false;
        final actions = await _nativeGroupCalls.invokeListMethod<dynamic>(
          'takeGroupActions',
        );
        for (final action in actions ?? const []) {
          if (_disposed || action is! Map) continue;
          final room = _room;
          final id = action['roomId'];
          final kind = action['action'];
          if (room == null && id is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(id) &&
              (kind == 'join' || kind == 'decline')) {
            final now = DateTime.now();
            _deferredNativeActions.removeWhere((_, entry) => entry.value.isBefore(now));
            if (_deferredNativeActions.length < 4) {
              _deferredNativeActions.putIfAbsent(id, () => MapEntry(kind as String, now.add(const Duration(seconds: 45))));
            }
            continue;
          }
          if (room == null || room.phase != GroupCallPhase.ringing ||
              action['roomId'] != room.roomId) continue;
          if (action['action'] == 'join') {
            await acceptInvitation();
          } else if (action['action'] == 'decline') {
            await declineInvitation();
          }
        }
      }
    } on MissingPluginException {
      // Native actions are Android-only.
    } on PlatformException {
      // In-app controls remain available.
    } finally {
      _drainingNativeActions = false;
    }
  }

  void start() {
    _nativeGroupCalls.setMethodCallHandler((call) async {
      if (call.method == 'groupActionsAvailable') {
        await _drainNativeActions();
      }
    });
    unawaited(_drainNativeActions());
    _subscription ??= signalRouter.incoming.listen((signal) {
      if (_disposed || !signal.type.startsWith('group-') ||
          _queuedSignals >= _maxQueuedSignals) return;
      _queuedSignals++;
      _incomingQueue = _incomingQueue
          .then((_) => _handleSignal(signal))
          .catchError((Object error) {
        debugEvent('GROUP_CALL_SIGNAL_FAILED');
      }).whenComplete(() { _queuedSignals--; });
    });
  }

  void attachLocalRenderer(RTCVideoRenderer renderer) {
    _localRenderer = renderer;
    renderer.srcObject = _room?.localVideo == true
        ? (_cameraCaptureStream ?? _localStream)
        : null;
  }

  void detachLocalRenderer(RTCVideoRenderer renderer) {
    if (identical(_localRenderer, renderer)) _localRenderer = null;
  }

  RTCVideoRenderer? rendererFor(String nickname) =>
      _peers[GroupCallProtocol.normalize(nickname)]?.renderer;

  void _emit() {
    if (!_disposed && !_roomController.isClosed) _roomController.add(_room);
  }

  bool _isCurrent(int generation, String roomId) =>
      !_disposed && _generation == generation && _room?.roomId == roomId;

  Future<List<String>> _membersFor(String chatId) async {
    final chat = await db.chatDao.byId(chatId);
    if (chat == null || chat['chat_type'] != 'group') {
      throw StateError('Group does not exist on this device');
    }
    final rows = await db.chatDao.groupMembers(chatId);
    final names = GroupCallProtocol.members(
      rows.map((row) => row['nickname']?.toString() ?? ''),
    );
    if (!GroupCallProtocol.validMembers(names, _local)) {
      throw StateError('Group calls require 2–4 verified group members');
    }
    return names;
  }

  Future<List<String>> _membersForIncomingInvitation(String chatId) async {
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        final members = await _membersFor(chatId);
        if (members.isNotEmpty) return members;
      } catch (_) {
        // Group metadata may be delivered immediately before the call invite.
      }
      if (attempt < 4) {
        await Future<void>.delayed(
          const Duration(milliseconds: 500),
        );
      }
    }
    return const <String>[];
  }

  Future<bool> _locallyAllowed(Iterable<String> members) async =>
      CallCompatibility.allowsLocalPeers(
          members.where((member) => member != _local),
          await readBlocked(),
          db.contactTrust);

  Future<bool> _membershipStillMatches(GroupCallRoom room) async {
    try {
      final members = await _membersFor(room.chatId);
      return GroupCallProtocol.membershipDigest(members) == room.membersDigest &&
          await _locallyAllowed(members);
    } catch (_) {
      return false;
    }
  }

  static String _newRoomId() {
    final random = Random.secure();
    return List<int>.generate(16, (_) => random.nextInt(256))
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<void> startOutgoing({
    bool Function()? stillRequested,
    required String chatId,
    required bool video,
  }) async {
    if (_room != null) {
      throw StateError('Another call is already active');
    }
    final expectedGeneration = _generation;
    final initialPeer = activeDirectPeer();
    final directMic = activeDirectMicrophone?.call();
    final initial = await _membersFor(chatId);
    await checkCallPeers(initial.where((member) => member != _local));
    if (_disposed || stillRequested?.call() == false) return;
    if (_generation != expectedGeneration || _room != null ||
        activeDirectPeer() != initialPeer) {
      throw StateError('Call changed while checking compatibility');
    }
    if (!await requestCallPermissions(video: video)) {
      throw StateError('Microphone and camera permission are required for this call');
    }
    var directPeer = hasDirectCall()
        ? GroupCallProtocol.normalize(activeDirectPeer() ?? '')
        : '';
    if (hasDirectCall() && directPeer.isEmpty) {
      throw StateError('The active call cannot be upgraded');
    }
    final members = await _membersFor(chatId);
    if (_disposed || stillRequested?.call() == false) return;
    if (_generation != expectedGeneration || activeDirectPeer() != initialPeer ||
        GroupCallProtocol.membershipDigest(members) !=
            GroupCallProtocol.membershipDigest(initial)) {
      throw CallSetupIssue.retry;
    }
    if (_room != null) {
      throw StateError('Another call started while opening group');
    }
    if (hasDirectCall()) {
      final currentPeer =
          GroupCallProtocol.normalize(activeDirectPeer() ?? '');
      if (currentPeer.isEmpty || !members.contains(currentPeer)) {
        throw StateError('Active call peer must be included in the group');
      }
      if (directMic == null || directMic != activeDirectMicrophone?.call()) {
        throw CallSetupIssue.retry;
      }
      directPeer = currentPeer;
    } else {
      directPeer = '';
    }

    final roomId = _newRoomId();
    final digest = GroupCallProtocol.membershipDigest(members);
    final room = GroupCallRoom(
      roomId: roomId,
      chatId: chatId,
      membersDigest: digest,
      members: members,
      inviter: _local,
      video: video,
      phase: GroupCallPhase.connecting,
      joined: {_local},
      connectionStates: {
        for (final member in members)
          if (member != _local) member: GroupMemberCallState.invited,
      },
      remoteVideo: {},
      localVideo: video,
      joinedAt: DateTime.now(),
    );
    _room = room;
    _historyEvents.clear();
    _historyTerminalRecorded = false;
    _directUpgradeRoomId = directPeer.isNotEmpty ? roomId : null;
    _pendingDirectMicrophone = directPeer.isNotEmpty ? directMic : null;
    final generation = ++_generation;
    _emit();
    try {
      await _prepareMedia(video);
      if (!_isCurrent(generation, roomId)) return;
      await _groupForeground('startGroupForeground', roomId, video: video);
      if (!_isCurrent(generation, roomId)) {
        await _groupForeground('stopGroupForeground', roomId);
        return;
      }
      _mediaReady = true;
      _emit();
      _startPresence(roomId);
      _recordHistoryEvent(room, phase: 'started');
      for (final member in members) {
        if (member == _local) continue;
        try {
          await _send(member, 'group-invite');
        } catch (_) {
          if (!_isCurrent(generation, roomId)) return;
          debugEvent('GROUP_CALL_INVITE_FAILED');
          final states = {..._room!.connectionStates};
          states[member] = GroupMemberCallState.failed;
          _room = _room!.copyWith(connectionStates: states);
          _emit();
          continue;
        }
        if (!_isCurrent(generation, roomId)) return;
        // Push is a wake hint only; the signed relay invitation remains
        // the authority for membership and accepting the call.
        try {
          await relay.sendCallWake(
            recipient: member,
            callId: roomId,
            kind: video ? 'video' : 'voice',
            group: true,
            stillAllowed: () => _canSend(room, generation),
          );
        } catch (_) {
          debugEvent('GROUP_CALL_WAKE_FAILED');
        }
        if (!_isCurrent(generation, roomId)) return;
      }
      _invitationTimeout = Timer(const Duration(seconds: 60), () {
        final current = _room;
        if (_isCurrent(generation, roomId) && current != null &&
            (current.connectedPeers == 0 ||
                (_directUpgradeRoomId == roomId &&
                    !_allMembersConnected(current)))) {
          if (current.connectedPeers == 0 && current.inviter == _local) {
            _recordHistoryEvent(
              current,
              phase: 'ended',
              outcome: _allInviteesFinished(current) &&
                      current.connectionStates.values
                          .any((state) => state == GroupMemberCallState.declined)
                  ? 'declined'
                  : 'no_answer',
            );
          }
          unawaited(leaveRoom());
        }
      });
      final current = _room;
      if (current != null && current.connectedPeers == 0 &&
          _allInviteesFinished(current)) {
        final declined = current.connectionStates.values
            .any((state) => state == GroupMemberCallState.declined);
        _recordHistoryEvent(
          current,
          phase: 'ended',
          outcome: declined ? 'declined' : 'failed',
        );
        await _closeRoom(roomId);
      }
    } catch (_) {
      final current = _room;
      if (current != null && current.roomId == roomId) {
        _recordHistoryEvent(current, phase: 'ended', outcome: 'failed');
      }
      await _closeRoom(roomId);
      rethrow;
    }
  }

  int? _decliningGeneration;

  Future<void> acceptInvitation() async {
    final room = _room;
    if (room == null || room.phase != GroupCallPhase.ringing) return;
    final generation = _generation;
    if (_decliningGeneration == generation) return;
    final membershipValid = await _membershipStillMatches(room);
    if (!_isCurrent(generation, room.roomId) ||
        _room?.phase != GroupCallPhase.ringing ||
        _decliningGeneration == generation) return;
    final activePeer = hasDirectCall()
        ? GroupCallProtocol.normalize(activeDirectPeer() ?? '')
        : '';
    final directUpgradeAllowed = activePeer.isNotEmpty &&
        activePeer == room.inviter &&
        room.members.contains(activePeer) &&
        _pendingDirectMicrophone != null &&
        _pendingDirectMicrophone == activeDirectMicrophone?.call();
    if (incomingRingTimeout(_incomingSentAt) == Duration.zero ||
        (_directUpgradeRoomId == room.roomId && !directUpgradeAllowed) ||
        (hasDirectCall() && !directUpgradeAllowed) || !membershipValid) {
      await declineInvitation();
      return;
    }
    if (directUpgradeAllowed) _directUpgradeRoomId = room.roomId;
    unawaited(_nativeInvitation('consumeInvitation', room.roomId));
    _invitationTimeout?.cancel();
    _invitationTimeout = null;
    _room = _room!.copyWith(
      phase: GroupCallPhase.connecting,
      joined: {..._room!.joined, _local},
      joinedAt: DateTime.now(),
    );
    _emit();
    _recordHistoryEvent(room, phase: 'answered', remoteNickname: _local);
    // The invitation kind describes the room, not consent to transmit video.
    // Incoming invitations start with localVideo=false, including native Join.
    final captureVideo = room.localVideo;
    try {
      if (!await requestCallPermissions(video: captureVideo)) {
        throw StateError('Microphone and camera permission were denied');
      }
      // A block, identity alert or roster edit may arrive during the OS
      // permission prompt. Close locally before acquiring any media.
      if (!await _membershipStillMatches(room)) {
        await _closeRoom(room.roomId);
        return;
      }
      if (!_isCurrent(generation, room.roomId)) return;
      await _prepareMedia(captureVideo);
      if (!_isCurrent(generation, room.roomId)) return;
      await _groupForeground('startGroupForeground', room.roomId,
          video: captureVideo);
      if (!_isCurrent(generation, room.roomId)) {
        await _groupForeground('stopGroupForeground', room.roomId);
        return;
      }
      _mediaReady = true;
      _emit();
      _startPresence(room.roomId);
      await _announceJoin();
      if (!_isCurrent(generation, room.roomId)) return;
      await _connectJoinedPeers();
      // We already knew the inviter, so their join won't trigger the usual
      // first-contact camera announcement. Correct their video-room default.
      if (room.video && _isCurrent(generation, room.roomId)) {
        try {
          await _send(room.inviter, 'group-media', {
            'videoEnabled': _room!.localVideo,
            'mediaRevision': ++_mediaRevision,
          });
        } catch (_) {
          debugEvent('GROUP_MEDIA_ANNOUNCE_FAILED');
        }
      }
    } catch (_) {
      if (_isCurrent(generation, room.roomId)) {
        _recordHistoryEvent(
          room,
          phase: 'ended',
          outcome: 'failed',
          remoteNickname: _local,
        );
        try {
          await _send(room.inviter, 'group-fail')
              .timeout(const Duration(seconds: 3));
        } catch (_) { /* Local failure is still recorded. */ }
      }
      await _closeRoom(room.roomId);
      rethrow;
    }
  }

  Future<void> declineInvitation() async {
    final room = _room;
    if (room == null || room.phase != GroupCallPhase.ringing) return;
    final generation = _generation;
    if (_decliningGeneration == generation) return;
    _decliningGeneration = generation;
    _recordHistoryEvent(room, phase: 'ended', outcome: 'declined',
        remoteNickname: _local);
    try {
      await _send(room.inviter, 'group-reject')
          .timeout(const Duration(seconds: 3));
    } catch (_) { /* Always dismiss locally. */ }
    if (_isCurrent(generation, room.roomId)) await _closeRoom(room.roomId);
    if (_decliningGeneration == generation) _decliningGeneration = null;
  }

  Future<void> _announceJoin() async {
    final room = _room;
    if (room == null || !isActive) return;
    final generation = _generation;
    for (final member in room.members) {
      if (!_isCurrent(generation, room.roomId) || !isActive) return;
      if (member == _local) continue;
      try {
        await _send(member, 'group-join');
      } catch (_) {
        debugEvent('GROUP_JOIN_ANNOUNCE_FAILED');
      }
    }
  }

  int? _presenceInFlightGeneration;

  void _startPresence(String roomId) {
    _presenceTimer?.cancel();
    _presenceTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (_room?.roomId != roomId || !isActive) return;
      final generation = _generation;
      if (_presenceInFlightGeneration == generation) return;
      _presenceInFlightGeneration = generation;
      unawaited(_refreshPresence(roomId).catchError((Object _) {
        // A transient signaling failure is retried on the next tick.
      }).whenComplete(() {
        if (_presenceInFlightGeneration == generation) {
          _presenceInFlightGeneration = null;
        }
      }));
    });
  }

  Future<void> _refreshPresence(String roomId) async {
    final room = _room;
    if (room == null || room.roomId != roomId) return;
    final generation = _generation;
    final matches = await _membershipStillMatches(room);
    if (!_isCurrent(generation, roomId) || !isActive) return;
    if (!matches) {
      await leaveRoom(); // Membership changes revoke the old room snapshot.
      return;
    }
    await _announceJoin(); // Also heals out-of-order or dropped join signals.
    if (!_isCurrent(generation, roomId) || !isActive) return;
    for (final remote in _room!.joined.toList()) {
      if (remote == _local || !_isCurrent(generation, roomId)) continue;
      final peer = _peers[remote];
      if (peer == null) {
        try {
          await _connectJoinedPeers();
        } catch (_) {
          // Presence will retry missing mesh edges on the next tick.
        }
        break;
      }
      if (peer.connectionState ==
              RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          peer.connectionState ==
              RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _schedulePeerRecovery(remote, peer);
      }
    }
    if (!_isCurrent(generation, roomId)) return;
    _maybeFinishDirectUpgrade();
    if (_room?.inviter == _local) {
      for (final peer in room.members) {
        if (!_isCurrent(generation, roomId)) return;
        if (peer == _local ||
            _room?.connectionStates[peer] != GroupMemberCallState.invited) {
          continue;
        }
        try {
          await _send(peer, 'group-invite');
        } catch (_) { /* Retry on next presence tick. */ }
      }
    }
  }

  Future<void> _handleSignal(CallSignal signal) async {
    if (_disposed || !GroupCallProtocol.isValidGroupSignal(signal.payload)) return;
    final remote = GroupCallProtocol.normalize(
      signal.session.remoteNickname ?? '',
    );
    if (remote.isEmpty || remote == _local) return;
    final sentAt = signal.payload['sentAt'];
    final signature = signal.payload['signature'];
    final now = DateTime.now().millisecondsSinceEpoch;
    final window = CallSignalAuthenticator.maxAge.inMilliseconds;
    if (sentAt is! int || (now - sentAt).abs() > window ||
        signature is! String || signature.isEmpty || signature.length > 256) return;
    _seenGroupSignals.removeWhere((_, expiry) => expiry < now);
    final replayKey = jsonEncode([remote, signature]);
    if (_seenGroupSignals.containsKey(replayKey) ||
        _seenGroupSignals.length >= _maxSeenGroupSignals) return;
    _seenGroupSignals[replayKey] = sentAt + window;
    final roomId = signal.payload['roomId'] as String;

    if (signal.type == 'group-invite') {
      final directMic = activeDirectMicrophone?.call();
      final activePeerBeforeLookup = hasDirectCall()
          ? GroupCallProtocol.normalize(activeDirectPeer() ?? '')
          : '';
      if (_room != null ||
          (hasDirectCall() && activePeerBeforeLookup != remote)) return;
      final invitationGeneration = _generation;
      final members = await _membersForIncomingInvitation(
        signal.session.chatId,
      );
      if (_disposed || !await _locallyAllowed(members)) return;
      if (_disposed || _generation != invitationGeneration || _room != null) return;
      final activePeerAfterLookup = hasDirectCall()
          ? GroupCallProtocol.normalize(activeDirectPeer() ?? '')
          : '';
      if (hasDirectCall() &&
          (activePeerAfterLookup != remote || !members.contains(remote) ||
              directMic == null || directMic != activeDirectMicrophone?.call())) {
        return;
      }
      if (!members.contains(remote) ||
          GroupCallProtocol.membershipDigest(members) !=
              signal.payload['membersDigest']) return;
      _cancelledGroupRooms.removeWhere(
        (_, cancelled) => cancelled.expiresAt.isBefore(DateTime.now()),
      );
      final cancelled = _cancelledGroupRooms.remove(roomId);
      if (cancelled != null &&
          cancelled.inviter == remote &&
          cancelled.chatId == signal.session.chatId &&
          cancelled.membersDigest == signal.payload['membersDigest']) {
        return;
      }

      final ringTime = incomingRingTimeout(sentAt);
      if (ringTime == Duration.zero) return;
      _incomingSentAt = sentAt;
      final room = GroupCallRoom(
        roomId: roomId,
        chatId: signal.session.chatId,
        membersDigest: signal.payload['membersDigest'] as String,
        members: members,
        inviter: remote,
        video: signal.payload['kind'] == 'video',
        phase: GroupCallPhase.ringing,
        joined: {remote},
        connectionStates: {
          for (final member in members)
            if (member != _local) member: GroupMemberCallState.invited,
        },
        remoteVideo: {},
        localVideo: false,
      );
      _room = room;
      if (activePeerAfterLookup == remote) {
        _directUpgradeRoomId = roomId;
        _pendingDirectMicrophone = directMic;
      }
      final generation = ++_generation;
      _emit();
      unawaited(_nativeInvitation('registerVerifiedInvitation', roomId));
      _invitationTimeout = Timer(ringTime, () {
        if (_isCurrent(generation, roomId) &&
            _room?.phase == GroupCallPhase.ringing) {
          unawaited(declineInvitation());
        }
      });
      final deferred = _deferredNativeActions.remove(roomId);
      if (deferred != null && deferred.value.isAfter(DateTime.now()) &&
          _isCurrent(generation, roomId)) {
        if (deferred.key == 'join') {
          await acceptInvitation();
        } else {
          await declineInvitation();
        }
      }
      return;
    }

    if (signal.type == 'group-cancel') {
      final chatId = signal.session.chatId;
      final digest = signal.payload['membersDigest'] as String;
      _cancelledGroupRooms.removeWhere(
        (_, cancelled) => cancelled.expiresAt.isBefore(DateTime.now()),
      );
      if (_cancelledGroupRooms.length < 256) {
        _cancelledGroupRooms[roomId] = _CancelledGroupRoom(
          inviter: remote,
          chatId: chatId,
          membersDigest: digest,
          expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        );
      }
      final active = _room;
      if (active != null &&
          active.roomId == roomId &&
          active.chatId == chatId &&
          active.inviter == remote &&
          active.membersDigest == digest) {
        await _closeRoom(roomId);
      }
      return;
    }

    final room = _room;
    if (room == null || room.roomId != roomId ||
        room.chatId != signal.session.chatId ||
        room.video != (signal.payload['kind'] == 'video') ||
        room.membersDigest != signal.payload['membersDigest'] ||
        !room.members.contains(remote)) return;
    final generation = _generation;
    final matches = await _membershipStillMatches(room);
    if (!_isCurrent(generation, roomId)) return;
    if (!matches) {
      await leaveRoom();
      return;
    }

    switch (signal.type) {
      case 'group-join':
        final isNewParticipant = !_room!.joined.contains(remote);
        _setJoined(remote);
        if (isActive) {
          await _connectJoinedPeers();
          if (isNewParticipant) {
            // A late joiner knows only the inviter. Announce ourselves
            // immediately so the remaining mesh edges form without waiting
            // for the next periodic presence tick.
            if (!_isCurrent(generation, roomId)) return;
            await _send(remote, 'group-join');
            if (!_isCurrent(generation, roomId)) return;
            // A camera toggle may predate this participant's arrival.
            await _send(remote, 'group-media', {
              'videoEnabled': _room!.localVideo,
              'mediaRevision': ++_mediaRevision,
            });
          }
        }
        break;
      case 'group-reject':
      case 'group-fail':
        if (_directUpgradeRoomId == roomId) {
          // A failed upgrade must leave the original 1:1 call intact and
          // tell every other invitee to leave the temporary mesh.
          _recordHistoryEvent(
            _room!,
            phase: 'ended',
            outcome: signal.type == 'group-reject' ? 'declined' : 'failed',
          );
          await leaveRoom();
          return;
        }
        final joined = {..._room!.joined}..remove(remote);
        final states = {..._room!.connectionStates};
        states[remote] = signal.type == 'group-reject'
            ? GroupMemberCallState.declined
            : GroupMemberCallState.failed;
        _room = _room!.copyWith(joined: joined, connectionStates: states);
        _emit();
        await _removePeer(remote);
        if (_room?.inviter == _local &&
            _room?.connectedPeers == 0 &&
            _allInviteesFinished(_room!)) {
          final finishedRoom = _room!;
          _recordHistoryEvent(
            finishedRoom,
            phase: 'ended',
            outcome: finishedRoom.connectionStates.values
                    .any((state) => state == GroupMemberCallState.declined)
                ? 'declined'
                : 'failed',
          );
          await _closeRoom(roomId);
        }
        break;
      case 'group-leave':
        if (remote == _room!.inviter) {
          // Compatibility with older clients that ended a room with leave.
          await _closeRoom(roomId);
          return;
        }
        final joined = {..._room!.joined}..remove(remote);
        final states = {..._room!.connectionStates};
        states[remote] = GroupMemberCallState.left;
        _room = _room!.copyWith(joined: joined, connectionStates: states);
        _emit();
        await _removePeer(remote);
        if (_room?.inviter == _local &&
            _room?.connectedPeers == 0 &&
            _allInviteesFinished(_room!)) {
          final finishedRoom = _room!;
          final hasAnswered = _historyEvents.any(
            (event) => event.startsWith('answered:'),
          );
          final hasDeclined = finishedRoom.connectionStates.values.any(
            (state) => state == GroupMemberCallState.declined,
          );
          _recordHistoryEvent(
            finishedRoom,
            phase: 'ended',
            outcome: hasAnswered
                ? 'completed'
                : hasDeclined
                    ? 'declined'
                    : 'no_answer',
          );
          await _closeRoom(roomId);
        }
        break;
      case 'group-offer':
        if (!isActive || !_room!.joined.contains(remote)) return;
        await _receiveOffer(remote, signal.payload);
        break;
      case 'group-answer':
        if (!isActive || !_room!.joined.contains(remote)) return;
        await _receiveAnswer(remote, signal.payload);
        break;
      case 'group-ice':
        if (!isActive || !_room!.joined.contains(remote)) return;
        await _receiveIce(remote, signal.payload);
        break;
      case 'group-media':
        if (!isActive || !_room!.joined.contains(remote)) return;
        final parsed = CallMediaState.parse(
          signal.payload, _remoteMediaRevisions[remote] ?? 0,
        );
        if (parsed == null) return;
        _remoteMediaRevisions[remote] = parsed.revision;
        _room = _room!.copyWith(remoteVideo: {
          ..._room!.remoteVideo,
          remote: parsed.enabled,
        });
        _emit();
        break;
    }
  }

  void _setJoined(String remote) {
    final room = _room;
    if (room == null || room.joined.contains(remote)) return;
    final joined = {...room.joined, remote};
    final states = {...room.connectionStates};
    states[remote] = GroupMemberCallState.joining;
    _room = room.copyWith(joined: joined, connectionStates: states);
    _emit();
  }

  Future<void> _connectJoinedPeers() async {
    final room = _room;
    if (room == null || !isActive) return;
    final generation = _generation;
    for (final peer in room.joined) {
      if (!_isCurrent(generation, room.roomId)) return;
      if (peer == _local || !_room!.joined.contains(peer)) continue;
      final connection = await _ensurePeer(peer);
      if (!_isCurrent(generation, room.roomId) ||
          !identical(_peers[peer], connection)) return;
      if (GroupCallProtocol.shouldOffer(_local, peer) &&
          !connection.offered && !connection.remoteDescriptionSet) {
        connection.offered = true;
        try {
          final offer = await connection.pc.createOffer();
          if (!_isCurrent(generation, room.roomId) ||
              !identical(_peers[peer], connection)) return;
          final negotiation = ++connection.negotiation;
          await connection.pc.setLocalDescription(offer);
          if (!_isCurrent(generation, room.roomId) ||
              !identical(_peers[peer], connection)) return;
          await _send(peer, 'group-offer', {
            'sdp': offer.sdp,
            'sdpType': offer.type,
            'negotiationId': negotiation,
          });
        } catch (_) {
          connection.offered = false;
          rethrow;
        }
      }
    }
  }

  void _schedulePeerRecovery(String remote, _MeshPeer peer) {
    final room = _room;
    final generation = _generation;
    if (room == null || !isActive || !room.joined.contains(remote) ||
        !identical(_peers[remote], peer) || peer.retryTimer != null ||
        peer.retryCount >= 5 ||
        !GroupCallProtocol.shouldOffer(_local, remote)) return;
    final delay = Duration(seconds: 2 << peer.retryCount);
    peer.retryTimer = Timer(delay, () async {
      peer.retryTimer = null;
      if (!_isCurrent(generation, room.roomId) ||
          !identical(_peers[remote], peer) ||
          !_room!.joined.contains(remote) ||
          peer.connectionState ==
              RTCPeerConnectionState.RTCPeerConnectionStateConnected) return;
      peer.retryCount++;
      await _restartPeerIce(remote, peer);
      if (_isCurrent(generation, room.roomId) &&
          peer.connectionState !=
              RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _schedulePeerRecovery(remote, peer);
      }
    });
  }

  Future<void> _restartPeerIce(String remote, _MeshPeer peer) async {
    final room = _room;
    final generation = _generation;
    if (room == null || !isActive || !room.joined.contains(remote) ||
        !identical(_peers[remote], peer) || peer.restarting ||
        !peer.offered ||
        !GroupCallProtocol.shouldOffer(_local, remote)) return;
    peer.restarting = true;
    try {
      final offer = await peer.pc.createOffer({'iceRestart': true});
      if (!_isCurrent(generation, room.roomId) ||
          !identical(_peers[remote], peer)) return;
      final negotiation = ++peer.negotiation;
      await peer.pc.setLocalDescription(offer);
      if (!_isCurrent(generation, room.roomId) ||
          !identical(_peers[remote], peer)) return;
      peer.remoteDescriptionSet = false;
      await _send(remote, 'group-offer', {
        'sdp': offer.sdp,
        'sdpType': offer.type,
        'negotiationId': negotiation,
      });
    } catch (_) {
      debugEvent('GROUP_ICE_RESTART_FAILED');
    } finally {
      peer.restarting = false;
    }
  }

  Future<void> _receiveOffer(String remote, Map<String, dynamic> payload) async {
    // The lexical higher side is always the answerer. Never allow glare.
    if (GroupCallProtocol.shouldOffer(_local, remote)) return;
    final room = _room;
    if (room == null) return;
    final generation = _generation;
    final peer = await _ensurePeer(remote);
    bool current() => _isCurrent(generation, room.roomId) && identical(_peers[remote], peer);
    if (!current()) return;
    final negotiation = payload['negotiationId'];
    if (negotiation is! int || negotiation <= peer.remoteNegotiation) return;
    await peer.pc.setRemoteDescription(
      RTCSessionDescription(payload['sdp'] as String, 'offer'),
    );
    if (!current()) return;
    if (peer.videoSender == null) {
      final sender = await answerVideoSender(peer.pc);
      if (!current()) return;
      // A camera change may have completed while awaiting this offer.
      // Apply its committed state before publishing the answer.
      while (_cameraSwap != null) {
        await _cameraSwap!.future;
        if (!current()) return;
      }
      if (sender != null) {
        peer.videoSender = sender;
        if (_room!.localVideo) {
          final track = (_cameraCaptureStream ?? _localStream)
              ?.getVideoTracks().firstOrNull;
          if (track != null) {
            await sender.replaceTrack(track);
            if (!current()) return;
          }
        }
      }
    }
    peer.remoteDescriptionSet = true;
    await _flushEarlyIce(remote, peer);
    if (!current()) return;
    final answer = await peer.pc.createAnswer();
    if (!current()) return;
    await peer.pc.setLocalDescription(answer);
    if (!current()) return;
    await _send(remote, 'group-answer', {
      'sdp': answer.sdp,
      'sdpType': answer.type,
      'negotiationId': negotiation,
    });
    if (current()) peer.remoteNegotiation = negotiation;
  }

  Future<void> _receiveAnswer(String remote, Map<String, dynamic> payload) async {
    if (!GroupCallProtocol.shouldOffer(_local, remote)) return;
    final room = _room;
    if (room == null) return;
    final generation = _generation;
    final peer = _peers[remote] ?? await _creatingPeers[remote];
    if (!_isCurrent(generation, room.roomId) || !identical(_peers[remote], peer)) return;
    if (peer == null || peer.remoteDescriptionSet || !peer.offered ||
        payload['negotiationId'] != peer.negotiation) return;
    await peer.pc.setRemoteDescription(
      RTCSessionDescription(payload['sdp'] as String, 'answer'),
    );
    if (!_isCurrent(generation, room.roomId) || !identical(_peers[remote], peer)) return;
    peer.remoteDescriptionSet = true;
    await _flushEarlyIce(remote, peer);
  }

  Future<void> _receiveIce(String remote, Map<String, dynamic> payload) async {
    final raw = payload['candidate'] as Map;
    final candidate = RTCIceCandidate(
      raw['candidate'] as String,
      raw['sdpMid'] as String?,
      raw['sdpMLineIndex'] as int?,
    );
    final peer = _peers[remote];
    if (peer == null || !peer.remoteDescriptionSet) {
      final queue = _earlyIce.putIfAbsent(remote, () => []);
      final duplicate = queue.any((item) =>
          item.candidate == candidate.candidate &&
          item.sdpMid == candidate.sdpMid &&
          item.sdpMLineIndex == candidate.sdpMLineIndex);
      if (!duplicate && queue.length < 128) queue.add(candidate);
      return;
    }
    await peer.pc.addCandidate(candidate);
  }

  Future<void> _flushEarlyIce(String remote, _MeshPeer peer) async {
    final queue = _earlyIce.remove(remote) ?? <RTCIceCandidate>[];
    for (final candidate in queue) {
      if (!identical(_peers[remote], peer)) return;
      try {
        await peer.pc.addCandidate(candidate);
      } catch (_) {
        // A stale candidate must not block the remaining candidates.
      }
    }
  }

  Future<_MeshPeer> _ensurePeer(String nickname) {
    final existing = _peers[nickname];
    if (existing != null) return Future.value(existing);
    final generation = _generation;
    return _creatingPeers.putIfAbsent(nickname, () async {
      try {
        return await _createPeer(nickname);
      } finally {
        if (_generation == generation) _creatingPeers.remove(nickname);
      }
    });
  }

  Future<_MeshPeer> _createPeer(String nickname) async {
    final room = _room!;
    final generation = _generation;
    // A peer created during a swap must use the committed camera track.
    // Peers already being created are included in the swap below.
    final swap = _cameraSwap;
    if (swap != null) {
      await swap.future;
      if (!_isCurrent(generation, room.roomId)) {
        throw StateError('Expired group room');
      }
    }
    final config = _iceConfiguration;
    final audioStream = _localStream;
    if (config == null || audioStream == null || !isActive) {
      throw StateError('Group media is not initialized');
    }
    final pc = await createPeerConnection(config);
    final renderer = RTCVideoRenderer();
    try {
      await renderer.initialize();
      if (!_isCurrent(generation, room.roomId)) {
        throw StateError('Expired group room');
      }

      for (final track in audioStream.getAudioTracks()) {
        await pc.addTrack(track, audioStream);
      }
      if (!_isCurrent(generation, room.roomId)) {
        throw StateError('Expired group room');
      }
      final cameraTrack = _room!.localVideo
          ? (_cameraCaptureStream ?? audioStream).getVideoTracks().firstOrNull
          : null;
      RTCRtpSender? sender;
      if (cameraTrack != null) {
        sender = await pc.addTrack(cameraTrack, _cameraCaptureStream ?? audioStream);
      } else if (GroupCallProtocol.shouldOffer(_local, nickname)) {
        final transceiver = await pc.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv),
        );
        sender = transceiver.sender;
      }
      if (!_isCurrent(generation, room.roomId)) {
        throw StateError('Expired group room');
      }
      final peer = _MeshPeer(pc: pc, renderer: renderer, videoSender: sender);
      _peers[nickname] = peer;

      pc.onTrack = (event) {
        if (!_isCurrent(generation, room.roomId) ||
            !identical(_peers[nickname], peer) ||
            event.track.kind != 'video') return;
        if (event.streams.isNotEmpty) {
          renderer.srcObject = event.streams.first;
        } else {
          unawaited(_attachStreamlessVideo(peer, event.track, generation, room.roomId));
        }
      };
      pc.onIceCandidate = (candidate) {
        if (!_isCurrent(generation, room.roomId) ||
            !identical(_peers[nickname], peer)) return;
        unawaited(_send(nickname, 'group-ice', {
          'candidate': candidate.toMap(),
        }).catchError((Object error) {
          debugEvent('GROUP_ICE_SEND_FAILED');
        }));
      };
      pc.onConnectionState = (state) {
        if (!_isCurrent(generation, room.roomId) ||
            !identical(_peers[nickname], peer) ||
            !_room!.joined.contains(nickname)) return;
        if (peer.connectionState == state) return;
        peer.connectionState = state;
        final states = {..._room!.connectionStates};
        switch (state) {
          case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
            peer.retryTimer?.cancel();
            peer.retryTimer = null;
            peer.retryCount = 0;
            states[nickname] = GroupMemberCallState.connected;
            if (_directUpgradeRoomId == null ||
                _allMembersConnected(_room!.copyWith(connectionStates: states))) {
              _invitationTimeout?.cancel();
              _invitationTimeout = null;
            }
            break;
          case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
            states[nickname] = GroupMemberCallState.joining;
            break;
          case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
            states[nickname] = GroupMemberCallState.failed;
            break;
          default:
            return;
        }
        final hasConnected = states.values
            .any((value) => value == GroupMemberCallState.connected);
        _room = _room!.copyWith(
          connectionStates: states,
          phase: hasConnected ? GroupCallPhase.connected : GroupCallPhase.connecting,
        );
        _emit();
        _maybeFinishDirectUpgrade();
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          _schedulePeerRecovery(nickname, peer);
        }
      };
      return peer;
    } catch (_) {
      await pc.close();
      await renderer.dispose();
      rethrow;
    }
  }

  void _maybeFinishDirectUpgrade() {
    final room = _room;
    final roomId = _directUpgradeRoomId;
    if (_finishingDirectUpgrade || room == null || roomId == null ||
        room.roomId != roomId || !_allMembersConnected(room)) return;
    _finishingDirectUpgrade = true;
    unawaited(() async {
      try {
        final transferred = await onDirectUpgradeComplete(roomId);
        if (transferred && _room?.roomId == roomId &&
            _directUpgradeRoomId == roomId) {
          // The group mesh now owns the shared capture. CallService ends
          // its old peer connection but deliberately keeps these tracks alive.
          _ownsLocalMedia = true;
          _ownsCameraMedia = true;
          _directUpgradeRoomId = null;
          _emit();
        }
      } catch (_) {
        debugEvent('GROUP_DIRECT_UPGRADE_FINISH_FAILED');
      } finally {
        _finishingDirectUpgrade = false;
      }
    }());
  }

  Future<void> _attachStreamlessVideo(
    _MeshPeer peer,
    MediaStreamTrack track,
    int generation,
    String roomId,
  ) async {
    final stream = peer.syntheticVideoStream ??
        await createLocalMediaStream('group-video-$roomId-${track.id}');
    if (!_isCurrent(generation, roomId)) {
      if (peer.syntheticVideoStream == null) await stream.dispose();
      return;
    }
    if (!stream.getVideoTracks().any((item) => item.id == track.id)) {
      await stream.addTrack(track);
    }
    peer.syntheticVideoStream = stream;
    peer.renderer.srcObject = stream;
  }

  Future<void> _removePeer(String nickname) async {
    final peer = _peers.remove(nickname);
    _earlyIce.remove(nickname);
    _remoteMediaRevisions.remove(nickname);
    if (peer == null) return;
    await _disposePeer(peer);
  }

  Future<void> _disposePeer(_MeshPeer peer) async {
    peer.retryTimer?.cancel();
    peer.retryTimer = null;
    peer.renderer.srcObject = null;
    try { await peer.pc.close(); } catch (_) { /* Best effort. */ }
    try { await peer.syntheticVideoStream?.dispose(); } catch (_) { /* Best effort. */ }
    try { await peer.renderer.dispose(); } catch (_) { /* Best effort. */ }
  }

  // Mesh sends a separate encoded stream to each remote participant.
  // Keep capture modest on mobile, especially in four-member rooms.
  Map<String, dynamic> _groupVideoConstraints(int memberCount) => {
    'facingMode': 'user',
    'width': memberCount >= 4 ? 480 : 640,
    'height': memberCount >= 4 ? 360 : 480,
    'frameRate': memberCount >= 4 ? 15 : 24,
  };

  Future<void> _prepareMedia(bool video) async {
    final generation = _generation;
    final room = _room!;
    final roomId = room.roomId;
    final relayOnly = await CallPrivacy().readEnabled();
    if (!_isCurrent(generation, roomId)) return;
    final allowed = await _membershipStillMatches(room);
    if (!_isCurrent(generation, roomId)) return;
    if (!allowed) throw CallSetupIssue.retry;
    final directPeer = hasDirectCall()
        ? GroupCallProtocol.normalize(activeDirectPeer() ?? '')
        : '';
    if (_directUpgradeRoomId == roomId) {
      if (directPeer.isEmpty || !room.members.contains(directPeer) ||
          _pendingDirectMicrophone == null ||
          _pendingDirectMicrophone != activeDirectMicrophone?.call()) {
        throw CallSetupIssue.retry;
      }
      final shared = await prepareDirectMedia(video: video);
      if (!_isCurrent(generation, roomId)) return;
      if (_pendingDirectMicrophone != activeDirectMicrophone?.call()) {
        throw CallSetupIssue.retry;
      }
      if (shared == null) {
        throw StateError('Active call media could not be shared');
      }
      _localStream = shared.audioStream;
      _cameraCaptureStream = video ? shared.videoStream : null;
      _ownsLocalMedia = false;
      _ownsCameraMedia = false;
      if (video) {
        _localRenderer?.srcObject = shared.videoStream ?? shared.audioStream;
      }
    } else {
      final stream = await _captureMedia({
        'audio': true,
        'video': video
            ? _groupVideoConstraints(room.members.length)
            : false,
      });
      if (!_isCurrent(generation, roomId)) {
        await stream.dispose();
        return;
      }
      _localStream = stream;
      _cameraCaptureStream = null;
      _ownsLocalMedia = true;
      _ownsCameraMedia = true;
      if (video) _localRenderer?.srcObject = stream;
    }
    // An early tap can precede permission approval or capture. A borrowed
    // 1:1 stream also carries the previous mute state. Never unmute it by
    // default when the group takes over.
    _microphone.attach(_localStream!);
    _pendingDirectMicrophone = null;
    _emit();
    final identity = await sessionManager.identityStore.getIdentityKeyPair();
    final registrationId =
        await sessionManager.identityStore.getLocalRegistrationId();
    if (!_isCurrent(generation, roomId)) return;
    final challenge = await directory.getTurnChallenge(
      nickname: _local, deviceId: 1, registrationId: registrationId,
    );
    if (!_isCurrent(generation, roomId)) return;
    final message = DirectoryClient.buildTurnAuthMessage(
      nickname: _local, deviceId: 1,
      registrationId: registrationId, challenge: challenge,
    );
    final signature = Curve.calculateSignature(
      identity.getPrivateKey(), Uint8List.fromList(utf8.encode(message)),
    );
    final response = await directory.getTurnCredentials(
      nickname: _local, deviceId: 1,
      registrationId: registrationId,
      challenge: challenge, signature: base64Encode(signature),
    );
    if (!_isCurrent(generation, roomId)) return;
    // The credential exchange may also outlive the original roster.
    if (!await _membershipStillMatches(room)) throw CallSetupIssue.retry;
    if (!_isCurrent(generation, roomId)) return;
    if (response['iceServers'] is! List ||
        (response['iceServers'] as List).isEmpty) {
      throw StateError('No TURN credentials for group call');
    }
    final servers = response['iceServers'] as List;
    // Do not accept malformed or non-ICE URLs from the credential endpoint.
    final validated = <Map<String, dynamic>>[];
    for (final entry in servers) {
      if (entry is! Map) throw StateError('Invalid ICE configuration');
      final rawUrls = entry['urls'];
      final urls = rawUrls is String ? [rawUrls] : rawUrls;
      if (urls is! List || urls.isEmpty ||
          urls.any((url) => url is! String ||
              !RegExp(r'^(stun|stuns|turn|turns):[^\s]+$',
                  caseSensitive: false).hasMatch(url))) {
        throw StateError('Invalid ICE server URL');
      }
      validated.add(Map<String, dynamic>.from(entry));
    }
    _iceConfiguration = CallPrivacy.iceConfiguration(
      validated, relayOnly: relayOnly,
    );
  }

  Future<bool> _canSend(GroupCallRoom room, int generation) async =>
      _isCurrent(generation, room.roomId) &&
      await _membershipStillMatches(room) &&
      _isCurrent(generation, room.roomId);

  Future<void> _send(String recipient, String type,
      [Map<String, dynamic> fields = const {}]) async {
    final room = _room;
    if (room == null) return;
    final recipientName = GroupCallProtocol.normalize(recipient);
    if (!room.members.contains(recipientName) || recipientName == _local) {
      throw StateError('Unauthorized group call recipient');
    }
    final outgoing = _iceConfiguration?['iceTransportPolicy'] == 'relay'
        ? CallPrivacy.protectOutgoing(fields)
        : fields;
    if (outgoing == null) return;
    final generation = _generation;
    if (!await _canSend(room, generation)) {
      throw StateError('Group call roster changed');
    }
    final identity = await sessionManager.identityStore.getIdentityKeyPair();
    if (!_isCurrent(generation, room.roomId)) return;
    final payload = <String, dynamic>{
      ...outgoing,
      'type': type,
      'roomId': room.roomId,
      'membersDigest': room.membersDigest,
      'callId': room.roomId,
      'chatId': room.chatId,
      'kind': room.video ? 'video' : 'voice',
      'sentAt': DateTime.now().millisecondsSinceEpoch,
      'recipient': recipientName,
    };
    final signature = CallSignalAuthenticator.sign(
      identityKeyPair: identity,
      recipient: recipientName,
      payload: payload,
    );
    await relay.sendCallSignal(
      recipient: recipientName,
      stillAllowed: () => _canSend(room, generation),
      plaintext: Uint8List.fromList(utf8.encode(
        'STELLAR_CALL_V1:${jsonEncode({
          ...payload, 'signature': base64Encode(signature),
        })}',
      )),
    );
  }

  Future<void> toggleMute(bool muted) async {
    if (!isActive) return;
    if (_pendingDirectMicrophone != null &&
        _pendingDirectMicrophone != activeDirectMicrophone?.call()) return;
    _liveMicrophone.setMuted(muted);
    _emit();
  }

  Future<void> setSpeakerphone(bool enabled) => Helper.setSpeakerphoneOn(enabled);

  Future<void> switchCamera() async {
    final track = (_cameraCaptureStream ?? _localStream)
        ?.getVideoTracks().firstOrNull;
    if (track != null) await Helper.switchCamera(track);
  }

  Future<void> setVideoEnabled(bool enabled) async {
    final room = _room;
    if (room == null || !canSwitchVideo || _changingVideo) return;
    if (room.localVideo == enabled) return;
    _changingVideo = true;
    final generation = _generation;
    MediaStream? newCapture;
    Completer<void>? swap;
    void finishSwap() {
      if (identical(_cameraSwap, swap)) _cameraSwap = null;
      swap?.complete();
      swap = null;
    }

    try {
      if (enabled) {
        final granted = await requestCallPermissions(video: true);
        if (!_isCurrent(generation, room.roomId)) return;
        if (!granted) throw StateError('Camera permission was denied');
        newCapture = await _captureMedia({
          'audio': false,
          'video': _groupVideoConstraints(room.members.length),
        });
        if (!_isCurrent(generation, room.roomId)) {
          return;
        }
      }
      // Snapshot before installing the gate: only later peers wait for us.
      final pending = _creatingPeers.values.toList();
      _cameraSwap = swap = Completer<void>();
      for (final creating in pending) {
        try {
          await creating;
        } catch (_) {
          // The failed peer is not in the mesh. Presence will retry it.
        }
        if (!_isCurrent(generation, room.roomId)) return;
      }
      final newTrack = enabled ? newCapture!.getVideoTracks().first : null;
      final previousTrack = (_cameraCaptureStream ?? _localStream)
          ?.getVideoTracks().firstOrNull;
      final updated = <RTCRtpSender>[];
      try {
        for (final peer in _peers.values.toList()) {
          if (!_isCurrent(generation, room.roomId)) break;
          // An answerer waiting for its first offer has no sender yet.
          // _receiveOffer will pick up the committed camera after this swap.
          final sender = peer.videoSender;
          if (sender == null) continue;
          await sender.replaceTrack(newTrack);
          updated.add(sender);
        }
      } catch (_) {
        for (final sender in updated) {
          try { await sender.replaceTrack(previousTrack); } catch (_) { /* Recover in next transition. */ }
        }
        rethrow;
      }
      if (!_isCurrent(generation, room.roomId)) {
        return;
      }

      final oldCapture = _cameraCaptureStream;
      _cameraCaptureStream = newCapture;
      _room = _room!.copyWith(localVideo: enabled);
      finishSwap();
      unawaited(_groupForeground('startGroupForeground', room.roomId,
          video: enabled));
      try {
        _localRenderer?.srcObject = enabled ? (newCapture ?? _localStream) : null;
      } catch (_) {
        // The screen may already have disposed its preview.
        debugEvent('GROUP_CAMERA_PREVIEW_FAILED');
      }
      _emit();
      var cameraReleased = true;
      if (!enabled || oldCapture != null) {
        cameraReleased = await releaseCallCamera(
          localStream: _localStream,
          cameraStream: oldCapture,
        );
      }
      if (!_isCurrent(generation, room.roomId)) return;
      final revision = ++_mediaRevision;
      for (final remote in _room!.joined.toList()) {
        if (!_isCurrent(generation, room.roomId)) return;
        if (remote == _local) continue;
        try {
          await _send(remote, 'group-media', {
            'videoEnabled': enabled, 'mediaRevision': revision,
          });
        } catch (_) {
          debugEvent('GROUP_MEDIA_ANNOUNCE_FAILED');
        }
      }
      if (!cameraReleased && _isCurrent(generation, room.roomId)) {
        throw StateError('Could not release camera');
      }
    } finally {
      finishSwap();
      if (newCapture != null && !identical(_cameraCaptureStream, newCapture)) {
        try { await newCapture.dispose(); } catch (_) { /* Best effort. */ }
      }
      if (_isCurrent(generation, room.roomId)) _changingVideo = false;
    }
  }

  Future<void> leaveRoom() async {
    final room = _room;
    if (room == null) return;
    final generation = _generation;
    if (room.phase == GroupCallPhase.ringing) {
      await declineInvitation();
      return;
    }
    final isInviter = room.inviter == _local;
    if (isInviter) {
      _recordHistoryEvent(
        room,
        phase: 'ended',
        outcome: room.connectedPeers > 0 ? 'completed' : 'cancelled',
      );
    }
    if (room.phase != GroupCallPhase.ringing) {
      for (final remote in room.members) {
        if (!_isCurrent(generation, room.roomId)) return;
        if (remote == _local) continue;
        try {
          await _send(remote, isInviter ? 'group-cancel' : 'group-leave')
              .timeout(const Duration(seconds: 2));
        } catch (_) { /* Local teardown is unconditional. */ }
      }
    }
    if (_isCurrent(generation, room.roomId)) await _closeRoom(room.roomId);
  }

  Future<void> _closeRoom(String roomId) async {
    if (_room?.roomId != roomId) return;
    ++_generation;
    if (_room?.phase != GroupCallPhase.ringing) {
      unawaited(_groupForeground('stopGroupForeground', roomId));
    }
    unawaited(_nativeInvitation('dismissInvitation', roomId));
    _invitationTimeout?.cancel();
    _invitationTimeout = null;
    _presenceTimer?.cancel();
    _presenceTimer = null;
    _incomingSentAt = null;
    // The direct call still owns its controller on a failed upgrade.
    _pendingDirectMicrophone = null;
    _microphone.detach();
    _microphone = CallMicrophone();
    _cameraSwap = null;
    _mediaReady = false;
    _changingVideo = false;
    _room = null;
    if (_directUpgradeRoomId == roomId) _directUpgradeRoomId = null;
    _finishingDirectUpgrade = false;
    _iceConfiguration = null;
    _earlyIce.clear();
    _remoteMediaRevisions.clear();
    _mediaRevision = 0;
    _historyEvents.clear();
    _historyTerminalRecorded = false;
    final peers = _peers.values.toList();
    _peers.clear();
    _creatingPeers.clear();
    _localRenderer?.srcObject = null;
    final capture = _cameraCaptureStream;
    final stream = _localStream;
    _cameraCaptureStream = null;
    _localStream = null;
    _emit();
    await Future.wait(peers.map(_disposePeer));
    if (_ownsCameraMedia && capture != null &&
        !identical(capture, stream)) {
      try { await capture.dispose(); } catch (_) { /* Best effort. */ }
    }
    if (_ownsLocalMedia && stream != null) {
      try { await stream.dispose(); } catch (_) { /* Best effort. */ }
    }
    _ownsLocalMedia = true;
    _ownsCameraMedia = true;
  }

  Future<void> dispose() async {
    _disposed = true;
    _cancelledGroupRooms.clear();
    for (final timer in _historyRetryTimers.values) {
      timer.cancel();
    }
    _historyRetryTimers.clear();
    _nativeGroupCalls.setMethodCallHandler(null);
    await _subscription?.cancel();
    final room = _room;
    if (room != null) await _closeRoom(room.roomId);
    await _roomController.close();
  }
}

class _MeshPeer {
  _MeshPeer({
    required this.pc,
    required this.renderer,
    required this.videoSender,
  });
  final RTCPeerConnection pc;
  final RTCVideoRenderer renderer;
  RTCRtpSender? videoSender;
  MediaStream? syntheticVideoStream;
  RTCPeerConnectionState? connectionState;
  Timer? retryTimer;
  int retryCount = 0;
  bool restarting = false;
  int negotiation = 0;
  int remoteNegotiation = 0;
  bool offered = false;
  bool remoteDescriptionSet = false;
}

class _CancelledGroupRoom {
  const _CancelledGroupRoom({
    required this.inviter,
    required this.chatId,
    required this.membersDigest,
    required this.expiresAt,
  });

  final String inviter;
  final String chatId;
  final String membersDigest;
  final DateTime expiresAt;
}
