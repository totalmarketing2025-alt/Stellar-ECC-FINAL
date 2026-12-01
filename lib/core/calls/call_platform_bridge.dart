import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

class CallPlatformAction {
  const CallPlatformAction({
    required this.action,
    required this.callId,
    required this.remoteNickname,
    required this.kind,
    this.chatId,
  });

  final String action;
  final String callId;
  final String remoteNickname;
  final String kind;
  final String? chatId;

  factory CallPlatformAction.fromMap(Map<dynamic, dynamic> map) {
    return CallPlatformAction(
      action: map['action'] as String? ?? '',
      callId: map['callId'] as String? ?? '',
      remoteNickname: map['remoteNickname'] as String? ?? '',
      kind: map['kind'] as String? ?? 'voice',
      chatId: map['chatId'] as String?,
    );
  }
}

class CallPlatformBridge {
  CallPlatformBridge() {
    _channel.setMethodCallHandler(_handleMethodCall);
    _initialize();
  }

  bool _initialized = false;
  AudioPlayer? _iosRingbackPlayer;
  String? _iosRingbackCallId;
  final List<CallPlatformAction> _actionsDuringInitialization =
      <CallPlatformAction>[];

  Future<void> _initialize() async {
    CallPlatformAction? pendingAction;

    try {
      final result = await _channel.invokeMethod<dynamic>(
        'setCallActionHandlerReady',
      );

      if (result is Map) {
        final action = CallPlatformAction.fromMap(result);
        if (action.action.isNotEmpty &&
            action.callId.isNotEmpty &&
            action.remoteNickname.isNotEmpty) {
          pendingAction = action;
        }
      }
    } catch (error) {
      print('CALL_ACTION_HANDLER_READY_FAILED: $error');
    }

    // Deliver the stored action before actions received during initialization.
    if (pendingAction != null) {
      _emitAction(pendingAction);
    }

    for (final action in _actionsDuringInitialization) {
      _emitAction(action);
    }
    _actionsDuringInitialization.clear();
    _initialized = true;
  }

  static const MethodChannel _channel = MethodChannel('ecc.stellar.app/calls');

  late final StreamController<CallPlatformAction> _controller =
      StreamController<CallPlatformAction>.broadcast(
        onListen: _flushPendingAction,
      );

  final List<CallPlatformAction> _pendingActions = <CallPlatformAction>[];

  Stream<CallPlatformAction> get actions => _controller.stream;

  void _flushPendingAction() {
    if (_controller.isClosed ||
        !_controller.hasListener ||
        _pendingActions.isEmpty) {
      return;
    }

    final pending = List<CallPlatformAction>.from(_pendingActions);
    _pendingActions.clear();

    for (final action in pending) {
      _controller.add(action);
    }
  }

  void _emitAction(CallPlatformAction action) {
    if (_controller.isClosed) {
      return;
    }

    if (!_controller.hasListener) {
      _pendingActions.add(action);
      return;
    }

    _controller.add(action);
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    if (call.method != 'incomingCallAction') {
      return;
    }

    final arguments = call.arguments;

    if (arguments is! Map) {
      return;
    }

    final action = CallPlatformAction.fromMap(arguments);

    if (action.action.isEmpty ||
        action.callId.isEmpty ||
        action.remoteNickname.isEmpty) {
      return;
    }

    if (!_initialized) {
      _actionsDuringInitialization.add(action);
      return;
    }

    _emitAction(action);
  }

  Future<bool> setCallActive(String callId) async {
    if (callId.isEmpty) {
      return false;
    }

    await _stopIOSRingback(callId);

    try {
      final result = await _channel.invokeMethod<bool>(
        'setCallActive',
        <String, dynamic>{
          'callId': callId,
        },
      );

      return result == true;
    } catch (error) {
      print('CALL_SET_ACTIVE_FAILED: $error');
      return false;
    }
  }

  Future<bool> setCallEnded(String callId) async {
    if (callId.isEmpty) {
      return false;
    }

    await _stopIOSRingback(callId);

    try {
      final result = await _channel.invokeMethod<bool>(
        'setCallEnded',
        <String, dynamic>{
          'callId': callId,
        },
      );

      return result == true;
    } catch (error) {
      print('CALL_SET_ENDED_FAILED: $error');
      return false;
    }
  }

  Future<void> startOutgoingRingback(String callId) async {
    if (callId.isEmpty) return;
    if (Platform.isIOS) {
      try {
        final player = _iosRingbackPlayer ??= AudioPlayer();
        if (_iosRingbackCallId != null && _iosRingbackCallId != callId) {
          await player.stop();
        }
        await player.setReleaseMode(ReleaseMode.loop);
        await player.setVolume(0.25);
        _iosRingbackCallId = callId;
        await player.play(
          AssetSource('audio/stellar_ringback.wav'),
        );
      } catch (error) {
        _iosRingbackCallId = null;
        print('IOS_CALL_START_RINGBACK_FAILED: $error');
      }
      return;
    }
    try {
      await _channel.invokeMethod<void>(
        'startOutgoingRingback',
        <String, dynamic>{'callId': callId},
      );
    } catch (error) {
      print('CALL_START_RINGBACK_FAILED: $error');
    }
  }

  Future<void> startIncomingRingtone(String callId) async {
    if (!Platform.isIOS || callId.isEmpty) return;
    await startOutgoingRingback(callId);
  }

  Future<bool> startOutgoingCallForeground({
    required String callId,
    required String remoteNickname,
    required String kind,
  }) async {
    if (callId.isEmpty || remoteNickname.trim().isEmpty) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'startOutgoingCallForeground',
        <String, dynamic>{
          'callId': callId,
          'remoteNickname': remoteNickname,
          'kind': kind,
        },
      );
      return result == true;
    } catch (error) {
      print('CALL_FOREGROUND_START_FAILED: $error');
      return false;
    }
  }

  Future<bool> stopOutgoingCallForeground(String callId) async {
    if (callId.isEmpty) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        'stopOutgoingCallForeground',
        <String, dynamic>{'callId': callId},
      );
      return result == true;
    } catch (error) {
      print('CALL_FOREGROUND_STOP_FAILED: $error');
      return false;
    }
  }

  Future<void> stopCallRingtone(String callId) async {
    if (callId.isEmpty) return;
    if (Platform.isIOS) {
      await _stopIOSRingback(callId);
      return;
    }
    try {
      await _channel.invokeMethod<void>(
        'stopCallRingtone',
        <String, dynamic>{'callId': callId},
      );
    } catch (error) {
      print('CALL_STOP_RINGTONE_FAILED: $error');
    }
  }

  Future<void> _stopIOSRingback(String callId) async {
    if (!Platform.isIOS || _iosRingbackCallId != callId) return;
    _iosRingbackCallId = null;
    try {
      await _iosRingbackPlayer?.stop();
    } catch (error) {
      print('IOS_CALL_STOP_RINGBACK_FAILED: $error');
    }
  }

  Future<void> dispose() async {
    await _iosRingbackPlayer?.dispose();
    await _controller.close();
  }
}
