import 'dart:async';
import 'dart:math';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../domain/models/call_session.dart';
import '../../domain/models/call_event.dart';
import '../windows/windows_call_timing.dart';
import 'call_media_state.dart';
import 'call_compatibility.dart';
import 'pending_incoming_call_gate.dart';
import 'pending_call_platform_actions.dart';
import 'call_platform_bridge.dart';
import 'call_service.dart';
import 'call_signal_router.dart';
import '../security/debug_event.dart';

class CallCoordinator {
  final CheckCallPeers checkCallPeers;

  CallCoordinator({
    required this.checkCallPeers,
    required CallSignalRouter signalRouter,
    required CallService callService,
    required CallPlatformBridge platformBridge,
    this.onCallHistoryEvent,
    this.isBlocked,
    this.resolveDirectChat,
    this.isGroupCallActive,
    this.groupUpgradeRoomForPeer,
    this.isGroupUpgradeReady,
  })  : _signalRouter = signalRouter,
        _callService = callService,
        _platformBridge = platformBridge;

  final Future<String?> Function(String peer)? resolveDirectChat;
  final Future<bool> Function(String peer)? isBlocked;
  final CallSignalRouter _signalRouter;
  final CallService _callService;
  final CallPlatformBridge _platformBridge;
  final bool Function()? isGroupCallActive;
  final String? Function(String peer)? groupUpgradeRoomForPeer;
  final bool Function(String roomId)? isGroupUpgradeReady;
  String? _groupUpgradeCompletingRoomId;
  String? _groupUpgradeReadyRoomId;
  bool _groupUpgradeLocalReady = false;
  bool _groupUpgradeRemoteReady = false;
  Completer<void>? _groupUpgradePeerReady;

  void _stopCallAudio(String? callId) {
    if (callId == null || callId.isEmpty) return;
    unawaited(_platformBridge.stopCallRingtone(callId));
  }

  final Future<void> Function(CallEventPayload event)? onCallHistoryEvent;
  final Set<String> _historyStartedCallIds = <String>{};
  final Set<String> _historyAnsweredCallIds = <String>{};
  final Set<String> _historyTerminalCallIds = <String>{};
  final Set<String> _historyInFlightKeys = <String>{};
  final Map<String, Timer> _historyRetryTimers = <String, Timer>{};
  final Map<String, int> _historyRetryAttempts = <String, int>{};
  bool _disposed = false;

  StreamSubscription<CallSignal>? _subscription;
  Timer? _ringTimeout;
  Timer? _disconnectGraceTimeout;
  Timer? _iceRestartRetryTimer;
  Timer? _outgoingRingTimeout;
  Timer? _connectionTimeout;
  String? _connectionTimeoutCallId;

  CallSession? _activeSession;
  CallMicrophone _microphone = CallMicrophone();
  int _cameraRequest = 0;

  // A tap can precede renderer initialization and the outgoing peer checks.
  // Unrelated or stale screens must never control a replacement call.
  CallMicrophone microphoneFor(String chatId, CallKind kind) {
    final session = _activeSession;
    if (session != null && !session.isTerminal &&
        session.localChatId == chatId && session.kind == kind) {
      return _microphone;
    }
    return CallMicrophone();
  }

  bool _activeCallIsOutgoing = false;
  CallSignal? _lastSignal;
  // Keep the authenticated incoming offer separate from subsequent signals.
  // Answer must always consume the offer even if another valid signal arrives
  // while the call is ringing or WebRTC is still being initialized.
  CallSignal? _incomingOfferSignal;
  final PendingCallPlatformActions _pendingPlatformActions =
      PendingCallPlatformActions();
  final Set<String> _answeringCallIds = <String>{};
  final PendingIncomingCallGate _pendingIncomingCallGate =
      PendingIncomingCallGate();
  final List<CallSignal> _pendingIncomingIceSignals = [];
  final List<CallSignal> _pendingIncomingMediaSignals = [];
  final Map<String, List<CallSignal>> _pendingPreOfferIceSignals = {};

  static const int _maxPendingPreOfferIceSignals = 128;
  static const Duration _reconnectGraceDuration = Duration(seconds: 30);
  static const int _maxRestartAttempts = 3;
  static const Duration _callStartTimeout = Duration(seconds: 30);
  static const Duration _connectionTimeoutDuration = Duration(seconds: 30);
  static const Duration _outgoingRingDuration = Duration(seconds: 45);

  final StreamController<CallSession?> _sessionController =
      StreamController<CallSession?>.broadcast();

  Stream<CallSession?> get sessionStream => _sessionController.stream;

  CallSession? get activeSession => _activeSession;
  CallSignal? get lastSignal => _lastSignal;
  CallSignal? get incomingOffer => _incomingOfferSignal;

  void attachRenderers({
    RTCVideoRenderer? local,
    RTCVideoRenderer? remote,
  }) {
    _callService.attachRenderers(
      local: local,
      remote: remote,
    );
  }

  void detachRenderers({
    RTCVideoRenderer? local,
    RTCVideoRenderer? remote,
  }) {
    _callService.detachRenderers(local: local, remote: remote);
  }

  void _handleRemoteVideoChanged(bool enabled) {
    final session = _activeSession;
    if (session == null ||
        session.callId != _callService.callId ||
        session.state == CallState.ended ||
        session.state == CallState.failed) return;
    _activeSession = session.copyWith(remoteVideoEnabled: enabled);
    _sessionController.add(_activeSession);
  }

  void _handleConnectionState(RTCPeerConnectionState state) {
    final session = _activeSession;
    if (_disposed || session == null || session.isTerminal) {
      return;
    }

    final remote = session.remoteNickname?.trim().toLowerCase();
    if ((state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) &&
        remote != null && remote.isNotEmpty) {
      final readyRoom = groupUpgradeRoomForPeer?.call(remote);
      if (readyRoom != null && isGroupUpgradeReady?.call(readyRoom) == true) {
        unawaited(completeGroupUpgrade(readyRoom));
        return;
      }
    }

    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        _cancelConnectionTimeout();
        // Ignore late connection events after this call has ended or failed.
        if (session.state == CallState.failed ||
            session.state == CallState.ended) {
          break;
        }
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = null;
        _outgoingRingTimeout?.cancel();
        _outgoingRingTimeout = null;
        _stopCallAudio(session.callId);
        _activeSession = session.copyWith(
          state: CallState.connected,
          connectedAt: session.connectedAt ?? DateTime.now(),
        );
        _sessionController.add(_activeSession);
        break;

      case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
        // Keep the reconnecting label visible while WebRTC retries ICE.
        if (session.state == CallState.connecting ||
            session.state == CallState.answering) {
          _startConnectionTimeout(session);
        }
        break;

      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        if (session.state == CallState.connected ||
            session.state == CallState.connecting ||
            session.state == CallState.answering ||
            session.state == CallState.reconnecting) {
          _beginReconnectGrace(session, 'disconnected');
        }
        break;

      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        // A previously established call may recover after a short network
        // outage. Preserve it during the same bounded reconnect window.
        if (session.connectedAt != null) {
          _cancelConnectionTimeout();
          _beginReconnectGrace(session, 'failed');
          break;
        }
        _connectionTimeout?.cancel();
        _connectionTimeout = null;
        _stopCallAudio(session.callId);
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        _publishHistory(session, phase: 'ended', outcome: 'failed');
        _activeSession = session.copyWith(
          state: CallState.failed,
        );
        _sessionController.add(_activeSession);

        final remoteNickname = session.remoteNickname;
        if (remoteNickname != null && remoteNickname.isNotEmpty) {
          unawaited(_callService.endForRemote(remoteNickname).catchError(
            (Object error) => debugEvent('CALL_FAILED_CLEANUP'),
          ));
        } else {
          unawaited(_callService.end());
        }

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingIncomingIceSignals.clear();
        _sessionController.add(null);
        break;

      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = null;
        _connectionTimeout?.cancel();
        _connectionTimeout = null;
        _stopCallAudio(session.callId);
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        // The peer connection is already closed here. Do not call
        // CallService.end() again because that would duplicate cleanup.
        if (session.state != CallState.failed &&
            session.state != CallState.ended) {
          _activeSession = session.copyWith(
            state: CallState.ended,
          );
          _sessionController.add(_activeSession);
        }

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingIncomingIceSignals.clear();
        _sessionController.add(null);
        break;

      default:
        break;
    }
  }

  void _beginReconnectGrace(CallSession session, String reason) {
    if (session.state != CallState.reconnecting) {
      _activeSession = session.copyWith(state: CallState.reconnecting);
      _sessionController.add(_activeSession);
    }

    // A repeated event must never reset the deadline or the attempt budget.
    if (_disconnectGraceTimeout != null) return;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _cancelConnectionTimeout();
    final callId = session.callId;
    debugEvent('CALL_RECONNECTING');
    _disconnectGraceTimeout = Timer(_reconnectGraceDuration, () {
      unawaited(_expireDisconnectedCall(callId));
    });
    _scheduleIceRestartRetry(callId);
  }

  void _scheduleIceRestartRetry(String callId) {
    final window = _disconnectGraceTimeout;
    if (window == null || _iceRestartRetryTimer != null) return;
    var attempts = 0;

    Future<void> attempt() async {
      final session = _activeSession;
      if (_disposed || !identical(_disconnectGraceTimeout, window) ||
          session == null || session.callId != callId ||
          session.state != CallState.reconnecting) return;
      final remote = session.remoteNickname;
      if (remote == null || remote.trim().isEmpty) return;
      attempts++;
      try {
        if (_activeCallIsOutgoing) {
          await _callService.startIceRestart(remoteNickname: remote);
        } else {
          await _callService.sendIceRestartRequest(remoteNickname: remote);
        }
      } catch (_) {
        debugEvent('CALL_ICE_RESTART_ATTEMPT_FAILED');
      }

      // A slow completion may be from an earlier outage of the SAME call.
      // Never replace or clear another window's timer.
      final current = _activeSession;
      if (!_disposed && identical(_disconnectGraceTimeout, window) &&
          current?.callId == callId &&
          current?.state == CallState.reconnecting &&
          attempts < _maxRestartAttempts) {
        _iceRestartRetryTimer = Timer(
          const Duration(seconds: 9),
          () => unawaited(attempt()),
        );
      }
    }

    _iceRestartRetryTimer = Timer(Duration.zero, () => unawaited(attempt()));
  }

  void _startConnectionTimeout(CallSession session) {
    if (_connectionTimeout != null &&
        _connectionTimeoutCallId == session.callId) {
      return;
    }
    _cancelConnectionTimeout();
    final callId = session.callId;
    _connectionTimeoutCallId = callId;
    _connectionTimeout = Timer(_connectionTimeoutDuration, () {
      unawaited(_expireConnectionTimeout(callId));
    });
  }

  void _cancelConnectionTimeout() {
    _connectionTimeout?.cancel();
    _connectionTimeout = null;
    _connectionTimeoutCallId = null;
  }

  Future<void> _expireConnectionTimeout(String callId) async {
    final session = _activeSession;
    if (session == null ||
        session.callId != callId ||
        (session.state != CallState.connecting &&
            session.state != CallState.answering)) {
      return;
    }

    _connectionTimeout = null;
    _connectionTimeoutCallId = null;
    _stopCallAudio(callId);
    debugEvent('CALL_CONNECT_TIMEOUT');
    _publishHistory(session, phase: 'ended', outcome: 'failed');
    _activeSession = session.copyWith(state: CallState.failed);
    _sessionController.add(_activeSession);

    try {
      final remote = session.remoteNickname;
      if (remote != null && remote.isNotEmpty) {
        await _callService.endForRemote(remote)
            .timeout(const Duration(seconds: 3));
      } else {
        await _callService.end();
      }
    } catch (_) {
      debugEvent('CALL_CONNECT_TIMEOUT_CLEANUP');
    }

    if (_disposed || _activeSession?.callId != callId) return;
    _activeSession = null;
    _activeCallIsOutgoing = false;
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _pendingPlatformActions.remove(callId);
    _pendingIncomingIceSignals.clear();
    _pendingPreOfferIceSignals.remove(callId);
    _answeringCallIds.remove(callId);
    _sessionController.add(null);
  }

  Future<void> _expireDisconnectedCall(String callId) async {
    final session = _activeSession;

    if (session == null ||
        session.callId != callId ||
        session.state != CallState.reconnecting) {
      return;
    }

    _disconnectGraceTimeout = null;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _cancelConnectionTimeout();
    _stopCallAudio(callId);
    debugEvent('CALL_DISCONNECTED_TIMEOUT');

    _publishHistory(session, phase: 'ended', outcome: 'failed');
    _activeSession = session.copyWith(state: CallState.failed);
    _sessionController.add(_activeSession);

    try {
      final remote = session.remoteNickname;
      if (remote != null && remote.isNotEmpty) {
        await _callService.endForRemote(remote).timeout(const Duration(seconds: 4));
      } else {
        await _callService.end(expectedCallId: callId).timeout(const Duration(seconds: 4));
      }
    } catch (_) {
      debugEvent('CALL_DISCONNECTED_CLEANUP_FAILED');
      if (!_disposed && _activeSession?.callId == callId) {
        unawaited(_callService.end(expectedCallId: callId).catchError(
          (Object error) => debugEvent('CALL_RELEASE_FAILED'),
        ));
      }
    }

    // A delayed cleanup must never clear a replacement call.
    if (_disposed || _activeSession?.callId != callId) return;

    _activeSession = null;
    _activeCallIsOutgoing = false;
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _pendingPlatformActions.remove(callId);
    _pendingIncomingIceSignals.clear();
    _pendingPreOfferIceSignals.remove(callId);
    _sessionController.add(null);
  }

  Future<void> startOutgoing({
    CallMicrophone? microphone,
    bool Function()? stillRequested,
    required String remoteNickname,
    required String chatId,
    required bool video,
  }) async {
    if (_activeSession != null) {
      throw StateError('Another call is already active');
    }

    if (isBlocked != null && await isBlocked!(remoteNickname)) {
      throw CallSetupIssue.blocked;
    }
    await checkCallPeers([remoteNickname]);
    if (_disposed || stillRequested?.call() == false) return;
    if (_activeSession != null || isGroupCallActive?.call() == true) {
      throw StateError('Call changed while checking compatibility');
    }
    if (!await _platformBridge.requestCallPermissions(video: video)) {
      throw StateError('Microphone and camera permission are required for this call');
    }
    if (stillRequested?.call() == false) return;
    // Special access is opt-in from Settings. Outgoing calls do not need it.
    if (_disposed || _activeSession != null || isGroupCallActive?.call() == true) {
      throw StateError('Call superseded while requesting permissions');
    }
    _ringTimeout?.cancel();
    _disconnectGraceTimeout?.cancel();
    _disconnectGraceTimeout = null;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _outgoingRingTimeout?.cancel();
    _outgoingRingTimeout = null;
    _connectionTimeout?.cancel();
    _connectionTimeout = null;

    final callId = _generateCallId();

    ++_cameraRequest;
    _microphone = microphone ?? CallMicrophone();
    _activeSession = CallSession(
      callId: callId,
      chatId: chatId,
      localChatId: chatId,
      kind: video ? CallKind.video : CallKind.voice,
      state: CallState.ringing,
      remoteNickname: remoteNickname,
      localVideoEnabled: video,
      remoteVideoEnabled: video,
    );
    _activeCallIsOutgoing = true;

    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _sessionController.add(_activeSession);
    _publishHistory(_activeSession!, phase: 'started');

    // Start local ringback and the overall no-answer timer immediately.
    // WebRTC setup time is included in the outgoing call deadline.
    unawaited(_platformBridge.startOutgoingRingback(callId));
    _outgoingRingTimeout = Timer(_outgoingRingDuration, () {
      unawaited(_expireOutgoingCall(callId));
    });

    try {
      await _callService.start(
        remoteNickname: remoteNickname,
        direction: CallDirection.outgoing,
        microphone: _microphone,
        video: video,
        callId: callId,
        chatId: chatId,
      ).timeout(_callStartTimeout);

    } catch (_) {
      // A failed older start must not tear down a newer call.
      if (_activeSession?.callId == callId) {
        _stopCallAudio(callId);
        _outgoingRingTimeout?.cancel();
        _outgoingRingTimeout = null;
        _publishHistory(
          _activeSession!,
          phase: 'ended',
          outcome: 'failed',
        );
        try {
          await _callService.end();
        } catch (_) {
          debugEvent('CALL_OUTGOING_CLEANUP_FAILED');
        }

        if (_activeSession?.callId == callId) {
          _activeSession = null;
          _activeCallIsOutgoing = false;
          _lastSignal = null;
          _incomingOfferSignal = null;
          _pendingIncomingMediaSignals.clear();          _pendingPlatformActions.remove(callId);
          _pendingIncomingIceSignals.clear();
          _pendingPreOfferIceSignals.remove(callId);
          _sessionController.add(null);
        }
      }
      rethrow;
    }
  }

  Future<void> _expireOutgoingCall(String callId) async {
    final session = _activeSession;

    if (session == null ||
        session.callId != callId ||
        session.state != CallState.ringing) {
      return;
    }

    _outgoingRingTimeout = null;
    _stopCallAudio(callId);

    debugEvent('CALL_OUTGOING_NO_ANSWER');

    _publishHistory(
      session,
      phase: 'ended',
      outcome: 'no_answer',
    );

    _activeSession = session.copyWith(state: CallState.ended);
    _sessionController.add(_activeSession);

    try {
      final remote = session.remoteNickname;
      if (remote != null && remote.isNotEmpty) {
        await _callService
            .endForRemote(remote)
            .timeout(const Duration(seconds: 3));
      } else {
        await _callService.end();
      }
    } catch (_) {
      debugEvent('CALL_OUTGOING_TIMEOUT_CLEANUP');
      // Avoid closing a replacement call after timeout.
      if (_activeSession?.callId == callId) {
        await _callService.end(expectedCallId: callId);
      }
    }

    if (_disposed || _activeSession?.callId != callId) return;

    _activeSession = null;
    _activeCallIsOutgoing = false;
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _pendingPlatformActions.remove(callId);
    _pendingIncomingIceSignals.clear();
    _pendingPreOfferIceSignals.remove(callId);
    _sessionController.add(null);
  }

  String _generateCallId() {
    final random = Random.secure();

    final bytes = List<int>.generate(16, (_) => random.nextInt(256));

    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  void _publishHistory(
    CallSession session, {
    required String phase,
    String? outcome,
  }) {
    final callback = onCallHistoryEvent;
    if (callback == null || _disposed) return;

    final terminal = phase == 'ended';
    final seen = switch (phase) {
      'started' => _historyStartedCallIds,
      'answered' => _historyAnsweredCallIds,
      'ended' => _historyTerminalCallIds,
      _ => throw ArgumentError.value(phase, 'phase'),
    };

    final eventKey = '$phase:${session.callId}';

    if (seen.contains(session.callId) ||
        !_historyInFlightKeys.add(eventKey)) {
      return;
    }

    int? durationSeconds;
    if (terminal && session.connectedAt != null) {
      durationSeconds = DateTime.now()
          .difference(session.connectedAt!)
          .inSeconds
          .clamp(0, 604800)
          .toInt();
    }

    final event = CallEventPayload(
      callId: session.callId,
      chatId: session.localChatId,
      phase: phase,
      kind: session.kind == CallKind.video ? 'video' : 'voice',
      outcome: outcome,
      durationSeconds: durationSeconds,
      remoteNickname: session.remoteNickname,
    );

    unawaited(
      _attemptHistoryDelivery(
        event: event,
        eventKey: eventKey,
        callId: session.callId,
        seen: seen,
        callback: callback,
      ),
    );
  }

  Future<void> _attemptHistoryDelivery({
    required CallEventPayload event,
    required String eventKey,
    required String callId,
    required Set<String> seen,
    required Future<void> Function(CallEventPayload event) callback,
  }) async {
    if (_disposed) {
      _historyInFlightKeys.remove(eventKey);
      return;
    }

    try {
      await callback(event);

      // Mark the event as handled only after local persistence succeeds.
      seen.add(callId);
      while (seen.length > 256) {
        seen.remove(seen.first);
      }

      _historyRetryTimers.remove(eventKey)?.cancel();
      _historyRetryAttempts.remove(eventKey);
      _historyInFlightKeys.remove(eventKey);

      debugEvent('CALL_HISTORY_EVENT_PERSISTED');
    } catch (_) {
      if (_disposed) {
        _historyInFlightKeys.remove(eventKey);
        return;
      }

      final attempt =
          (_historyRetryAttempts[eventKey] ?? 0) + 1;
      _historyRetryAttempts[eventKey] = attempt;

      final exponent = (attempt - 1).clamp(0, 6).toInt();
      final delaySeconds = min(300, 5 * (1 << exponent));

      debugEvent('CALL_HISTORY_EVENT_RETRY');

      _historyRetryTimers[eventKey]?.cancel();
      _historyRetryTimers[eventKey] = Timer(
        Duration(seconds: delaySeconds),
        () {
          _historyRetryTimers.remove(eventKey);
          unawaited(
            _attemptHistoryDelivery(
              event: event,
              eventKey: eventKey,
              callId: callId,
              seen: seen,
              callback: callback,
            ),
          );
        },
      );
    }
  }

  Future<void> endActiveCall({String? expectedCallId}) async {
    final current = _activeSession;
    if (current == null || current.isTerminal ||
        (expectedCallId != null && expectedCallId != current.callId)) return;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _connectionTimeout?.cancel();
    _connectionTimeout = null;
    _ringTimeout?.cancel();
    _disconnectGraceTimeout?.cancel();
    _disconnectGraceTimeout = null;
    _outgoingRingTimeout?.cancel();
    _outgoingRingTimeout = null;

    final session = _activeSession;
    if (session != null) {
      _stopCallAudio(session.callId);
      _publishHistory(
        session,
        phase: 'ended',
        outcome: session.connectedAt != null ? 'completed' : 'cancelled',
      );
      _activeSession = session.copyWith(
        state: CallState.ended,
      );
      _sessionController.add(_activeSession);
    }

    final remoteNickname = session?.remoteNickname;
    try {
      if (remoteNickname != null && remoteNickname.isNotEmpty) {
        await _callService.endForRemote(remoteNickname);
      } else {
        await _callService.end(expectedCallId: current.callId);
      }
    } catch (_) {
      debugEvent('CALL_LOCAL_END_FAILED');
      try {
        await _callService.end(expectedCallId: current.callId);
      } catch (_) {
        // Still release the UI after a native teardown error.
      }
    }

    // Do not clear a replacement session created during cleanup.
    if (_disposed) return;
    if (session == null) {
      if (_activeSession != null) return;
    } else if (_activeSession?.callId != session.callId) {
      return;
    }

    _activeSession = null;
    _activeCallIsOutgoing = false;
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    if (session == null) {
      _pendingPlatformActions.clear();
    } else {
      _pendingPlatformActions.remove(session.callId);
    }
    _pendingIncomingIceSignals.clear();
    if (session != null) {
      _pendingPreOfferIceSignals.remove(session.callId);
      _answeringCallIds.remove(session.callId);
    }
    _sessionController.add(null);
  }

  Future<void> answerIncomingCall() async {
    final session = _activeSession;
    final signal = _incomingOfferSignal;
    if (session == null ||
        session.state != CallState.ringing ||
        signal == null ||
        signal.type != 'offer') {
      debugEvent('CALL_ANSWER_IGNORED');
      return;
    }

    final remoteNickname = session.remoteNickname;
    if (remoteNickname == null || remoteNickname.isEmpty) {
      return;
    }

    await handlePlatformAction(
      CallPlatformAction(
        action: 'answer',
        callId: session.callId,
        remoteNickname: remoteNickname,
        kind: session.kind == CallKind.video ? 'video' : 'voice',
        chatId: session.chatId,
      ),
    );
  }

  Future<void> rejectIncomingCall() async {
    final session = _activeSession;
    final signal = _incomingOfferSignal;
    if (session == null ||
        session.state != CallState.ringing ||
        signal == null ||
        signal.type != 'offer') {
      return;
    }

    final remoteNickname = session.remoteNickname;
    if (remoteNickname == null || remoteNickname.isEmpty) {
      return;
    }

    await handlePlatformAction(
      CallPlatformAction(
        action: 'reject',
        callId: session.callId,
        remoteNickname: remoteNickname,
        kind: session.kind == CallKind.video ? 'video' : 'voice',
        chatId: session.chatId,
      ),
    );
  }

  // Awaiting an OS prompt must not grant camera access to the next call,
  // or override a newer choice to stay audio-only on the same call.
  bool _cameraRequestIsCurrent(int request, CallSession session) =>
      !_disposed &&
      _cameraRequest == request &&
      _activeSession?.callId == session.callId &&
      _activeSession?.state == CallState.connected &&
      _callService.callId == session.callId;

  Future<CallGroupMedia?> prepareMediaForGroupUpgrade({
    required bool video,
  }) async {
    final session = _activeSession;
    final remote = session?.remoteNickname;
    if (session == null || session.state != CallState.connected ||
        remote == null || remote.isEmpty) {
      return null;
    }
    final request = ++_cameraRequest;
    final granted = !video ||
        await _platformBridge.requestCallPermissions(video: true);
    if (!_cameraRequestIsCurrent(request, session)) return null;
    if (!granted) {
      throw StateError('Camera permission is required to upgrade to video');
    }
    final media = await _callService.prepareGroupUpgradeMedia(
      remoteNickname: remote,
      video: video,
    );
    return _cameraRequestIsCurrent(request, session) ? media : null;
  }

  Future<bool> completeGroupUpgrade(String roomId) async {
    if (roomId.isEmpty || _groupUpgradeCompletingRoomId == roomId) return false;
    final session = _activeSession;
    final remote = session?.remoteNickname;
    if (session == null || remote == null || remote.isEmpty ||
        groupUpgradeRoomForPeer?.call(remote.toLowerCase()) != roomId ||
        isGroupUpgradeReady?.call(roomId) != true) return false;

    if (_groupUpgradeReadyRoomId != roomId) {
      _groupUpgradeReadyRoomId = roomId;
      _groupUpgradeLocalReady = false;
      _groupUpgradeRemoteReady = false;
      _groupUpgradePeerReady = Completer<void>();
    }
    _groupUpgradeCompletingRoomId = roomId;
    _groupUpgradeLocalReady = true;

    final sent = await _callService.signalGroupUpgradeReady(
      remoteNickname: remote,
      groupRoomId: roomId,
    );
    if (!sent) {
      _groupUpgradeCompletingRoomId = null;
      return false;
    }

    if (!_groupUpgradeRemoteReady) {
      try {
        await _groupUpgradePeerReady!.future.timeout(
          const Duration(seconds: 20),
        );
      } on TimeoutException {
        _groupUpgradeCompletingRoomId = null;
        return false;
      }
    }
    if (!_groupUpgradeRemoteReady ||
        isGroupUpgradeReady?.call(roomId) != true) {
      _groupUpgradeCompletingRoomId = null;
      return false;
    }

    _publishHistory(session, phase: 'ended', outcome: 'completed');
    _activeSession = session.copyWith(state: CallState.ended);
    _sessionController.add(_activeSession);
    try {
      // Both devices have a fully connected group mesh and exchanged the
      // readiness signal before the original peer connection is closed.
      await _callService.end(preserveMedia: true);
    } finally {
      if (_activeSession?.callId == session.callId) {
        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingIncomingIceSignals.clear();
        _pendingPreOfferIceSignals.remove(session.callId);
        _sessionController.add(null);
      }
      _groupUpgradeCompletingRoomId = null;
      _groupUpgradeReadyRoomId = null;
      _groupUpgradeLocalReady = false;
      _groupUpgradeRemoteReady = false;
      _groupUpgradePeerReady = null;
    }
    return true;
  }

  Future<void> toggleCamera(bool cameraOff) => setVideoEnabled(!cameraOff);

  Future<void> setVideoEnabled(bool enabled) async {
    final session = _activeSession;
    final remote = session?.remoteNickname;
    if (session == null || session.state != CallState.connected ||
        remote == null || remote.isEmpty) {
      throw StateError('Camera can only be switched during a connected call');
    }

    final request = ++_cameraRequest;
    final granted = !enabled ||
        await _platformBridge.requestCallPermissions(video: true);
    if (!_cameraRequestIsCurrent(request, session)) return;
    if (!granted) {
      throw StateError('Camera permission was denied');
    }

    try {
      await _callService.setVideoEnabled(remote, enabled);
    } finally {
      // Even if sending the signed state fails, reflect the real camera
      // state locally; the media transition may already have succeeded.
      final current = _activeSession;
      if (current?.callId == session.callId) {
        _activeSession = current!.copyWith(
          localVideoEnabled: _callService.localVideoEnabled,
        );
        _sessionController.add(_activeSession);
      }
    }
  }

  Future<void> switchCamera() {
    return _callService.switchCamera();
  }

  Future<void> setSpeakerphone(bool enabled) {
    return _callService.setSpeakerphone(enabled);
  }

  void start() {
    // Android can answer before any Flutter renderer is mounted.
    _callService.onConnectionStateChanged = _handleConnectionState;
    _callService.onRemoteVideoChanged = _handleRemoteVideoChanged;
    _subscription ??= _signalRouter.incoming.listen(_handleSignal);
  }

  Future<void> _handleIncomingOffer(CallSignal signal) async {
    final session = signal.session;
    if (!_pendingIncomingCallGate.begin(session)) {
      debugEvent('CALL_OFFER_IGNORED');
      return;
    }

    try {
      final activeSession = _activeSession;
      if (activeSession != null || isGroupCallActive?.call() == true) {
        _pendingPlatformActions.remove(session.callId);
        if (activeSession?.callId != session.callId) {
          await _sendBusyForIncomingOffer(session);
        }
        return;
      }

      final externalCallActive =
          await _platformBridge.isExternalCallActive();

      String? localChatId;
      final peer = session.remoteNickname?.trim().toLowerCase();
      if (!externalCallActive && peer != null && peer.isNotEmpty && !_disposed) {
        try {
          localChatId = await resolveDirectChat?.call(peer);
        } catch (_) {
          // The first call may precede creation of the conversation.
          debugEvent('CALL_LOCAL_CHAT_LOOKUP_UNAVAILABLE');
        }
      }
      if (_disposed) return;

      // A caller may end/reject while the native platform lookup is pending.
      // Terminal signals are buffered by call identity until this offer check
      // completes, so a stale offer can never become a ringing session.
      if (!_pendingIncomingCallGate.isPending(session) ||
          _pendingIncomingCallGate.wasTerminated(session)) {
        _pendingPlatformActions.remove(session.callId);
        debugEvent('CALL_OFFER_SUPERSEDED_DURING_PLATFORM_CHECK');
        return;
      }

      if (externalCallActive) {
        _pendingPlatformActions.remove(session.callId);
        await _sendBusyForIncomingOffer(session);
        return;
      }

      // Recheck after the platform lookup: a Stellar call might have started
      // while the native channel request was in flight.
      final latestSession = _activeSession;
      if (latestSession != null || isGroupCallActive?.call() == true) {
        _pendingPlatformActions.remove(session.callId);
        if (latestSession?.callId != session.callId) {
          await _sendBusyForIncomingOffer(session);
        }
        return;
      }

      final ringTime = incomingRingTimeout(signal.payload['sentAt']);
      if (ringTime == Duration.zero) {
        _pendingPlatformActions.remove(session.callId);
        _pendingPreOfferIceSignals.remove(session.callId);
        return;
      }
      _ringTimeout?.cancel();
      _disconnectGraceTimeout?.cancel();
      _disconnectGraceTimeout = null;
      _cancelConnectionTimeout();

      final queuedPreOfferIceSignals =
          _pendingPreOfferIceSignals.remove(session.callId) ?? const [];

      final offerRemote =
          session.remoteNickname?.trim().toLowerCase();

      final preOfferIceSignals = queuedPreOfferIceSignals.where((candidate) {
        final candidateRemote =
            candidate.session.remoteNickname?.trim().toLowerCase();

        return candidate.type == 'ice-candidate' &&
            candidate.session.callId == session.callId &&
            candidate.session.chatId == session.chatId &&
            candidate.session.kind == session.kind &&
            offerRemote != null &&
            offerRemote.isNotEmpty &&
            candidateRemote == offerRemote;
      }).toList(growable: false);

      _pendingIncomingIceSignals
        ..clear()
        ..addAll(preOfferIceSignals);

      _activeCallIsOutgoing = false;
      ++_cameraRequest;
      _microphone = CallMicrophone();
      _activeSession = session.copyWith(
        localChatId: localChatId,
        state: CallState.ringing,
        localVideoEnabled: session.kind == CallKind.video,
        remoteVideoEnabled: session.kind == CallKind.video,
      );
      _lastSignal = signal;
      _incomingOfferSignal = signal;

      _sessionController.add(_activeSession);

      void expireOffer() {
        final currentSession = _activeSession;
        if (currentSession?.callId != session.callId ||
            currentSession?.state != CallState.ringing) {
          return;
        }

        _stopCallAudio(session.callId);
        unawaited(_platformBridge.setCallEnded(session.callId));
        _publishHistory(
          session,
          phase: 'ended',
          outcome: 'no_answer',
        );

        final remoteNickname = _activeSession?.remoteNickname;

        if (remoteNickname != null && remoteNickname.isNotEmpty) {
          unawaited(
            _callService.reject(
              remoteNickname,
              callId: session.callId,
              chatId: session.chatId,
              kind: session.kind,
            ),
          );
        } else {
          unawaited(_callService.end());
        }

        _activeSession = _activeSession?.copyWith(
          state: CallState.ended,
        );

        _sessionController.add(_activeSession);

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingPreOfferIceSignals.remove(session.callId);
        _sessionController.add(null);
      }

      // Keep a watchdog for platforms without Telecom and lost channel replies.
      final watchdog = Timer(ringTime, expireOffer);
      _ringTimeout = watchdog;
      final sentAt = signal.payload['sentAt'];
      if (sentAt is int && offerRemote != null && offerRemote.isNotEmpty) {
        unawaited(_platformBridge.presentVerifiedCall(
          callId: session.callId,
          remoteNickname: offerRemote,
          kind: session.kind == CallKind.video ? 'video' : 'voice',
          chatId: session.chatId,
          sentAt: sentAt,
        ).then((remaining) {
          if (remaining == null || !watchdog.isActive || _ringTimeout != watchdog ||
              _activeSession?.callId != session.callId ||
              _activeSession?.state != CallState.ringing) return;
          watchdog.cancel();
          _ringTimeout = Timer(Duration(milliseconds: remaining), expireOffer);
        }));
      }

      final pendingAction =
          _pendingPlatformActions.takeFor(session);
      if (pendingAction != null) {
        unawaited(_handlePlatformAction(pendingAction));
      }
    } finally {
      _pendingIncomingCallGate.finish(session);
    }
  }

  Future<void> _sendBusyForIncomingOffer(CallSession session) async {
    unawaited(_platformBridge.setCallEnded(session.callId));
    final remote = session.remoteNickname;
    if (remote == null || remote.trim().isEmpty) return;
    try {
      await _callService.sendBusy(
        remoteNickname: remote,
        callId: session.callId,
        chatId: session.chatId,
        kind: session.kind,
      ).timeout(const Duration(seconds: 3));
    } catch (_) {
      debugEvent('CALL_BUSY_SIGNAL_FAILED');
    }
  }

  void _handleSignal(CallSignal signal) {
    // Group-room signaling is owned by GroupCallCoordinator. Never interpret
    // an invited group participant as an ordinary 1:1 call.
    if (signal.type.startsWith('group-') &&
        signal.type != 'group-upgrade-complete') return;
    final session = signal.session;

    if (signal.type == 'offer') {
      unawaited(_handleIncomingOffer(signal));
      return;
    }

    final activeSessionForSignal = _activeSession;
    if (activeSessionForSignal != null &&
        activeSessionForSignal.callId == session.callId) {
      final activeRemote =
          activeSessionForSignal.remoteNickname?.trim().toLowerCase();
      final signalRemote =
          session.remoteNickname?.trim().toLowerCase();

      if (activeSessionForSignal.chatId != session.chatId ||
          activeSessionForSignal.kind != session.kind ||
          activeRemote == null ||
          activeRemote.isEmpty ||
          signalRemote == null ||
          signalRemote.isEmpty ||
          activeRemote != signalRemote) {
        debugEvent('CALL_SIGNAL_IGNORED');
        return;
      }
    }

    if (activeSessionForSignal?.callId != session.callId) {
      if (signal.type == 'end' || signal.type == 'reject') {
        final matchedPendingOffer =
            _pendingIncomingCallGate.captureTermination(signal);
        _pendingPlatformActions.remove(session.callId);
        if (matchedPendingOffer) {
          debugEvent('CALL_TERMINAL_BUFFERED_DURING_OFFER_CHECK');
        }
        return;
      }

      if (signal.type == 'ice-candidate') {
        final pending =
            _pendingPreOfferIceSignals.putIfAbsent(
          session.callId,
          () => <CallSignal>[],
        );

        if (pending.length < _maxPendingPreOfferIceSignals) {
          pending.add(signal);
        }

        return;
      }

      return;
    }

    if (activeSessionForSignal?.isTerminal == true) return;
    if (signal.type == 'ice-restart-request') {
      if (!_activeCallIsOutgoing || activeSessionForSignal == null) {
        return;
      }
      // A delayed request is not evidence of local disconnection. A healthy
      // peer may never emit another Connected callback after an ICE restart.
      if (activeSessionForSignal.state == CallState.connected) {
        final remote = activeSessionForSignal.remoteNickname!;
        unawaited(_callService.startIceRestart(remoteNickname: remote)
            .catchError((Object error) {
          debugEvent('CALL_REMOTE_RESTART_FAILED');
        }));
      } else if (activeSessionForSignal.state == CallState.reconnecting) {
        _scheduleIceRestartRetry(activeSessionForSignal.callId);
      }
      return;
    }

    // Incoming ICE candidates must wait until Answer has initialized
    // WebRTC and applied the original offer. During the same window, outgoing
    // calls already have a peer connection, so CallService can safely queue
    // candidates until the remote answer is applied.
    final activeSession = _activeSession;
    if (signal.type == 'ice-candidate' &&
        !_activeCallIsOutgoing &&
        activeSession != null &&
        (activeSession.state == CallState.ringing ||
            _answeringCallIds.contains(activeSession.callId))) {
      if (_pendingIncomingIceSignals.length < 128) {
        _pendingIncomingIceSignals.add(signal);
      }
      return;
    }

    // A media-state notification may race the user's Answer tap. There is no
    // peer connection until the incoming offer has been accepted, so routing
    // it now would throw "Call peer connection is not initialized" and tear
    // down the ringing call. Queue it until offer/ICE setup has completed.
    if (signal.type == 'media-state' &&
        !_activeCallIsOutgoing &&
        activeSession != null &&
        (activeSession.state == CallState.ringing ||
            activeSession.state == CallState.answering ||
            _answeringCallIds.contains(activeSession.callId))) {
      if (_pendingIncomingMediaSignals.length < 64) {
        _pendingIncomingMediaSignals.add(signal);
      }
      return;
    }

    _lastSignal = signal;

    switch (signal.type) {
      case 'answer':
        final currentSession = _activeSession;
        if (!_activeCallIsOutgoing ||
            currentSession == null ||
            !currentSession.canAcceptAnswer) {
          debugEvent('CALL_ANSWER_IGNORED');
          return;
        }

        _publishHistory(currentSession, phase: 'answered');
        _stopCallAudio(session.callId);
        _outgoingRingTimeout?.cancel();
        _outgoingRingTimeout = null;
        _activeSession = _activeSession?.copyWith(
          state: CallState.connecting,
        );
        _startConnectionTimeout(_activeSession!);
        _sessionController.add(_activeSession);
        break;

      case 'ice-candidate':
        // Keep outgoing UI in Ringing until the remote peer answers.
        break;

      case 'busy':
        final currentSession = _activeSession;
        final activeRemote =
            currentSession?.remoteNickname?.trim().toLowerCase();
        final signalRemote =
            session.remoteNickname?.trim().toLowerCase();

        // BUSY is valid only for our outgoing call and only when
        // every session identity field matches the authenticated sender.
        if (!_activeCallIsOutgoing ||
            currentSession == null ||
            currentSession.callId != session.callId ||
            currentSession.chatId != session.chatId ||
            currentSession.kind != session.kind ||
            activeRemote == null ||
            signalRemote == null ||
            activeRemote != signalRemote ||
            (currentSession.state != CallState.ringing &&
                currentSession.state != CallState.connecting)) {
          debugEvent('CALL_BUSY_IGNORED');
          return;
        }

        _cancelConnectionTimeout();
        _stopCallAudio(session.callId);
        _ringTimeout?.cancel();
        _ringTimeout = null;
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = null;
        _outgoingRingTimeout?.cancel();
        _outgoingRingTimeout = null;

        _publishHistory(
          currentSession,
          phase: 'ended',
          outcome: 'busy',
        );

        _activeSession = currentSession.copyWith(
          state: CallState.ended,
        );
        _sessionController.add(_activeSession);

        // CallService.end() invalidates its generation and detaches
        // resources synchronously before awaiting native cleanup.
        unawaited(_callService.end());

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingIncomingIceSignals.clear();
        _pendingPreOfferIceSignals.remove(session.callId);
        _answeringCallIds.remove(session.callId);
        _sessionController.add(null);
        return;

      case 'group-upgrade-complete':
        final remote = signal.session.remoteNickname?.trim().toLowerCase();
        final roomId = signal.payload['groupRoomId'];
        if (remote != null && remote.isNotEmpty && roomId is String &&
            groupUpgradeRoomForPeer?.call(remote) == roomId) {
          if (_groupUpgradeReadyRoomId != roomId) {
            _groupUpgradeReadyRoomId = roomId;
            _groupUpgradeLocalReady = false;
            _groupUpgradeRemoteReady = false;
            _groupUpgradePeerReady = Completer<void>();
          }
          _groupUpgradeRemoteReady = true;
          if (!(_groupUpgradePeerReady?.isCompleted ?? true)) {
            _groupUpgradePeerReady!.complete();
          }
          if (_groupUpgradeLocalReady) {
            unawaited(completeGroupUpgrade(roomId));
          }
        }
        break;

      case 'reject':
      case 'end':
        final currentSession = _activeSession;
        if (signal.type == 'reject') {
          if (!_activeCallIsOutgoing ||
              currentSession == null ||
              (currentSession.state != CallState.ringing &&
                  currentSession.state != CallState.connecting)) {
            debugEvent('CALL_REJECT_IGNORED');
            return;
          }
          // The authenticated reject is itself a reliable local terminal
          // signal; record it even if the peer's history message is delayed.
          _publishHistory(
            currentSession,
            phase: 'ended',
            outcome: 'declined',
          );
        } else if (currentSession != null) {
          _publishHistory(
            currentSession,
            phase: 'ended',
            outcome: currentSession.connectedAt != null
                ? 'completed'
                : 'cancelled',
          );
        }

        _cancelConnectionTimeout();
        _stopCallAudio(session.callId);
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = null;
        _outgoingRingTimeout?.cancel();
        _outgoingRingTimeout = null;
        _pendingIncomingIceSignals.clear();
        _pendingPreOfferIceSignals.remove(session.callId);
        _ringTimeout?.cancel();

        _activeSession = _activeSession?.copyWith(
          state: CallState.ended,
        );
        _sessionController.add(_activeSession);

        unawaited(_callService.end());

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _sessionController.add(null);
        break;
    }

    if (signal.type != 'group-upgrade-complete') {
      unawaited(_handleServiceSignal(signal));
    }
  }

  Future<void> _handleServiceSignal(CallSignal signal) async {
    final session = _activeSession;
    if (session == null || session.callId != signal.session.callId) {
      return;
    }

    final remoteNickname = session.remoteNickname;
    if (remoteNickname == null || remoteNickname.isEmpty) {
      return;
    }

    try {
      await _callService.handleSignal(
        remoteNickname: remoteNickname,
        signal: signal.payload,
      );
    } catch (_) {
      if (signal.type == 'ice-candidate' || signal.type.startsWith('media-')) {
        // A rejected candidate or optional camera negotiation must not
        // hang up the audio session. WebRTC reports connection loss separately.
        debugEvent('CALL_OPTIONAL_SIGNAL_SKIPPED');
        return;
      }
      if (signal.type.startsWith('ice-restart-')) {
        // A transient restart exchange failure must leave the call in its
        // reconnecting window so the bounded retry can run.
        debugEvent('CALL_ICE_RESTART_SIGNAL_FAILED');
        return;
      }
      // An old signal failure must not change a replacement call.
      if (_activeSession?.callId != session.callId) {
        debugEvent('CALL_SIGNAL_HANDLE_FAILED');
        return;
      }

      _stopCallAudio(session.callId);
      _publishHistory(session, phase: 'ended', outcome: 'failed');
      _activeSession = _activeSession?.copyWith(
        state: CallState.failed,
      );
      _sessionController.add(_activeSession);

      try {
        await _callService.end();
      } catch (_) {
        debugEvent('CALL_SIGNAL_CLEANUP_FAILED');
      }

      if (_activeSession?.callId == session.callId) {
        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _pendingIncomingIceSignals.clear();
        _pendingPreOfferIceSignals.remove(session.callId);
        _sessionController.add(null);
      }

      debugEvent('CALL_SIGNAL_HANDLE_FAILED');
    }
  }

  Future<void> handlePlatformAction(CallPlatformAction action) {
    return _handlePlatformAction(action);
  }

  Future<void> _handlePlatformAction(CallPlatformAction action) async {
    final session = _activeSession;

    // Only queue supported call actions while the authenticated offer is
    // arriving. Do not let unrelated or stale native actions replace it.
    if (action.action != 'answer' && action.action != 'reject' &&
        action.action != 'end') {
      return;
    }
    if (action.callId.isEmpty || action.remoteNickname.isEmpty) {
      return;
    }

    if (session == null) {
      _pendingPlatformActions.put(action);
      return;
    }

    if (session.callId != action.callId) {
      return;
    }

    final expectedKind =
        session.kind == CallKind.video ? 'video' : 'voice';
    if (action.kind != expectedKind) {
      return;
    }

    final sessionRemoteNickname = session.remoteNickname;
    if (sessionRemoteNickname != null &&
        sessionRemoteNickname.isNotEmpty &&
        action.remoteNickname.trim().toLowerCase() !=
            sessionRemoteNickname.trim().toLowerCase()) {
      return;
    }

    if (action.chatId != null &&
        action.chatId!.isNotEmpty &&
        action.chatId != session.chatId) {
      return;
    }

    final remoteNickname = sessionRemoteNickname ?? action.remoteNickname;
    if (remoteNickname.isEmpty) {
      return;
    }

    final chatId = session.chatId;

    switch (action.action) {
      case 'answer':
        // Only a ringing call may transition into the answer flow.
        // This also blocks duplicate Answer actions after connecting.
        if (session.state != CallState.ringing) {
          return;
        }

        final signal = _incomingOfferSignal;
        if (signal == null || signal.type != 'offer') {
          debugEvent('CALL_ANSWER_IGNORED');
          return;
        }

        // Native actions can be delivered more than once. Never start
        // the same incoming call concurrently.
        if (!_answeringCallIds.add(session.callId)) {
          return;
        }

        // The user has accepted the incoming call. Update Android Telecom
        // immediately so its system UI leaves the ringing state while WebRTC
        // negotiates. This is a no-op on platforms without a native call entry.
        await _platformBridge.setCallActive(session.callId);
        if (_disposed || _activeSession?.callId != session.callId ||
            _activeSession?.state != CallState.ringing) {
          _answeringCallIds.remove(session.callId);
          return;
        }

        _stopCallAudio(session.callId);
        _ringTimeout?.cancel();
        _ringTimeout = null;

        _activeSession = session.copyWith(
          state: CallState.answering,
        );
        _sessionController.add(_activeSession);

        var permissionsGranted = false;
        try {
          permissionsGranted = await _platformBridge.requestCallPermissions(
            video: action.kind == 'video',
          );
          if (_disposed || _activeSession?.callId != session.callId ||
              !identical(_incomingOfferSignal, signal) ||
              _activeSession?.state != CallState.answering) return;
          if (!permissionsGranted) {
            throw StateError('Call permission was denied');
          }
          await _callService.start(
            remoteNickname: remoteNickname,
            direction: CallDirection.incoming,
            microphone: _microphone,
            video: action.kind == 'video',
            callId: session.callId,
            chatId: chatId,
          ).timeout(_callStartTimeout);

          // The session may have ended while WebRTC startup was awaiting.
          if (_activeSession?.callId != session.callId) {
            return;
          }

          // A fast peer connection callback may already have marked it
          // connected. Never downgrade that state to connecting.
          if (_activeSession?.state == CallState.answering) {
            _activeSession = _activeSession?.copyWith(
              state: CallState.connecting,
            );
            _startConnectionTimeout(_activeSession!);
            _sessionController.add(_activeSession);
          }

          await _callService.handleSignal(
            remoteNickname: remoteNickname,
            signal: signal.payload,
          );

          // Drain in batches because ICE and media-state signals can arrive
          // while a previous queued signal is being applied.
          while (_activeSession?.callId == session.callId &&
              (_pendingIncomingIceSignals.isNotEmpty ||
                  _pendingIncomingMediaSignals.isNotEmpty)) {
            final pendingIceSignals =
                List<CallSignal>.from(_pendingIncomingIceSignals);
            _pendingIncomingIceSignals.clear();
            for (final pendingSignal in pendingIceSignals) {
              if (pendingSignal.session.callId != session.callId) continue;
              await _callService.handleSignal(
                remoteNickname: remoteNickname,
                signal: pendingSignal.payload,
              );
            }

            final pendingMediaSignals =
                List<CallSignal>.from(_pendingIncomingMediaSignals);
            _pendingIncomingMediaSignals.clear();
            for (final pendingSignal in pendingMediaSignals) {
              if (pendingSignal.session.callId != session.callId) continue;
              await _callService.handleSignal(
                remoteNickname: remoteNickname,
                signal: pendingSignal.payload,
              );
            }
          }
        } catch (_) {
          // Do not clear a different call if the active session changed
          // while the asynchronous answer operation was running.
          if (!_disposed &&
              identical(_incomingOfferSignal, signal) &&
              _activeSession?.callId == session.callId &&
              _activeSession?.isTerminal == false) {
            _cancelConnectionTimeout();
            _stopCallAudio(session.callId);
            _publishHistory(
              session,
              phase: 'ended',
              outcome: 'failed',
            );
            _activeSession = _activeSession?.copyWith(
              state: CallState.failed,
            );
            _sessionController.add(_activeSession);

            try {
              if (permissionsGranted) {
                await _callService.end(expectedCallId: session.callId);
              } else {
                // Before start() the service has no call identity. Reject
                // with the authenticated offer so the caller stops ringing.
                // reject() also releases the native call after signalling.
                await _callService.reject(
                  remoteNickname,
                  callId: session.callId,
                  chatId: session.chatId,
                  kind: session.kind,
                );
              }
            } catch (_) {
              debugEvent('CALL_ANSWER_CLEANUP_FAILED');
            }

            if (!_disposed && identical(_incomingOfferSignal, signal) &&
                _activeSession?.callId == session.callId) {
              _activeSession = null;
              _activeCallIsOutgoing = false;
              _lastSignal = null;
              _incomingOfferSignal = null;
              _pendingIncomingMediaSignals.clear();
              _pendingIncomingIceSignals.clear();
              _pendingPreOfferIceSignals.remove(session.callId);
              _pendingPlatformActions.remove(session.callId);
              _sessionController.add(null);
            }
          }

          debugEvent('CALL_ANSWER_FAILED');
        } finally {
          _answeringCallIds.remove(session.callId);
        }
        break;

      case 'reject':
        if (_activeCallIsOutgoing || session.state != CallState.ringing) return;
        _stopCallAudio(session.callId);
        // Close the local call UI immediately. Relay signaling continues
        // independently and cannot block navigation back to the chat.
        unawaited(
          _callService.reject(
            remoteNickname,
            callId: action.callId,
            chatId: session.chatId,
            kind: action.kind == 'video'
                ? CallKind.video
                : CallKind.voice,
          ).catchError((Object error) {
            debugEvent('CALL_REJECT_FAILED');
          }),
        );

        _publishHistory(
          session,
          phase: 'ended',
          outcome: 'declined',
        );

        if (_activeSession?.callId != session.callId) {
          break;
        }

        _ringTimeout?.cancel();

        _activeSession = _activeSession?.copyWith(
          state: CallState.ended,
        );
        _sessionController.add(_activeSession);

        if (_activeSession?.callId == session.callId) {
          _activeSession = null;
          _activeCallIsOutgoing = false;
          _lastSignal = null;
          _incomingOfferSignal = null;
          _pendingIncomingMediaSignals.clear();          _pendingPlatformActions.remove(session.callId);
          _pendingIncomingIceSignals.clear();
          _pendingPreOfferIceSignals.remove(session.callId);
          _sessionController.add(null);
        }
        break;

      case 'end':
        _disconnectGraceTimeout?.cancel();
        _disconnectGraceTimeout = null;
        _iceRestartRetryTimer?.cancel();
        _iceRestartRetryTimer = null;
        _stopCallAudio(session.callId);
        _publishHistory(
          session,
          phase: 'ended',
          outcome: session.connectedAt != null ? 'completed' : 'cancelled',
        );
        _ringTimeout?.cancel();
        unawaited(_callService.end());

        _activeSession = _activeSession?.copyWith(
          state: CallState.ended,
        );
        _sessionController.add(_activeSession);

        _activeSession = null;
        _activeCallIsOutgoing = false;
        _lastSignal = null;
        _incomingOfferSignal = null;
        _pendingIncomingMediaSignals.clear();        _pendingPlatformActions.remove(session.callId);
        _sessionController.add(null);
        break;
    }
  }

  void clear() {
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _stopCallAudio(_activeSession?.callId);
    _ringTimeout?.cancel();
    _disconnectGraceTimeout?.cancel();
    _disconnectGraceTimeout = null;
    _outgoingRingTimeout?.cancel();
    _outgoingRingTimeout = null;

    final remoteNickname = _activeSession?.remoteNickname;
    if (remoteNickname != null && remoteNickname.isNotEmpty) {
      unawaited(_callService.endForRemote(remoteNickname));
    } else {
      unawaited(_callService.end());
    }

    _activeSession = null;
    _activeCallIsOutgoing = false;
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _pendingPlatformActions.clear();
    _pendingIncomingIceSignals.clear();
    _pendingPreOfferIceSignals.clear();
    _answeringCallIds.clear();
    _pendingIncomingCallGate.clear();
    _sessionController.add(null);
  }

  Future<void> dispose() async {
    _disposed = true;
    _iceRestartRetryTimer?.cancel();
    _iceRestartRetryTimer = null;
    _cancelConnectionTimeout();
    _stopCallAudio(_activeSession?.callId);
    _ringTimeout?.cancel();
    _disconnectGraceTimeout?.cancel();
    _disconnectGraceTimeout = null;
    _outgoingRingTimeout?.cancel();
    _outgoingRingTimeout = null;

    for (final timer in _historyRetryTimers.values) {
      timer.cancel();
    }
    _historyRetryTimers.clear();
    _historyRetryAttempts.clear();
    _historyInFlightKeys.clear();

    _pendingIncomingIceSignals.clear();
    _pendingPreOfferIceSignals.clear();
    _answeringCallIds.clear();
    _pendingIncomingCallGate.clear();
    _pendingPlatformActions.clear();
    _lastSignal = null;
    _incomingOfferSignal = null;
    _pendingIncomingMediaSignals.clear();    _activeSession = null;
    _activeCallIsOutgoing = false;

    _callService.onConnectionStateChanged = null;
    _callService.onRemoteVideoChanged = null;

    await _subscription?.cancel();
    await _sessionController.close();

    _subscription = null;
    _ringTimeout = null;
  }
}
