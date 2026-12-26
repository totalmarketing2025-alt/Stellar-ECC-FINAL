import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import '../../domain/models/call_session.dart';
import '../../domain/models/group_call_room.dart';
import '../calls/call_signal_router.dart';
import 'windows_call_timing.dart';

/// No sender, chat name or message content crosses this desktop channel.
class WindowsNotifications {
  static const _channel = MethodChannel('ecc.stellar.app/windows_window');
  static _Labels get _labels =>
      _Labels.forLanguage(ui.PlatformDispatcher.instance.locale.languageCode);

  // Track the currently displayed alert independently of the coordinator.
  // An outgoing call can be ringing too, but must never produce a toast.
  WindowsIncomingCall? _visible;
  bool _handled = false;

  void start({
    required Future<void> Function(bool powerResume) onResume,
    required Future<void> Function(String action, WindowsIncomingCall call)
        onCallAction,
  }) {
    _channel.setMethodCallHandler((request) async {
      final args = request.arguments;
      if (request.method == 'resumeRelay') {
        await onResume(args is Map && args['powerResume'] == true);
        return true;
      }
      if (request.method != 'callAction') throw MissingPluginException();
      final displayed = _visible;
      if (args is! Map || displayed == null || _handled ||
          args['callId'] != displayed.id) {
        return false;
      }
      final action = args['action'];
      if (action is! String ||
          (action != 'answer' && action != 'reject' && action != 'show')) {
        return false;
      }
      if (action != 'show') {
        _handled = true;
        unawaited(_stop(displayed.id));
      }
      await onCallAction(action, displayed);
      return true;
    });
  }

  static Future<void> _invoke(String method, Map<String, String> args) async {
    try {
      await _channel.invokeMethod<Object?>(method, args);
    } on MissingPluginException {
      // The desktop remains usable on older runners without toast support.
    } on PlatformException {
      // A disabled alert must never delay or roll back relay delivery.
    }
  }

  static Future<void> message() => _invoke('notifyMessage', {
        'title': 'Stellar',
        'body': _labels.message,
      });

  static Future<void> _stop(String id) => _invoke('stopCall', {'callId': id});

  void sync(WindowsIncomingCall? next) {
    final previous = _visible;
    if (previous == next) return;
    if (previous != null && !_handled) unawaited(_stop(previous.id));
    _visible = next;
    _handled = false;
    if (next == null) return;
    final labels = _labels;
    unawaited(_invoke('notifyCall', {
      'callId': next.id,
      'title': 'Stellar',
      'body': next.group
          ? (next.video ? labels.groupVideo : labels.groupVoice)
          : (next.video ? labels.video : labels.voice),
      'answer': next.group ? labels.join : labels.answer,
      'decline': labels.decline,
    }));
  }

  void dispose() {
    _channel.setMethodCallHandler(null);
    sync(null);
  }
}

typedef WindowsIncomingCall = ({String id, bool video, bool group});

/// Both coordinator inputs have already passed the signed relay checks.
/// Reject an obsolete direct offer when waking after sleep.
WindowsIncomingCall? windowsIncomingCall({
  required CallSession? session,
  required CallSignal? offer,
  required GroupCallRoom? room,
}) {
  if (session != null && !session.isTerminal) {
    if (session.state != CallState.ringing ||
        session.callId.isEmpty ||
        session.remoteNickname?.isNotEmpty != true ||
        offer == null ||
        offer.type != 'offer' ||
        offer.session.callId != session.callId ||
        offer.session.chatId != session.chatId ||
        offer.session.kind != session.kind ||
        offer.session.remoteNickname != session.remoteNickname) {
      return null;
    }
    final sent = offer.payload['sentAt'];
    if (incomingRingTimeout(sent, windows: true) == Duration.zero) {
      return null;
    }
    return (id: session.callId, video: session.kind == CallKind.video, group: false);
  }
  if (room == null || !room.isIncoming || room.roomId.isEmpty) return null;
  return (id: room.roomId, video: room.video, group: true);
}

class _Labels {
  const _Labels(this.message, this.voice, this.video, this.groupVoice,
      this.groupVideo, this.answer, this.join, this.decline);

  final String message, voice, video, groupVoice, groupVideo, answer, join, decline;

  static _Labels forLanguage(String language) => switch (language) {
    'mk' => const _Labels('Нова порака', 'Дојдовен гласовен повик',
        'Дојдовен видеоповик', 'Групен гласовен повик', 'Групен видеоповик',
        'Прифати', 'Приклучи се', 'Одбиј'),
    'sq' => const _Labels('Mesazh i ri', 'Thirrje zanore hyrëse',
        'Videothirrje hyrëse', 'Thirrje zanore në grup', 'Videothirrje në grup',
        'Përgjigju', 'Bashkohu', 'Refuzo'),
    'ru' => const _Labels('Новое сообщение', 'Входящий аудиозвонок',
        'Входящий видеозвонок', 'Групповой аудиозвонок', 'Групповой видеозвонок',
        'Ответить', 'Присоединиться', 'Отклонить'),
    _ => const _Labels('New message', 'Incoming voice call',
        'Incoming video call', 'Group voice call', 'Group video call',
        'Answer', 'Join', 'Decline'),
  };
}
