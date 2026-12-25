import 'dart:async';
import 'dart:io';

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

  Future<bool> isExternalCallActive() async {
    try {
      return await _channel.invokeMethod<bool>('isExternalCallActive') ?? false;
    } on PlatformException catch (error) {
      print('CALL_EXTERNAL_ACTIVITY_CHECK_FAILED: ${error.code}');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static const MethodChannel _channel = MethodChannel('ecc.stellar.app/calls');
  static const MethodChannel _proximityChannel =
      MethodChannel('ecc.stellar.app/proximity');

  /// Requests only the permissions needed by the call the user just started.
  /// Other platforms retain their existing plugin-managed permission flow.
  Future<bool> requestCallPermissions({required bool video}) async {
    if (!Platform.isAndroid) return true;
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'requestCallPermissions',
        <String, dynamic>{'video': video},
      );
      return result?['microphoneGranted'] == true &&
          (!video || result?['cameraGranted'] == true);
    } on PlatformException catch (error) {
      print('CALL_PERMISSION_REQUEST_FAILED: ${error.code}');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Android may open its special-access page the first time calls are used.
  /// Declining it still allows a standard incoming-call notification.
  Future<void> requestFullScreenCallAccess() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('requestFullScreenCallAccess');
    } on PlatformException catch (error) {
      print('CALL_FULLSCREEN_ACCESS_REQUEST_FAILED: ${error.code}');
    } on MissingPluginException {
      // Other Android embeddings may not provide this optional call feature.
    }
  }

  /// Reads whether Android allows the lock-screen incoming-call experience.
  Future<Map<String, bool>> getIncomingCallUiAccessState() async {
    if (!Platform.isAndroid) return const <String, bool>{'ready': true};
    try {
      final state = await _channel.invokeMapMethod<String, dynamic>(
        'getIncomingCallUiAccessState',
      );
      return <String, bool>{
        'ready': state?['ready'] == true,
        'notificationsEnabled': state?['notificationsEnabled'] == true,
        'callChannelEnabled': state?['callChannelEnabled'] == true,
        'fullScreenIntentAllowed': state?['fullScreenIntentAllowed'] == true,
      };
    } on PlatformException catch (error) {
      print('CALL_UI_ACCESS_STATE_FAILED: ${error.code}');
      return const <String, bool>{'ready': false};
    } on MissingPluginException {
      return const <String, bool>{'ready': false};
    }
  }

  /// Opens the specific Android settings page for whichever call-screen
  /// permission is currently blocking lock-screen presentation.
  Future<bool> openIncomingCallUiAccessSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'openIncomingCallUiAccessSettings',
          ) ??
          false;
    } on PlatformException catch (error) {
      print('CALL_UI_SETTINGS_OPEN_FAILED: ${error.code}');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Requests Android to blank the display while an active call is at the ear.
  /// Unsupported platforms/devices safely return false.
  Future<bool> setCallProximityEnabled(bool enabled) async {
    try {
      return await _proximityChannel.invokeMethod<bool>(
            'setEnabled',
            <String, dynamic>{'enabled': enabled},
          ) ??
          false;
    } on PlatformException catch (error) {
      print('CALL_PROXIMITY_UPDATE_FAILED: ${error.code}');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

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

  Future<int?> presentVerifiedCall({
    required String callId,
    required String remoteNickname,
    required String kind,
    required String chatId,
    required int sentAt,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<int>('presentVerifiedCall', {
        'callId': callId,
        'remoteNickname': remoteNickname,
        'kind': kind,
        'chatId': chatId,
        'sentAt': sentAt,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> setCallActive(String callId) async {
    if (callId.isEmpty) {
      return false;
    }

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
    try {
      await _channel.invokeMethod<void>(
        'startOutgoingRingback',
        <String, dynamic>{'callId': callId},
      );
    } catch (error) {
      print('CALL_START_RINGBACK_FAILED: $error');
    }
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
    try {
      await _channel.invokeMethod<void>(
        'stopCallRingtone',
        <String, dynamic>{'callId': callId},
      );
    } catch (error) {
      print('CALL_STOP_RINGTONE_FAILED: $error');
    }
  }

  Future<void> dispose() async {
    await _controller.close();
  }
}
