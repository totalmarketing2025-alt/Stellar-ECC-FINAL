import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/delivery_scheduler.dart';
import '../../core/network/relay_client.dart';
import '../../core/storage/providers.dart';
import '../../core/network/envelope.dart';
import '../../core/network/push_notification_identity.dart';
import '../../data/repositories/chat_repository.dart';
import '../../domain/models/call_session.dart';
import '../../core/calls/call_signal_authenticator.dart';
import '../../core/calls/group_call_protocol.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'app_providers.dart';
import 'incoming_message_pulse.dart';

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
  bool _refreshing = false;
  bool _refreshNeeded = false;

  // Only called after the durable processed marker exists. Re-delivery
  // retries a failed ACK without decrypting the same message again.
  void _ack(RelayDelivery delivery) {
    final id = delivery.deliveryId;
    if (id == null || !_relayClient.ownsDelivery(delivery)) return;
    if (_disposed || !_acking.add(id)) return;
    unawaited(_relayClient.acknowledgeDelivery(id).catchError((Object error) {
      print('RELAY_ACK_RETRY_ON_REPLAY: ${error.runtimeType}');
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
      final bundle = await manager.buildLocalDirectoryBundle();
      if (_disposed || ref.read(localNicknameProvider) != nickname) return;
      await directory.updateBundle(nickname: nickname, preKeyBundle: bundle);
    } catch (error) {
      print('DIRECTORY_BUNDLE_REFRESH_ERROR: ${error.runtimeType}');
    } finally {
      _refreshing = false;
      if (_refreshNeeded) _scheduleRefresh();
    }
  }

  final Map<String, IdentityKey> _callIdentityCache =
      <String, IdentityKey>{};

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
    if (!Platform.isAndroid ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }

    final messageKey = messageNotificationKey(envelopeBytes);
    if (OpenedMessageNotificationWakes.consume(messageKey)) {
      print('ANDROID_MESSAGE_NOTIFICATION_ALREADY_OPENED');
      return;
    }
    try {
      final shown = await _foregroundPushChannel.invokeMethod<bool>(
        'showMessageNotification',
        messageKey,
      );
      if (shown != true) {
        print('ANDROID_MESSAGE_NOTIFICATION_BLOCKED');
      }
    } catch (error) {
      print('ANDROID_MESSAGE_NOTIFICATION_FAILED: $error');
    }
  }

  void start() {
    _subscription ??=
        _relayClient.incomingDelivery.listen((delivery) {
      final bytes = delivery.bytes;
      final deliveryId = delivery.deliveryId;
      print('RELAY_RECEIVE: envelope received (${bytes.length} bytes)');

      final timer = Stopwatch()..start();
      final call = DeliveryScheduler.isCall(bytes);
      _scheduler.add(call: call, process: () async {
        if (_disposed || !_relayClient.ownsDelivery(delivery)) return;
        final waitMs = timer.elapsedMilliseconds;
        try {
          final envelope = Envelope.decode(bytes);
          final database = ref.read(databaseProvider);

          final alreadyProcessed =
              await database.messageDao.isProcessedEnvelope(
            envelope.deliveryToken,
          );

          if (alreadyProcessed) {
            print(
              'RELAY_RECEIVE: envelope already processed; '
              'skipping Signal decrypt.',
            );

            if (deliveryId != null) {
              _ack(delivery);
            }

            return;
          }

          if (call) {
            final plaintextCall = utf8.decode(envelope.ciphertext);
            final senderNickname = delivery.senderNickname?.trim();

            if (senderNickname == null || senderNickname.isEmpty) {
              print(
                'CALL_SIGNAL_PLAINTEXT_REJECTED: '
                'missing relay sender identity',
              );
              return;
            }

            var result = await _routePlaintextCallSignal(
              plaintext: plaintextCall,
              senderNickname: senderNickname,
            );

            // The relay suppresses repeat signals on a live socket. Retry
            // transient Directory failures locally in the ordered call lane.
            for (final delay in [150, 450]) {
              if (result != _CallSignalRouteResult.retry) break;
              await Future<void>.delayed(Duration(milliseconds: delay));
              if (_disposed) return;
              result = await _routePlaintextCallSignal(
                plaintext: plaintextCall,
                senderNickname: senderNickname,
              );
            }
            if (result == _CallSignalRouteResult.retry) return;

            await database.messageDao.markEnvelopeProcessed(
              envelope.deliveryToken,
            );

            if (deliveryId != null) {
              _ack(delivery);
            }

            print(
              'CALL_SIGNAL_PLAINTEXT_ROUTED: '
              'sender=${delivery.senderNickname}',
            );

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
        } catch (e, stackTrace) {
          print('RELAY_RECEIVE_ERROR: $e');
          print('RELAY_RECEIVE_STACK: $stackTrace');
        } finally {
          print('RELAY_TIMING call=$call queueMs=$waitMs totalMs=${timer.elapsedMilliseconds}');
        }
      });
    });
  }

  Future<_CallSignalRouteResult> _routePlaintextCallSignal({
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

      IdentityKey? identityKey =
          _callIdentityCache[sender];

      if (identityKey == null) {
        final directoryClient =
            ref.read(directoryClientProvider);

        final remote =
            await directoryClient.lookupBundle(sender);

        identityKey = IdentityKey.fromBytes(
          base64Decode(remote.identityKey),
          0,
        );

        _callIdentityCache[sender] = identityKey;
      }

      // The directory identity key is the trust anchor.
      // Never trust senderIdentityKey from the plaintext call payload.
      var authenticatedPayload =
          CallSignalAuthenticator.verifyAndPreserveSignature(
        identityKey: identityKey,
        recipient: localNickname,
        payload: signal,
        signature: Uint8List.fromList(signature),
      );

      // If the cached identity failed, refresh it once. This handles
      // legitimate identity rotation without accepting an unverified sender.
      if (authenticatedPayload == null) {
        final remote = await ref.read(directoryClientProvider).lookupBundle(sender);
        final refreshedIdentity = IdentityKey.fromBytes(
          base64Decode(remote.identityKey),
          0,
        );
        _callIdentityCache[sender] = refreshedIdentity;
        authenticatedPayload =
            CallSignalAuthenticator.verifyAndPreserveSignature(
          identityKey: refreshedIdentity,
          recipient: localNickname,
          payload: signal,
          signature: Uint8List.fromList(signature),
        );
      }

      if (authenticatedPayload == null) {
        print(
          'CALL_SIGNAL_PERMANENT_REJECT: '
          'invalid identity signature '
          'sender=$sender',
        );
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
        print(
          'CALL_SIGNAL_PERMANENT_REJECT: '
          'replay sender=$sender '
          'callId=$callId '
          'type=$type',
        );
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

      print(
        'CALL_SIGNAL_AUTHENTICATED: '
        'type=$type '
        'callId=$callId '
        'kind=$kind '
        'remote=$sender',
      );

      return _CallSignalRouteResult.accepted;
    } catch (e, stackTrace) {
      print('CALL_SIGNAL_AUTH_ERROR: $e');
      print('CALL_SIGNAL_AUTH_STACK: $stackTrace');
      return _CallSignalRouteResult.retry;
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _refreshTimer?.cancel();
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
