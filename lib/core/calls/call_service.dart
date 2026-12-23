import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import '../crypto/session_manager.dart';
import '../network/directory_client.dart';
import '../network/relay_client.dart';
import '../../domain/models/call_session.dart';
import 'call_platform_bridge.dart';
import 'call_signal_authenticator.dart';
import 'call_media_state.dart';
import 'outbound_ice_queue.dart';

enum CallDirection { outgoing, incoming }

class CallService {
  CallService({
    required this.relayClient,
    required this.sessionManager,
    required this.platformBridge,
    required this.directoryClient,
    required this.localNickname,
    this.localRenderer,
    this.remoteRenderer,
  });

  final RelayClient relayClient;
  final SessionManager sessionManager;
  final CallPlatformBridge platformBridge;
  final DirectoryClient directoryClient;
  final String localNickname;
  RTCVideoRenderer? localRenderer;
  RTCVideoRenderer? remoteRenderer;

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  MediaStream? _syntheticRemoteStream;
  MediaStream? _cameraCaptureStream;
  RTCRtpSender? _videoSender;
  Timer? _videoQualityTimer;
  bool _videoQualityProbeInProgress = false;
  bool _lowBandwidthVideoMode = false;
  int _poorVideoSamples = 0;
  int _goodVideoSamples = 0;
  bool _localVideoEnabled = false;
  int _outboundMediaRevision = 0;
  int _remoteMediaRevision = 0;
  bool _videoChangeInProgress = false;
  bool _isCallInitiator = false;
  bool _mediaNegotiationInProgress = false;
  int _mediaNegotiationSequence = 0;
  String? _pendingMediaNegotiationId;
  Completer<void>? _pendingMediaNegotiation;

  String? _callId;
  String? _chatId;
  CallKind? _callKind;

  // Invalidates asynchronous work belonging to an older call lifecycle.
  int _callGeneration = 0;

  bool _isCurrentGeneration(int generation) {
    return generation == _callGeneration;
  }

  void _cancelPendingMediaNegotiation() {
    final pending = _pendingMediaNegotiation;
    if (pending != null && !pending.isCompleted) pending.complete();
    _pendingMediaNegotiationId = null;
    _pendingMediaNegotiation = null;
    _mediaNegotiationInProgress = false;
  }

  bool _remoteDescriptionSet = false;
  final List<RTCIceCandidate> _pendingIceCandidates = [];
  final Map<String, List<RTCIceCandidate>> _pendingRestartIceCandidates = {};
  final Map<String, RTCSessionDescription> _completedIceRestartAnswers = {};
  OutboundIceQueue<Map<String, dynamic>>? _outboundIceQueue;
  String? _localIceRestartId;
  String? _remoteIceRestartId;
  String? _iceRestartOfferPendingId;
  int _iceRestartSequence = 0;
  int _remoteIceRestartSequence = 0;
  Timer? _iceRestartOfferTimeout;

  void _resetIceRestartState() {
    _iceRestartOfferTimeout?.cancel();
    _iceRestartOfferTimeout = null;
    _localIceRestartId = null;
    _remoteIceRestartId = null;
    _iceRestartOfferPendingId = null;
    _iceRestartSequence = 0;
    _remoteIceRestartSequence = 0;
    _pendingRestartIceCandidates.clear();
    _completedIceRestartAnswers.clear();
  }

  void _resetOutboundIce() {
    _outboundIceQueue?.clear();
    _outboundIceQueue = null;
  }

  void Function(RTCPeerConnectionState state)? onConnectionStateChanged;
  void Function(bool enabled)? onRemoteVideoChanged;

  static const _signalPrefix = 'STELLAR_CALL_V1:';

  Future<Map<String, dynamic>> _buildIceConfiguration() async {
    final response = await _fetchIceServers(
      localNickname: localNickname,
    );

    final iceServers = response['iceServers'];
    if (iceServers is! List || iceServers.isEmpty) {
      throw const FormatException(
        'Invalid ICE servers returned by Directory',
      );
    }

    return <String, dynamic>{
      'iceServers': iceServers,
    };
  }

  String? get callId => _callId;
  String? get chatId => _chatId;
  CallKind? get callKind => _callKind;
  bool get localVideoEnabled => _localVideoEnabled;

  Future<CallGroupMedia?> prepareGroupUpgradeMedia({
    required String remoteNickname,
    required bool video,
  }) async {
    if (_peerConnection == null || _localStream == null ||
        _callId == null || _callId!.isEmpty) {
      return null;
    }
    if (_localVideoEnabled != video) {
      await _setVideoEnabled(
        remoteNickname,
        video,
        renegotiateDirectPeer: false,
      );
    }
    final audio = _localStream;
    if (audio == null || audio.getAudioTracks().isEmpty) return null;
    return CallGroupMedia(
      audioStream: audio,
      videoStream: video ? _cameraCaptureStream : null,
    );
  }

  void attachRenderers({
    RTCVideoRenderer? local,
    RTCVideoRenderer? remote,
  }) {
    if (local != null) {
      localRenderer = local;
      local.srcObject = _cameraCaptureStream ??
          (_localVideoEnabled ? _localStream : null);
    }

    if (remote != null) {
      remoteRenderer = remote;
      remote.srcObject = _remoteStream;
    }
  }

  void _clearRenderer(RTCVideoRenderer? renderer) {
    try {
      renderer?.srcObject = null;
    } catch (error) {
      // A route may already have disposed its renderer. Continue closing
      // both streams, the peer connection and the native call regardless.
      print('CALL_RENDERER_RELEASE_FAILED: ${error.runtimeType}');
    }
  }

  void detachRenderers({
    RTCVideoRenderer? local,
    RTCVideoRenderer? remote,
  }) {
    if (local != null && identical(localRenderer, local)) {
      _clearRenderer(local);
      localRenderer = null;
    }
    if (remote != null && identical(remoteRenderer, remote)) {
      _clearRenderer(remote);
      remoteRenderer = null;
    }
  }

  Future<Map<String, dynamic>> _fetchIceServers({
    required String localNickname,
  }) async {
    final nickname = localNickname.trim().toLowerCase();
    final identityKeyPair =
        await sessionManager.identityStore.getIdentityKeyPair();
    final registrationId =
        await sessionManager.identityStore.getLocalRegistrationId();
    const deviceId = 1;

    final challenge = await directoryClient.getTurnChallenge(
      nickname: nickname,
      deviceId: deviceId,
      registrationId: registrationId,
    );

    final message = DirectoryClient.buildTurnAuthMessage(
      nickname: nickname,
      deviceId: deviceId,
      registrationId: registrationId,
      challenge: challenge,
    );

    final signature = Curve.calculateSignature(
      identityKeyPair.getPrivateKey(),
      Uint8List.fromList(utf8.encode(message)),
    );

    return directoryClient.getTurnCredentials(
      nickname: nickname,
      deviceId: deviceId,
      registrationId: registrationId,
      challenge: challenge,
      signature: base64Encode(signature),
    );
  }

  Future<void> start({
    required String remoteNickname,
    required CallDirection direction,
    required bool video,
    String? callId,
    String? chatId,
  }) async {
    final generation = ++_callGeneration;
    _cancelPendingMediaNegotiation();
    _resetIceRestartState();
    _resetOutboundIce();
    _outboundIceQueue = OutboundIceQueue<Map<String, dynamic>>(
      keyOf: (payload) => jsonEncode(payload),
      ttl: const Duration(seconds: 45),
      sendTimeout: const Duration(seconds: 8),
      send: (payload) => _sendSignal(remoteNickname, payload),
    );
    var phase = 'initialize';

    try {
      _callId = callId ?? _generateCallId();
      _chatId = chatId;
      _callKind = video ? CallKind.video : CallKind.voice;
      _isCallInitiator = direction == CallDirection.outgoing;
      _localVideoEnabled = video;
      _outboundMediaRevision = 0;
      _remoteMediaRevision = 0;
      _mediaNegotiationSequence = 0;
      _pendingMediaNegotiationId = null;
      _pendingMediaNegotiation = null;
      _mediaNegotiationInProgress = false;
      _videoSender = null;
      _lowBandwidthVideoMode = false;
      _poorVideoSamples = 0;
      _goodVideoSamples = 0;

      print(
        'CALL_START_BEGIN: direction=$direction '
        'video=$video callId=$_callId',
      );

      // Observe early errors even if permission is denied or the call ends.
      final iceReady = _buildIceConfiguration();
      iceReady.ignore();
      phase = 'getUserMedia';
      final acquiredStream =
          await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': video
            ? {
                'facingMode': 'user',
                'width': 640,
                'height': 480,
                'frameRate': 15,
              }
            : false,
      });

      if (!_isCurrentGeneration(generation)) {
        await acquiredStream.dispose();
        return;
      }

      _localStream = acquiredStream;

      print('CALL_START_MEDIA_OK: callId=$_callId');

      // Start the native foreground service only after Android grants the
      // microphone/camera permissions through getUserMedia().
      final activeCallId = _callId;
      if (activeCallId != null && activeCallId.isNotEmpty) {
        await platformBridge.startOutgoingCallForeground(
          callId: activeCallId,
          remoteNickname: remoteNickname,
          kind: video ? 'video' : 'voice',
        );
      }

      if (!_isCurrentGeneration(generation)) return;
      localRenderer?.srcObject = _localStream;

      phase = 'buildIceConfiguration';
      final iceConfiguration = await iceReady;

      if (!_isCurrentGeneration(generation)) return;

      print('CALL_START_ICE_CONFIG_OK: callId=$_callId');

      phase = 'createPeerConnection';
      final acquiredPeerConnection =
          await createPeerConnection(iceConfiguration);

      if (!_isCurrentGeneration(generation)) {
        await acquiredPeerConnection.close();
        return;
      }

      _peerConnection = acquiredPeerConnection;

      print('CALL_START_PEER_OK: callId=$_callId');

      phase = 'addLocalTracks';
      for (final track in _localStream!.getTracks()) {
        final sender = await _peerConnection!.addTrack(track, _localStream!);
        if (!_isCurrentGeneration(generation)) return;
        if (track.kind == 'video') _videoSender = sender;
      }

      if (video && _videoSender != null) {
        await _applyVideoEncoding(lowBandwidth: false);
        if (!_isCurrentGeneration(generation)) return;
        _startVideoQualityMonitor(generation);
      }

      if (!video) {
        // Reserve a bidirectional video m-line at call setup. The camera is
        // NOT opened during a voice call; replaceTrack() can subsequently
        // attach a camera without changing the signed call identity or SDP.
        final transceiver = await _peerConnection!.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(
            direction: TransceiverDirection.SendRecv,
          ),
        );
        if (!_isCurrentGeneration(generation)) return;
        _videoSender = transceiver.sender;
      }

      print(
        'CALL_START_TRACKS_OK: callId=$_callId '
        'tracks=${_localStream!.getTracks().length}',
      );

      phase = 'attachPeerCallbacks';

      _peerConnection!.onTrack = (RTCTrackEvent event) {
        if (!_isCurrentGeneration(generation) ||
            _peerConnection != acquiredPeerConnection) {
          return;
        }

        if (event.track.kind == 'video' && event.streams.isNotEmpty) {
          _remoteStream = event.streams.first;
          remoteRenderer?.srcObject = _remoteStream;
        } else if (event.track.kind == 'video') {
          // A pre-negotiated track can arrive without a MediaStream ID.
          unawaited(_attachStreamlessRemoteVideo(event.track, generation));
        }
      };

      _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
        if (!_isCurrentGeneration(generation) ||
            _peerConnection != acquiredPeerConnection) {
          return;
        }

        // Snapshot the generation before queueing, including on relay retry.
        _outboundIceQueue?.enqueue({
          'type': 'ice-candidate',
          'candidate': candidate.toMap(),
          if (_localIceRestartId != null) 'restartId': _localIceRestartId,
        });
      };

      _peerConnection!.onIceConnectionState = (RTCIceConnectionState state) {
        if (!_isCurrentGeneration(generation) ||
            _peerConnection != acquiredPeerConnection) {
          return;
        }
        print('CALL_ICE_CONNECTION_STATE: callId=$_callId state=$state');
      };

      _peerConnection!.onIceGatheringState = (RTCIceGatheringState state) {
        if (!_isCurrentGeneration(generation) ||
            _peerConnection != acquiredPeerConnection) {
          return;
        }
        print('CALL_ICE_GATHERING_STATE: callId=$_callId state=$state');
      };

      _peerConnection!.onConnectionState = (RTCPeerConnectionState state) {
        if (!_isCurrentGeneration(generation) ||
            _peerConnection != acquiredPeerConnection) {
          return;
        }

        print('CALL_CONNECTION_STATE: $state');

        try {
          onConnectionStateChanged?.call(state);
        } catch (error, stackTrace) {
          print('CALL_STATE_CALLBACK_FAILED: $error');
          print('CALL_STATE_CALLBACK_STACK: $stackTrace');
        }

        final callId = _callId;
        if (callId == null || callId.isEmpty) {
          return;
        }

        switch (state) {
          case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
            unawaited(
              platformBridge.setCallActive(callId).catchError((Object error) {
                print('CALL_NATIVE_ACTIVE_FAILED: $error');
                return false;
              }),
            );
            break;

          case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
            // The coordinator keeps established calls alive during its
            // reconnect grace period. Only end the native foreground state
            // after the coordinator performs final cleanup.
            break;

          case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
            unawaited(
              platformBridge.setCallEnded(callId).catchError((Object error) {
                print('CALL_NATIVE_ENDED_FAILED: $error');
                return false;
              }),
            );
            break;

          case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
            // A disconnected WebRTC state can be transient.
            // Do not mark the native call as ended until the connection
            // actually fails or closes.
            break;

          default:
            break;
        }
      };

      print('CALL_START_CALLBACKS_OK: callId=$_callId');

      if (direction == CallDirection.outgoing) {
        phase = 'createOffer';
        final offer = await _peerConnection!.createOffer();

        if (!_isCurrentGeneration(generation)) return;

        print('CALL_START_OFFER_CREATED: callId=$_callId');

        phase = 'setLocalDescription';
        await _peerConnection!.setLocalDescription(offer);

        if (!_isCurrentGeneration(generation)) return;

        print('CALL_START_LOCAL_DESCRIPTION_OK: callId=$_callId');

        phase = 'sendOffer';
        await _sendSignal(remoteNickname, {
          'type': 'offer',
          'sdp': offer.sdp,
          'sdpType': offer.type,
        });

        if (!_isCurrentGeneration(generation)) return;

        print('CALL_START_OFFER_SENT: callId=$_callId');
      }

      print(
        'CALL_START_SUCCESS: direction=$direction '
        'callId=$_callId',
      );
    } catch (error, stackTrace) {
      print(
        'CALL_START_FAILED: phase=$phase '
        'direction=$direction callId=$_callId error=$error',
      );
      print('CALL_START_STACK: $stackTrace');

      if (_isCurrentGeneration(generation)) {
        await _cleanupAfterStartFailure(generation);
      }

      rethrow;
    }
  }

  Future<void> _attachStreamlessRemoteVideo(
    MediaStreamTrack track,
    int generation,
  ) async {
    final existing = _remoteStream;
    final stream = existing ??
        await createLocalMediaStream('stellar-remote-${_callId ?? generation}');
    if (!_isCurrentGeneration(generation)) {
      if (existing == null) await stream.dispose();
      return;
    }
    if (!stream.getVideoTracks().any((candidate) => candidate.id == track.id)) {
      await stream.addTrack(track);
    }
    if (!_isCurrentGeneration(generation)) return;
    if (existing == null) _syntheticRemoteStream = stream;
    _remoteStream = stream;
    remoteRenderer?.srcObject = stream;
  }

  Future<void> _cleanupAfterStartFailure(int generation) async {
    if (!_isCurrentGeneration(generation)) return;

    _stopVideoQualityMonitor();
    final failedCallId = _callId;
    final localStream = _localStream;
    final syntheticRemoteStream = _syntheticRemoteStream;
    final peerConnection = _peerConnection;

    // Detach this failed call before awaiting cleanup.
    // A new call can safely start while these resources are closing.
    _callGeneration++;
    _resetOutboundIce();
    _resetIceRestartState();
    _cancelPendingMediaNegotiation();
    _localStream = null;
    _remoteStream = null;
    _syntheticRemoteStream = null;
    _peerConnection = null;
    _remoteDescriptionSet = false;
    _pendingIceCandidates.clear();
    _callId = null;
    _chatId = null;
    _callKind = null;
    _isCallInitiator = false;
    final cameraCaptureStream = _cameraCaptureStream;
    _cameraCaptureStream = null;
    _videoSender = null;
    _localVideoEnabled = false;
    _videoChangeInProgress = false;

    _clearRenderer(localRenderer);
    _clearRenderer(remoteRenderer);

    print('CALL_START_CLEANUP_BEGIN: callId=$failedCallId');

    try {
      await localStream?.dispose();
    } catch (error) {
      print('CALL_START_CLEANUP_STREAM_FAILED: $error');
    }

    try {
      await cameraCaptureStream?.dispose();
    } catch (error) {
      print('CALL_START_CLEANUP_CAMERA_FAILED: $error');
    }

    try {
      await syntheticRemoteStream?.dispose();
    } catch (error) {
      print('CALL_START_CLEANUP_REMOTE_STREAM_FAILED: $error');
    }

    try {
      await peerConnection?.close();
    } catch (error) {
      print('CALL_START_CLEANUP_PEER_FAILED: $error');
    }

    if (failedCallId != null && failedCallId.isNotEmpty) {
      try {
        await platformBridge.setCallEnded(failedCallId);
      } catch (error) {
        print('CALL_START_CLEANUP_NATIVE_FAILED: $error');
      }
    }

    print('CALL_START_CLEANUP_DONE: callId=$failedCallId');
  }

  void _startVideoQualityMonitor(int generation) {
    _stopVideoQualityMonitor();
    _videoQualityTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_sampleVideoQuality(generation)),
    );
  }

  void _stopVideoQualityMonitor() {
    _videoQualityTimer?.cancel();
    _videoQualityTimer = null;
    _videoQualityProbeInProgress = false;
    _poorVideoSamples = 0;
    _goodVideoSamples = 0;
  }

  Future<void> _sampleVideoQuality(int generation) async {
    final sender = _videoSender;
    final peerConnection = _peerConnection;
    if (_videoQualityProbeInProgress ||
        !_isCurrentGeneration(generation) ||
        sender == null ||
        peerConnection == null ||
        !_localVideoEnabled) {
      return;
    }

    _videoQualityProbeInProgress = true;
    try {
      final reports = await peerConnection.getStats();
      if (!_isCurrentGeneration(generation) ||
          sender != _videoSender ||
          peerConnection != _peerConnection) return;

      double? roundTripSeconds;
      double? outgoingBitrate;
      final candidatePairs = reports
          .where((report) => report.type == 'candidate-pair')
          .toList();
      final selectedPairs = candidatePairs.where((report) =>
          report.values['selected'] == true ||
          report.values['nominated'] == true).toList();
      for (final report in selectedPairs.isNotEmpty
          ? selectedPairs
          : candidatePairs) {
        final rtt = report.values['currentRoundTripTime'];
        final bitrate = report.values['availableOutgoingBitrate'];
        if (rtt is num &&
            (roundTripSeconds == null || rtt < roundTripSeconds)) {
          roundTripSeconds = rtt.toDouble();
        }
        if (bitrate is num &&
            (outgoingBitrate == null || bitrate < outgoingBitrate)) {
          outgoingBitrate = bitrate.toDouble();
        }
      }

      final poor = (roundTripSeconds != null && roundTripSeconds >= 0.75) ||
          (outgoingBitrate != null && outgoingBitrate < 240000);
      final hasMetrics = roundTripSeconds != null || outgoingBitrate != null;
      final good = hasMetrics &&
          (roundTripSeconds == null || roundTripSeconds <= 0.45) &&
          (outgoingBitrate == null || outgoingBitrate >= 380000);

      if (poor) {
        _poorVideoSamples++;
        _goodVideoSamples = 0;
      } else if (good) {
        _goodVideoSamples++;
        _poorVideoSamples = 0;
      } else {
        _poorVideoSamples = 0;
        _goodVideoSamples = 0;
      }

      if (!_lowBandwidthVideoMode && _poorVideoSamples >= 2) {
        _lowBandwidthVideoMode = true;
        await _applyVideoEncoding(lowBandwidth: true);
      } else if (_lowBandwidthVideoMode && _goodVideoSamples >= 3) {
        _lowBandwidthVideoMode = false;
        await _applyVideoEncoding(lowBandwidth: false);
      }
    } catch (error) {
      print('CALL_VIDEO_QUALITY_SAMPLE_FAILED: $error');
    } finally {
      _videoQualityProbeInProgress = false;
    }
  }

  Future<void> _applyVideoEncoding({required bool lowBandwidth}) async {
    final sender = _videoSender;
    if (sender == null) return;

    try {
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) return;

      parameters.degradationPreference = RTCDegradationPreference.BALANCED;
      for (final encoding in encodings) {
        encoding.maxBitrate = lowBandwidth ? 130000 : 320000;
        encoding.maxFramerate = lowBandwidth ? 10 : 15;
        encoding.scaleResolutionDownBy = lowBandwidth ? 2.0 : 1.0;
      }

      final applied = await sender.setParameters(parameters);
      print(
        'CALL_VIDEO_NETWORK_PROFILE: '
        'mode=${lowBandwidth ? 'low' : 'standard'} applied=$applied',
      );
    } catch (error) {
      print('CALL_VIDEO_NETWORK_PROFILE_FAILED: $error');
    }
  }


  Future<void> sendIceRestartRequest({
    required String remoteNickname,
  }) async {
    await _sendSignal(remoteNickname, {
      'type': 'ice-restart-request',
    });
  }

  Future<void> startIceRestart({
    required String remoteNickname,
  }) async {
    final peerConnection = _peerConnection;
    final callId = _callId;
    if (peerConnection == null || callId == null || callId.isEmpty) {
      throw StateError('Cannot restart ICE without an active call');
    }
    if (_iceRestartOfferPendingId != null) return;

    final generation = _callGeneration;
    final restartSequence = ++_iceRestartSequence;
    final restartId = '$callId-r$restartSequence';
    _localIceRestartId = restartId;
    _iceRestartOfferPendingId = restartId;

    try {
      final refreshedIceConfiguration = await _buildIceConfiguration();
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection ||
          _callId != callId) return;
      await peerConnection.setConfiguration(refreshedIceConfiguration);
      if (!_isCurrentGeneration(generation)) return;
      await peerConnection.restartIce();
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection ||
          _callId != callId) return;

      final offer = await peerConnection.createOffer();
      if (!_isCurrentGeneration(generation)) return;
      await peerConnection.setLocalDescription(offer);
      if (!_isCurrentGeneration(generation)) return;

      await _sendSignal(remoteNickname, {
        'type': 'ice-restart-offer',
        'restartId': restartId,
        'restartSequence': restartSequence,
        'sdp': offer.sdp,
        'sdpType': offer.type,
      });

      if (!_isCurrentGeneration(generation) ||
          _iceRestartOfferPendingId != restartId) return;
      _iceRestartOfferTimeout?.cancel();
      _iceRestartOfferTimeout = Timer(const Duration(seconds: 8), () {
        if (_iceRestartOfferPendingId == restartId) {
          _iceRestartOfferPendingId = null;
        }
      });
      print('CALL_ICE_RESTART_OFFER_SENT: callId=$callId id=$restartId');
    } catch (_) {
      if (_isCurrentGeneration(generation) && _iceRestartOfferPendingId == restartId) {
        _iceRestartOfferPendingId = null;
        _iceRestartOfferTimeout?.cancel();
        _iceRestartOfferTimeout = null;
      }
      rethrow;
    }
  }

  Future<void> handleSignal({
    required String remoteNickname,
    required Map<String, dynamic> signal,
  }) async {
    final generation = _callGeneration;
    final peerConnection = _peerConnection;
    final activeCallId = _callId;

    if (peerConnection == null || activeCallId == null) {
      throw StateError('Call peer connection is not initialized');
    }

    final signalCallId = signal['callId'];
    if (signalCallId is! String ||
        signalCallId.isEmpty ||
        signalCallId != activeCallId) {
      print('CALL_SIGNAL_IGNORED: mismatched call ID');
      return;
    }

    final signalKind = signal['kind'];
    final expectedKind = _callKind == CallKind.video ? 'video' : 'voice';

    if (signalKind != expectedKind || signal['chatId'] != _chatId) {
      print('CALL_SIGNAL_IGNORED: mismatched call kind or chat');
      return;
    }

    bool stillCurrent() =>
        _isCurrentGeneration(generation) &&
        _peerConnection == peerConnection &&
        _callId == activeCallId;

    final type = signal['type'];

    switch (type) {
      case 'offer':
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];

        if (sdp is! String ||
            sdp.isEmpty ||
            sdpType is! String ||
            sdpType.isEmpty) {
          throw StateError('Invalid call offer');
        }

        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent()) return;

        _remoteDescriptionSet = true;
        await _flushPendingIceCandidates(peerConnection, generation);
        if (!stillCurrent()) return;

        final answer = await peerConnection.createAnswer();
        if (!stillCurrent()) return;

        await peerConnection.setLocalDescription(answer);
        if (!stillCurrent()) return;

        await _sendSignal(remoteNickname, {
          'type': 'answer',
          'sdp': answer.sdp,
          'sdpType': answer.type,
        });
        break;

      case 'ice-restart-offer':
        if (_isCallInitiator) return;
        final restartId = signal['restartId'];
        final restartSequence = signal['restartSequence'];
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];
        if (restartId is! String || restartId.isEmpty ||
            restartSequence is! int || restartSequence < 1 ||
            sdp is! String || sdp.isEmpty ||
            sdpType is! String || sdpType.isEmpty) {
          throw StateError('Invalid ICE restart offer');
        }

        final cachedAnswer = _completedIceRestartAnswers[restartId];
        if (cachedAnswer != null) {
          await _sendSignal(remoteNickname, {
            'type': 'ice-restart-answer',
            'restartId': restartId,
            'sdp': cachedAnswer.sdp,
            'sdpType': cachedAnswer.type,
          });
          break;
        }
        if (restartSequence <= _remoteIceRestartSequence) {
          print('CALL_ICE_RESTART_STALE_OFFER: id=$restartId');
          break;
        }

        _remoteIceRestartSequence = restartSequence;
        _localIceRestartId = restartId;
        _pendingRestartIceCandidates.removeWhere(
          (pendingId, _) => pendingId != restartId,
        );
        final refreshedIceConfiguration = await _buildIceConfiguration();
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;
        await peerConnection.setConfiguration(refreshedIceConfiguration);
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;
        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;

        _remoteIceRestartId = restartId;
        _remoteDescriptionSet = true;
        await _flushRestartIceCandidates(
          peerConnection,
          generation,
          restartId,
        );
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;

        final restartAnswer = await peerConnection.createAnswer();
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;
        await peerConnection.setLocalDescription(restartAnswer);
        if (!stillCurrent() || restartSequence != _remoteIceRestartSequence) return;

        _completedIceRestartAnswers[restartId] = restartAnswer;
        while (_completedIceRestartAnswers.length > 4) {
          _completedIceRestartAnswers.remove(
            _completedIceRestartAnswers.keys.first,
          );
        }
        await _sendSignal(remoteNickname, {
          'type': 'ice-restart-answer',
          'restartId': restartId,
          'sdp': restartAnswer.sdp,
          'sdpType': restartAnswer.type,
        });
        print('CALL_ICE_RESTART_ANSWER_SENT: callId=$activeCallId id=$restartId');
        break;

      case 'ice-restart-answer':
        final restartId = signal['restartId'];
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];
        if (restartId is! String ||
            restartId.isEmpty ||
            restartId != _iceRestartOfferPendingId ||
            sdp is! String ||
            sdp.isEmpty ||
            sdpType is! String ||
            sdpType.isEmpty) {
          print('CALL_ICE_RESTART_ANSWER_IGNORED: stale or invalid');
          break;
        }

        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent()) return;

        _remoteDescriptionSet = true;
        _remoteIceRestartId = restartId;
        _pendingRestartIceCandidates.removeWhere(
          (pendingId, _) => pendingId != restartId,
        );
        await _flushRestartIceCandidates(
          peerConnection,
          generation,
          restartId,
        );
        if (!stillCurrent()) return;
        _iceRestartOfferTimeout?.cancel();
        _iceRestartOfferTimeout = null;
        _iceRestartOfferPendingId = null;
        print('CALL_ICE_RESTART_ANSWER_APPLIED: callId=$activeCallId id=$restartId');
        break;

      case 'answer':
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];

        if (sdp is! String ||
            sdp.isEmpty ||
            sdpType is! String ||
            sdpType.isEmpty) {
          throw StateError('Invalid call answer');
        }

        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent()) return;

        _remoteDescriptionSet = true;
        await _flushPendingIceCandidates(peerConnection, generation);
        break;

      case 'media-negotiate-request':
        if (!_isCallInitiator) {
          print('CALL_MEDIA_NEGOTIATION_REQUEST_IGNORED: not initiator');
          break;
        }
        unawaited(_createMediaNegotiationOffer(remoteNickname, generation)
            .catchError((Object error) {
          print('CALL_MEDIA_NEGOTIATION_REQUEST_FAILED: $error');
        }));
        break;

      case 'media-offer':
        if (_isCallInitiator) {
          throw StateError('Unexpected media offer from non-initiator');
        }
        final negotiationId = signal['negotiationId'];
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];
        if (negotiationId is! String || negotiationId.isEmpty ||
            sdp is! String || sdp.isEmpty ||
            sdpType is! String || sdpType.isEmpty) {
          throw StateError('Invalid media offer');
        }
        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent()) return;
        _remoteDescriptionSet = true;
        await _flushPendingIceCandidates(peerConnection, generation);
        if (!stillCurrent()) return;
        final mediaAnswer = await peerConnection.createAnswer();
        if (!stillCurrent()) return;
        await peerConnection.setLocalDescription(mediaAnswer);
        if (!stillCurrent()) return;
        await _sendSignal(remoteNickname, {
          'type': 'media-answer',
          'negotiationId': negotiationId,
          'sdp': mediaAnswer.sdp,
          'sdpType': mediaAnswer.type,
        });
        break;

      case 'media-answer':
        final negotiationId = signal['negotiationId'];
        final sdp = signal['sdp'];
        final sdpType = signal['sdpType'];
        if (negotiationId is! String ||
            negotiationId != _pendingMediaNegotiationId ||
            sdp is! String || sdp.isEmpty ||
            sdpType is! String || sdpType.isEmpty) {
          print('CALL_MEDIA_ANSWER_IGNORED: stale or invalid');
          break;
        }
        await peerConnection.setRemoteDescription(
          RTCSessionDescription(sdp, sdpType),
        );
        if (!stillCurrent()) return;
        _remoteDescriptionSet = true;
        await _flushPendingIceCandidates(peerConnection, generation);
        if (!stillCurrent()) return;
        final pending = _pendingMediaNegotiation;
        if (pending != null && !pending.isCompleted) pending.complete();
        break;

      case 'ice-candidate':
        final restartId = signal['restartId'];
        if (restartId != null &&
            (restartId is! String || restartId.isEmpty)) {
          return;
        }
        final rawCandidate = signal['candidate'];

        if (rawCandidate is! Map) {
          return;
        }

        final candidate = <String, dynamic>{
          for (final entry in rawCandidate.entries)
            entry.key.toString(): entry.value,
        };

        final candidateValue = candidate['candidate'];
        if (candidateValue is! String || candidateValue.isEmpty) {
          return;
        }

        if ((candidate['sdpMid'] != null && candidate['sdpMid'] is! String) ||
            (candidate['sdpMLineIndex'] != null &&
                candidate['sdpMLineIndex'] is! int)) return;
        final iceCandidate = RTCIceCandidate(
          candidateValue,
          candidate['sdpMid'] as String?,
          candidate['sdpMLineIndex'] as int?,
        );

        if (!stillCurrent()) return;

        if (restartId is String) {
          if (_remoteIceRestartId == restartId && _remoteDescriptionSet) {
            await _tryCandidate(peerConnection, iceCandidate);
          } else {
            if (!_pendingRestartIceCandidates.containsKey(restartId) &&
                _pendingRestartIceCandidates.length >= 4) return;
            final pending = _pendingRestartIceCandidates.putIfAbsent(
              restartId,
              () => <RTCIceCandidate>[],
            );
            if (pending.length < 128) pending.add(iceCandidate);
          }
        } else if (_remoteIceRestartId != null) {
          // Ignore delayed candidates from the pre-restart ICE generation.
          print('CALL_ICE_CANDIDATE_IGNORED: stale initial generation');
        } else if (!_remoteDescriptionSet) {
          if (_pendingIceCandidates.length < 128) _pendingIceCandidates.add(iceCandidate);
        } else {
          await _tryCandidate(peerConnection, iceCandidate);
        }
        break;

      case 'media-state':
        final mediaState = CallMediaState.parse(signal, _remoteMediaRevision);
        if (mediaState == null || !stillCurrent()) return;
        _remoteMediaRevision = mediaState.revision;
        onRemoteVideoChanged?.call(mediaState.enabled);
        break;

      case 'reject':
        if (!stillCurrent()) return;
        print('CALL_REJECTED: $activeCallId');
        await end();
        break;

      case 'end':
        if (!stillCurrent()) return;
        print('CALL_ENDED_REMOTE: $activeCallId');
        await end();
        break;

      default:
        throw StateError('Unknown Stellar call signal type: $type');
    }
  }

  // Individual network paths can be stale or unsupported. Continue trying
  // the other candidates and let the connection deadline decide the call.
  Future<void> _tryCandidate(
    RTCPeerConnection peerConnection,
    RTCIceCandidate candidate,
  ) async {
    try {
      await peerConnection.addCandidate(candidate);
    } catch (_) {
      print('CALL_ICE_CANDIDATE_SKIPPED');
    }
  }

  Future<void> _flushRestartIceCandidates(
    RTCPeerConnection peerConnection,
    int generation,
    String restartId,
  ) async {
    if (!_isCurrentGeneration(generation) ||
        _peerConnection != peerConnection) {
      return;
    }
    final pending = _pendingRestartIceCandidates.remove(restartId);
    if (pending == null) return;
    for (final candidate in pending) {
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection) {
        return;
      }
      await _tryCandidate(peerConnection, candidate);
    }
  }

  Future<void> _flushPendingIceCandidates(
    RTCPeerConnection peerConnection,
    int generation,
  ) async {
    if (!_isCurrentGeneration(generation) ||
        _peerConnection != peerConnection ||
        _pendingIceCandidates.isEmpty) {
      return;
    }

    final pending = List<RTCIceCandidate>.from(_pendingIceCandidates);
    _pendingIceCandidates.clear();

    for (final candidate in pending) {
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection) {
        return;
      }
      await _tryCandidate(peerConnection, candidate);
    }
  }

  // Sends BUSY for a different incoming call without modifying the
  // currently active WebRTC session or its generation.
  Future<void> sendBusy({
    required String remoteNickname,
    required String callId,
    required String chatId,
    required CallKind kind,
  }) async {
    final recipient = remoteNickname.trim().toLowerCase();
    if (recipient.isEmpty || callId.isEmpty || chatId.isEmpty) {
      throw ArgumentError('Invalid BUSY signal destination');
    }

    final identityKeyPair =
        await sessionManager.identityStore.getIdentityKeyPair();

    final payload = <String, dynamic>{
      'type': 'busy',
      'callId': callId,
      'chatId': chatId,
      'kind': kind == CallKind.video ? 'video' : 'voice',
      'sentAt': DateTime.now().millisecondsSinceEpoch,
      'recipient': recipient,
    };

    final signature = CallSignalAuthenticator.sign(
      identityKeyPair: identityKeyPair,
      recipient: recipient,
      payload: payload,
    );

    final authenticatedPayload = <String, dynamic>{
      ...payload,
      'signature': base64Encode(signature),
    };

    final plaintext = Uint8List.fromList(
      utf8.encode('$_signalPrefix${jsonEncode(authenticatedPayload)}'),
    );

    await relayClient.sendCallSignal(
      recipient: recipient,
      plaintext: plaintext,
    );
  }

  Future<void> _sendSignal(
    String remoteNickname,
    Map<String, dynamic> signal,
  ) async {
    final generation = _callGeneration;
    final callId = _callId;
    final chatId = _chatId;
    final callKind = _callKind;

    if (callId == null || callKind == null) {
      throw StateError('Call session identity is not initialized');
    }

    final identityKeyPair =
        await sessionManager.identityStore.getIdentityKeyPair();

    if (!_isCurrentGeneration(generation) || _callId != callId) {
      return;
    }

    final recipient = remoteNickname.trim().toLowerCase();
    final payload = <String, dynamic>{
      ...signal,
      'callId': callId,
      'chatId': chatId,
      'kind': callKind == CallKind.video ? 'video' : 'voice',
      'sentAt': DateTime.now().millisecondsSinceEpoch,
      'recipient': recipient,
    };

    final signature = CallSignalAuthenticator.sign(
      identityKeyPair: identityKeyPair,
      recipient: recipient,
      payload: payload,
    );

    final authenticatedPayload = <String, dynamic>{
      ...payload,
      'signature': base64Encode(signature),
    };

    final plaintext = Uint8List.fromList(
      utf8.encode('$_signalPrefix${jsonEncode(authenticatedPayload)}'),
    );

    if (!_isCurrentGeneration(generation) || _callId != callId) {
      return;
    }

    // Call signaling intentionally bypasses the message E2E layer.
    // The payload is cryptographically authenticated with the local
    // Signal identity key.
    await relayClient.sendCallSignal(
      recipient: remoteNickname,
      plaintext: plaintext,
    );

    final signalType = signal['type'];
    final wakeEvent = signalType == 'offer'
        ? 'incoming'
        : (signalType == 'reject' || signalType == 'end')
            ? 'ended'
            : null;
    if (wakeEvent != null &&
        _isCurrentGeneration(generation) &&
        _callId == callId) {
      try {
        await relayClient.sendCallWake(
          recipient: remoteNickname,
          callId: callId,
          kind: callKind == CallKind.video ? 'video' : 'voice',
          chatId: chatId,
          event: wakeEvent,
        );
      } catch (error, stackTrace) {
        print('CALL_WAKE_FAILED: $error');
        print('CALL_WAKE_STACK: $stackTrace');
      }
    }
  }

  Future<void> reject(
    String remoteNickname, {
    String? callId,
    String? chatId,
    CallKind? kind,
  }) async {
    // Never reject a different call that became active in the meantime.
    if (_callId != null && callId != null && _callId != callId) {
      print('CALL_REJECT_IGNORED: active call ID mismatch');
      return;
    }

    if (_callKind != null && kind != null && _callKind != kind) {
      print('CALL_REJECT_IGNORED: active call kind mismatch');
      return;
    }

    final effectiveCallId = _callId ?? callId;
    final effectiveCallKind = _callKind ?? kind;

    if (effectiveCallId == null || effectiveCallKind == null) {
      return;
    }

    _callId ??= effectiveCallId;
    _chatId ??= chatId;
    _callKind ??= effectiveCallKind;

    final generation = _callGeneration;
    final rejectedCallId = _callId;

    try {
      await _sendSignal(
        remoteNickname,
        {'type': 'reject'},
      ).timeout(const Duration(seconds: 3));
    } catch (error) {
      print('CALL_REJECT_SIGNAL_FAILED: $error');
    }

    // Always release local call resources, even if the relay is unavailable.
    // Do not let delayed cleanup terminate a replacement call.
    if (!_isCurrentGeneration(generation) ||
        _callId != rejectedCallId) {
      return;
    }

    await end();
  }

  Future<void> endForRemote(String remoteNickname) async {
    if (remoteNickname.isEmpty) {
      await end();
      return;
    }

    final generation = _callGeneration;
    final callId = _callId;
    final callKind = _callKind;

    if (callId != null && callId.isNotEmpty && callKind != null) {
      try {
        await _sendSignal(remoteNickname, {'type': 'end'})
            .timeout(const Duration(seconds: 3));
      } catch (error) {
        print('CALL_END_SIGNAL_FAILED: $error');
      }
    }

    // Do not let delayed cleanup terminate a replacement call.
    if (!_isCurrentGeneration(generation) || _callId != callId) {
      return;
    }

    await end();
  }

  Future<bool> signalGroupUpgradeReady({
    required String remoteNickname,
    required String groupRoomId,
  }) async {
    final callId = _callId;
    if (callId == null || callId.isEmpty || remoteNickname.isEmpty) return false;
    try {
      await _sendSignal(remoteNickname, {
        'type': 'group-upgrade-complete',
        'groupRoomId': groupRoomId,
      }).timeout(const Duration(seconds: 3));
      return true;
    } catch (error) {
      print('CALL_GROUP_UPGRADE_SIGNAL_FAILED: $error');
      return false;
    }
  }

  Future<void> end({
    String? expectedCallId,
    bool preserveMedia = false,
  }) async {
  // Prevent stale cleanup from ending a replacement call.
  if (expectedCallId != null && _callId != expectedCallId) {
    return;
  }
    // Invalidate outstanding start operations before releasing resources.
    _callGeneration++;
    _stopVideoQualityMonitor();
    _resetOutboundIce();
    _resetIceRestartState();
    _cancelPendingMediaNegotiation();

    final callId = _callId;
    final localStream = _localStream;
    final cameraCaptureStream = _cameraCaptureStream;
    final syntheticRemoteStream = _syntheticRemoteStream;
    final peerConnection = _peerConnection;

    // Reset Dart state even if a native or WebRTC cleanup operation fails.
    _localStream = null;
    _remoteStream = null;
    _syntheticRemoteStream = null;
    _peerConnection = null;
    _remoteDescriptionSet = false;
    _pendingIceCandidates.clear();
    _callId = null;
    _chatId = null;
    _callKind = null;
    _isCallInitiator = false;
    _cameraCaptureStream = null;
    _videoSender = null;
    _localVideoEnabled = false;
    _videoChangeInProgress = false;

    _clearRenderer(localRenderer);
    _clearRenderer(remoteRenderer);

    try {
      if (!preserveMedia) await localStream?.dispose();
    } catch (error) {
      print('CALL_END_STREAM_CLEANUP_FAILED: $error');
    }

    try {
      if (!preserveMedia) await cameraCaptureStream?.dispose();
    } catch (error) {
      print('CALL_END_CAMERA_CLEANUP_FAILED: $error');
    }

    try {
      await syntheticRemoteStream?.dispose();
    } catch (error) {
      print('CALL_END_REMOTE_STREAM_CLEANUP_FAILED: $error');
    }

    try {
      await peerConnection?.close();
    } catch (error) {
      print('CALL_END_PEER_CLEANUP_FAILED: $error');
    }

    if (callId != null && callId.isNotEmpty) {
      try {
        await platformBridge.setCallEnded(callId);
      } catch (error) {
        print('CALL_END_NATIVE_CLEANUP_FAILED: $error');
      }
      try {
        await platformBridge.stopOutgoingCallForeground(callId);
      } catch (error) {
        print('CALL_FOREGROUND_RELEASE_FAILED: ${error.runtimeType}');
      }
    }
  }

  Future<void> toggleMute(bool muted) async {
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
  }

  /// Activate or release the camera without restarting the audio call.
  /// Both peers negotiate a video transceiver before connecting, even when
  /// the original call was voice-only. A signed media-state signal tells the
  /// other UI which stream should be visible.
  Future<void> setVideoEnabled(String remoteNickname, bool enabled) =>
      _setVideoEnabled(
        remoteNickname,
        enabled,
        renegotiateDirectPeer: true,
      );

  Future<void> _setVideoEnabled(
    String remoteNickname,
    bool enabled, {
    required bool renegotiateDirectPeer,
  }) async {
    if (_videoChangeInProgress) {
      throw StateError('Camera transition already in progress');
    }
    final sender = _videoSender;
    final generation = _callGeneration;
    final callId = _callId;
    if (sender == null || callId == null || _peerConnection == null) {
      throw StateError('Call is not initialized for camera switching');
    }
    if (enabled == _localVideoEnabled) return;

    _videoChangeInProgress = true;
    try {
      if (enabled) {
        final capture = await navigator.mediaDevices.getUserMedia({
          'audio': false,
          'video': {
            'facingMode': 'user',
            'width': 640,
            'height': 480,
            'frameRate': 15,
          },
        });
        if (!_isCurrentGeneration(generation) || _callId != callId) {
          await capture.dispose();
          return;
        }
        try {
          final track = capture.getVideoTracks().first;
          await sender.replaceTrack(track);
          if (!_isCurrentGeneration(generation) || _callId != callId) {
            await capture.dispose();
            return;
          }
          _cameraCaptureStream = capture;
          _localVideoEnabled = true;
          localRenderer?.srcObject = capture;
          _lowBandwidthVideoMode = false;
          await _applyVideoEncoding(lowBandwidth: false);
          if (!_isCurrentGeneration(generation)) return;
        _startVideoQualityMonitor(generation);
        } catch (_) {
          await capture.dispose();
          rethrow;
        }
        // The initial voice SDP was created without a camera track. Ask
        // the call initiator to renegotiate the existing bidirectional
        // video transceiver so the far end gets a live receiver track.
        if (renegotiateDirectPeer) {
          if (_isCallInitiator) {
            await _createMediaNegotiationOffer(remoteNickname, generation);
          } else {
            await _sendSignal(remoteNickname, {
              'type': 'media-negotiate-request',
            });
          }
        }
      } else {
        _stopVideoQualityMonitor();
        _lowBandwidthVideoMode = false;
        await sender.replaceTrack(null);
        if (!_isCurrentGeneration(generation) || _callId != callId) return;
        _localVideoEnabled = false;
        localRenderer?.srcObject = null;

        final cameraStream = _cameraCaptureStream;
        _cameraCaptureStream = null;
        if (cameraStream != null) {
          await cameraStream.dispose();
        } else {
          // Initial video calls own their camera in _localStream. Release it
          // as well, otherwise Android's camera privacy indicator stays on.
          for (final track in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
            await track.stop();
            await _localStream?.removeTrack(track);
          }
        }
      }

      if (!_isCurrentGeneration(generation) || _callId != callId) return;
      final revision = ++_outboundMediaRevision;
      await _sendSignal(remoteNickname, {
        'type': 'media-state',
        'videoEnabled': enabled,
        'mediaRevision': revision,
      });
    } finally {
      _videoChangeInProgress = false;
    }
  }

  Future<void> _createMediaNegotiationOffer(
    String remoteNickname,
    int generation,
  ) async {
    final peerConnection = _peerConnection;
    final callId = _callId;
    if (!_isCurrentGeneration(generation) ||
        peerConnection == null || callId == null || callId.isEmpty ||
        _mediaNegotiationInProgress) {
      return;
    }

    _mediaNegotiationInProgress = true;
    final negotiationId = '$callId-v${++_mediaNegotiationSequence}';
    final answerReceived = Completer<void>();
    _pendingMediaNegotiationId = negotiationId;
    _pendingMediaNegotiation = answerReceived;
    try {
      final offer = await peerConnection.createOffer();
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection || _callId != callId) return;
      await peerConnection.setLocalDescription(offer);
      if (!_isCurrentGeneration(generation) ||
          _peerConnection != peerConnection || _callId != callId) return;
      await _sendSignal(remoteNickname, {
        'type': 'media-offer',
        'negotiationId': negotiationId,
        'sdp': offer.sdp,
        'sdpType': offer.type,
      });
      unawaited(_finishMediaNegotiation(negotiationId, answerReceived));
    } catch (error) {
      print('CALL_MEDIA_NEGOTIATION_FAILED: id=$negotiationId error=$error');
      if (_pendingMediaNegotiationId == negotiationId) {
        _cancelPendingMediaNegotiation();
      }
      rethrow;
    }
  }

  Future<void> _finishMediaNegotiation(
    String negotiationId,
    Completer<void> answerReceived,
  ) async {
    try {
      await answerReceived.future.timeout(const Duration(seconds: 12));
      print('CALL_MEDIA_NEGOTIATION_COMPLETE: id=$negotiationId');
    } catch (error) {
      print('CALL_MEDIA_NEGOTIATION_FAILED: id=$negotiationId error=$error');
    } finally {
      if (_pendingMediaNegotiationId == negotiationId) {
        _cancelPendingMediaNegotiation();
      }
    }
  }

  Future<void> setSpeakerphone(bool enabled) async {
    await Helper.setSpeakerphoneOn(enabled);
  }

  Future<void> switchCamera() async {
    final tracks = _cameraCaptureStream?.getVideoTracks() ??
        _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];

    if (tracks.isNotEmpty) {
      await Helper.switchCamera(tracks.first);
    }
  }

  String _generateCallId() {
    final random = Random.secure();

    final bytes = List<int>.generate(16, (_) => random.nextInt(256));

    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}
