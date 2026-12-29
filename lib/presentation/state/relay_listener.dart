import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/delivery_scheduler.dart';
import '../../core/network/relay_client.dart';
import '../../core/storage/providers.dart';
import '../../core/network/envelope.dart';
import '../../core/network/push_notification_identity.dart';
import '../../core/windows/windows_notifications.dart';
import '../../data/repositories/chat_repository.dart';
import '../../domain/models/call_session.dart';
import '../../core/calls/call_signal_authenticator.dart';
import '../../core/calls/call_signal_cipher.dart';
import '../../core/calls/group_call_protocol.dart';
import '../../core/calls/group_invite_handoff.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'app_providers.dart';
import 'incoming_message_pulse.dart';
import '../../core/security/debug_event.dart';

enum _CallSignalRouteResult {
  accepted,
  rejected,
  retry,
}

class RelayListener {
  RelayListener({
    required this.ref,
    required RelayClient relayClient,
    required ChatRepository chatRepository,
  }) : _relayClient = relayClient,
       _chatRepository = chatRepository;

  final Ref ref;
  final RelayClient _relayClient;
  final ChatRepository _chatRepository;

  StreamSubscription<RelayDelivery>? _subscription;
  final _scheduler = DeliveryScheduler();
  final _acking = <int>{};
  bool _disposed = false;
  Timer? _refreshTimer;
  Timer? _renewal;
  final _inviteRetries = <String, Timer>{};
  StreamSubscription<bool>? _connection;

  // Cover an offline launch, a restored account, and a long-running desktop.
  // Use the normal bundle PUT, never auto-register an expired identity.
  void _scheduleRenewal(Duration delay) {
    if (_disposed) return;
    _renewal?.cancel();
    _renewal = Timer(delay, () {
      if (_disposed) return;
      final nickname = ref.read(localNicknameProvider);
      if (nickname == null || nickname.isEmpty) return;
      if (ref.read(sessionManagerProvider).needsBundleRefresh(nickname)) {
        if (_relayClient.isConnected) _scheduleRefresh();
        _scheduleRenewal(const Duration(minutes: 5));
      } else {
        _scheduleRenewal(const Duration(days: 1));
      }
    });
  }
  bool _refreshing = false;
  bool _refreshNeeded = false;

  // Only called after the durable processed marker exists. Re-delivery
  // retries a failed ACK without decrypting the same message again.
  void _ack(RelayDelivery delivery) {
    final id = delivery.deliveryId;
    if (id == null || !_relayClient.ownsDelivery(delivery)) return;
    if (_disposed || !_acking.add(id)) return;
    unawaited(_relayClient.acknowledgeDelivery(id).catchError((Object error) {
      debugEvent('RELAY_ACK_RETRY_ON_REPLAY');
    }).whenComplete(() { _acking.remove(id); }));
  }

  void _scheduleRefresh() {
    if (_disposed) return;
    _refreshNeeded = true;
    if (_refreshing || _refreshTimer != null) return;
    _refreshTimer = Timer(const Duration(milliseconds: 350), () {
      _refreshTimer = null;
      unawaited(_refreshBundle());
    });
  }

  Future<void> _refreshBundle() async {
    if (_disposed) return;
    _refreshNeeded = false;
    _refreshing = true;
    try {
      final nickname = ref.read(localNicknameProvider);
      if (nickname == null || nickname.isEmpty) return;
      final manager = ref.read(sessionManagerProvider);
      final directory = ref.read(directoryClientProvider);
      await manager.ensureMinimumPreKeys();
      if (_disposed) return;
      final bundle = await manager.buildLocalDirectoryBundle(nickname: nickname);
      if (_disposed || ref.read(localNicknameProvider) != nickname) return;
      await directory.updateBundle(nickname: nickname, preKeyBundle: bundle);
      if (!_disposed) manager.markBundlePublished(nickname);
    } catch (_) {
      debugEvent('DIRECTORY_BUNDLE_REFRESH_ERROR');
    } finally {
      _refreshing = false;
      if (_refreshNeeded) _scheduleRefresh();
    }
  }


  // Application-level replay protection for authenticated call signals.
  // A copied valid call signal can otherwise be placed into a fresh
  // relay envelope with a new delivery token.
  final Map<String, DateTime> _acceptedCallSignals =
      <String, DateTime>{};

  static const _callPrefix = DeliveryScheduler.prefix;
  static const _maxAcceptedCallSignals = 512;
  static const _callReplayRetention = Duration(minutes: 4);
  static const _foregroundPushChannel =
      MethodChannel('ecc.stellar.app/push_foreground');

  Future<void> _notifyAndroidIncomingMessage(
    List<int> envelopeBytes,
  ) async {
    if (!Platform.isAndroid) return;
    final messageKey = messageNotificationKey(envelopeBytes);
    try {
      final shown = await _foregroundPushChannel.invokeMethod<bool>(
        'showMessageNotification',
        messageKey,
      );
      if (shown != true) {
        debugEvent('ANDROID_MESSAGE_NOTIFICATION_BLOCKED');
      }
    } catch (_) {
      debugEvent('ANDROID_MESSAGE_NOTIFICATION_FAILED');
    }
  }

  void start() {
    _scheduleRenewal(const Duration(seconds: 12));
    _connection ??= _relayClient.connectionStateChanges.listen((connected) {
      if (connected) _scheduleRenewal(const Duration(seconds: 3));
    });
    void receive(RelayDelivery delivery) {
      final bytes = delivery.bytes;
      final deliveryId = delivery.deliveryId;
      debugEvent('RELAY_RECEIVE');

      final call = DeliveryScheduler.isCall(bytes);
      _scheduler.add(call: call, process: () async {
        if (_disposed || !_relayClient.ownsDelivery(delivery)) return;
        try {
          final envelope = Envelope.decode(bytes);
          final database = ref.read(databaseProvider);

          final alreadyProcessed =
              await database.messageDao.isProcessedEnvelope(
            envelope.deliveryToken,
          );

          if (alreadyProcessed) {
            debugEvent('RELAY_DUPLICATE');

            if (deliveryId != null) {
              _ack(delivery);
            }

            return;
          }

          if (call) {
            final sender = delivery.senderNickname?.trim().toLowerCase() ?? '';
            final frame = envelope.ciphertext;
            final token = envelope.deliveryToken;
            Future<Set<String>> readBlocked() async {
              final blocked = await ref.read(blockedUsersProvider.future);
              if (_disposed || !_relayClient.ownsDelivery(delivery)) {
                throw StateError('Inactive call identity');
              }
              return blocked;
            }

            Future<void> dispatch(String signed) async {
              if (_disposed || !_relayClient.ownsDelivery(delivery)) {
                throw StateError('Inactive call identity');
              }
              final result = await _routeSignedCallSignal(
                plaintext: signed, senderNickname: sender);
              if (result == _CallSignalRouteResult.retry) {
                throw StateError('Call routing unavailable');
              }
              if (CallSignalCipher.consumesPreKey(frame)) _scheduleRefresh();
            }

            if (sender.isNotEmpty && CallSignalCipher.backgroundInvite(frame)) {
              final key = base64Encode(token);
              final status = await GroupInviteHandoff.process(
                db: database,
                cipher: _relayClient.callCipher!,
                envelope: envelope,
                sender: sender,
                recipient: ref.read(localNicknameProvider)?.trim().toLowerCase() ?? '',
                background: false,
                readBlocked: readBlocked,
                onReady: (signed, _) => dispatch(signed),
              );
              if (status == GroupInviteStatus.waitingForMembers) {
                // Release the delivery claim and call queue while chat metadata
                // arrives. Replays use the cached signature until its deadline.
                if (!_disposed && _inviteRetries.length < 16) {
                  _inviteRetries.putIfAbsent(key, () => Timer(const Duration(seconds: 1), () {
                    _inviteRetries.remove(key);
                    if (!_disposed) receive(delivery);
                  }));
                }
                return;
              }
              _inviteRetries.remove(key)?.cancel();
              if (deliveryId != null) _ack(delivery);
              return;
            }

            await database.messageDao.processDeliveryOnce(token, () async {
              if (_disposed || !_relayClient.ownsDelivery(delivery)) {
                throw StateError('Inactive call identity');
              }
              if (sender.isNotEmpty && CallSignalCipher.isEncrypted(frame) &&
                  !(await readBlocked()).contains(sender)) {
                await dispatch(await _relayClient.callCipher!.open(sender, frame));
              }
              // Legacy unencrypted frames are never dispatched.
              await database.messageDao.markEnvelopeProcessed(token);
            });
            if (deliveryId != null) _ack(delivery);
            return;
          }

          await database.messageDao.processDeliveryOnce(envelope.deliveryToken, () async {
            if (_disposed || !_relayClient.ownsDelivery(delivery)) {
              throw StateError('Inactive relay session');
            }
            final decrypted = await _chatRepository.decryptEnvelope(
              rawEnvelope: bytes,
              senderNickname: delivery.senderNickname,
            );
            final message = await _chatRepository.receiveDecryptedEnvelope(
              decrypted: decrypted,
            );
            await database.messageDao.markEnvelopeProcessed(envelope.deliveryToken);
            if (message != null && !_disposed) {
              notifyStellarIncomingMessage();
              unawaited(_notifyAndroidIncomingMessage(bytes));
              if (Platform.isWindows) unawaited(WindowsNotifications.message());
            }
          });

          /*
           * A queued relay envelope is removed from the server
           * only after the complete Signal decrypt + DB processing
           * path succeeds.
           */
          if (deliveryId != null) {
            _ack(delivery);
          }

          // V2 regular Signal frames do not consume a one-time prekey.
          // V1 does not advertise a type, so retain refresh for legacy peers.
          if (envelope.ciphertextType != 2) _scheduleRefresh();
        } catch (_) {
          debugEvent('RELAY_RECEIVE_ERROR');
        }
      });
    }
    _subscription ??= _relayClient.incomingDelivery.listen(receive);
  }

  Future<_CallSignalRouteResult> _routeSignedCallSignal({
    required String plaintext,
    required String senderNickname,
  }) async {
    try {
      final raw = jsonDecode(
        plaintext.substring(_callPrefix.length),
      );

      if (raw is! Map) {
        return _CallSignalRouteResult.rejected;
      }

      final signal = <String, dynamic>{
        for (final entry in raw.entries)
          entry.key.toString(): entry.value,
      };

      final signatureValue = signal.remove('signature');

      if (signatureValue is! String ||
          signatureValue.trim().isEmpty) {
        return _CallSignalRouteResult.rejected;
      }

      Uint8List signature;
      try {
        signature = Uint8List.fromList(base64Decode(signatureValue));
      } catch (_) {
        return _CallSignalRouteResult.rejected;
      }

      if (signature.length != 64) {
        return _CallSignalRouteResult.rejected;
      }

      final sender = senderNickname.trim().toLowerCase();

      if (sender.isEmpty) {
        return _CallSignalRouteResult.rejected;
      }

      final localNickname =
          ref.read(localNicknameProvider)?.trim().toLowerCase();

      if (localNickname == null || localNickname.isEmpty) {
        return _CallSignalRouteResult.retry;
      }

      // Bind the inner signature to the same identity that decrypted
      // the Signal frame. Never replace a contact pin on signature failure.
      final trust = ref.read(databaseProvider).contactTrust.read(sender, 1);
      if (trust == null || trust.changed) return _CallSignalRouteResult.rejected;
      final authenticatedPayload =
          CallSignalAuthenticator.verifyAndPreserveSignature(
        identityKey: IdentityKey.fromBytes(trust.pinned, 0),
        recipient: localNickname,
        payload: signal,
        signature: signature,
      );
      if (authenticatedPayload == null) {
        debugEvent('CALL_SIGNAL_PERMANENT_REJECT');
        return _CallSignalRouteResult.rejected;
      }

      if ((await ref.read(blockedUsersProvider.future)).contains(sender)) {
        return _CallSignalRouteResult.rejected;
      }
      final type = signal['type'];
      final callId = signal['callId'];
      final kind = signal['kind'];
      final chatId = signal['chatId'];

      const allowedCallSignalTypes = <String>{
        'offer',
        'answer',
        'ice-candidate',
        'ice-restart-request',
        'ice-restart-offer',
        'ice-restart-answer',
        'reject',
        'end',
        'busy',
        'media-state',
        'media-negotiate-request',
        'media-offer',
        'media-answer',
        'group-upgrade-complete',
      };

      if (type is! String ||
          (!allowedCallSignalTypes.contains(type) &&
              !GroupCallProtocol.types.contains(type))) {
        return _CallSignalRouteResult.rejected;
      }

      if (GroupCallProtocol.types.contains(type) &&
          !GroupCallProtocol.isValidGroupSignal(signal)) {
        return _CallSignalRouteResult.rejected;
      }

      if (callId is! String || callId.isEmpty) {
        return _CallSignalRouteResult.rejected;
      }

      if (chatId is! String || chatId.isEmpty) {
        return _CallSignalRouteResult.rejected;
      }

      if (kind != 'voice' && kind != 'video') {
        return _CallSignalRouteResult.rejected;
      }

      final sentAt = signal['sentAt'];

      if (sentAt is! int) {
        return _CallSignalRouteResult.rejected;
      }

      /*
       * Replay protection happens only after:
       *   1. payload parsing
       *   2. schema validation
       *   3. identity lookup
       *   4. cryptographic signature verification
       *
       * The relay delivery token is deliberately not used because the
       * same authenticated plaintext can be copied into a new envelope.
       */
      final replayKey = <String>[
        sender,
        localNickname,
        callId,
        type,
        kind,
        chatId,
        sentAt.toString(),
        base64Encode(signature),
      ].join('|');

      final now = DateTime.now();

      _acceptedCallSignals.removeWhere(
        (_, acceptedAt) =>
            now.difference(acceptedAt) > _callReplayRetention,
      );

      if (_acceptedCallSignals.containsKey(replayKey)) {
        debugEvent('CALL_SIGNAL_REPLAY_REJECTED');
        return _CallSignalRouteResult.rejected;
      }

      if (_acceptedCallSignals.length >= _maxAcceptedCallSignals) {
        final oldest = _acceptedCallSignals.entries.reduce(
          (a, b) => a.value.isBefore(b.value) ? a : b,
        );

        _acceptedCallSignals.remove(oldest.key);
      }

      _acceptedCallSignals[replayKey] = now;

      // Preserve the verified signature for group-call replay protection.
      signal
        ..clear()
        ..addAll(authenticatedPayload);

      final session = CallSession(
        callId: callId,
        chatId: chatId,
        kind: kind == 'video'
            ? CallKind.video
            : CallKind.voice,
        state: type == 'offer'
            ? CallState.ringing
            : CallState.connecting,
        remoteNickname: sender,
      );

      ref
          .read(callSignalRouterProvider)
          .dispatch(
            session: session,
            type: type,
            payload: signal,
          );

      debugEvent('CALL_SIGNAL_AUTHENTICATED');

      return _CallSignalRouteResult.accepted;
    } catch (_) {
      debugEvent('CALL_SIGNAL_AUTH_ERROR');
      return _CallSignalRouteResult.retry;
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _refreshTimer?.cancel();
    _renewal?.cancel();
    for (final timer in _inviteRetries.values) {
      timer.cancel();
    }
    _inviteRetries.clear();
    await _connection?.cancel();
    await _subscription?.cancel();
    _subscription = null;
  }
}

final relayListenerProvider = Provider<RelayListener?>((ref) {
  final nickname = ref.watch(localNicknameProvider);

  if (nickname == null || nickname.isEmpty) {
    return null;
  }

  final listener = RelayListener(
    ref: ref,
    relayClient: ref.watch(relayClientProvider),
    chatRepository: ref.watch(chatRepositoryProvider),
  );

  listener.start();

  ref.onDispose(listener.dispose);

  return listener;
});
