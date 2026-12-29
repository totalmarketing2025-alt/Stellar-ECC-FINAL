import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/firebase_options.dart';
import '../calls/call_signal_cipher.dart';
import '../calls/group_invite_handoff.dart';
import 'delivery_scheduler.dart';
import 'envelope.dart';
import 'relay_client.dart';
import 'push_handler.dart';
import '../storage/database.dart';
import '../storage/providers.dart';
import '../../presentation/state/app_providers.dart';
import '../security/debug_event.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(
  RemoteMessage message,
) async {
  await stellarPushBackgroundMain();
}

@pragma('vm:entry-point')
Future<void> stellarPushBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();

  const backgroundChannel =
      MethodChannel('ecc.stellar.app/push_background');

  final wipePending =
      await backgroundChannel.invokeMethod<bool>('hasPendingLocalWipe') ??
          false;
  if (wipePending) {
    await backgroundChannel.invokeMethod<bool>('backgroundComplete', true);
    return;
  }

  StellarDatabase? database;
  ProviderContainer? container;
  RelayClient? relayClient;

  // FIX4:
  // Keep token-registration failure separate so the native
  // WorkManager job can retry when FCM registration fails.
  var tokenRegistrationFailed = false;



  var completed = false;

  Future<void> complete({
    bool success = true,
  }) async {
    if (completed) {
      return;
    }

    completed = true;



    try {
      await relayClient?.disconnect();
    } catch (_) {}

    try {
      container?.dispose();
    } catch (_) {}

    try {
      database?.close();
    } catch (_) {}

    try {
      await backgroundChannel.invokeMethod(
        'backgroundComplete',
        success,
      );
    } catch (_) {
      debugEvent('BACKGROUND_COMPLETE_FAILED');
    }
  }

  try {
    final registerToken = await backgroundChannel.invokeMethod<bool>(
      'needsTokenRegistration',
    ) == true;

    // Open the SAME SQLCipher database used by the application.
    // ----------------------------------------------------------
    final db = await StellarDatabase.open();
    database = db;

    // ----------------------------------------------------------
    // Create an isolated ProviderContainer using the same DB.
    // ----------------------------------------------------------
    final providerContainer = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
      ],
    );
    container = providerContainer;

    final keyStore =
        providerContainer.read(platformKeyStoreProvider);

    final nicknameBytes =
        await keyStore.readSecret(
      'stellar.local_nickname',
    );

    final nickname = nicknameBytes == null
        ? null
        : String.fromCharCodes(
            nicknameBytes,
          ).trim().toLowerCase();

    if (nickname == null || nickname.isEmpty) {
      debugEvent('BACKGROUND_IDENTITY_MISSING');

      await complete();
      return;
    }

    // ----------------------------------------------------------
    // Use the EXISTING RelayClient.
    // This automatically performs the Signal identity relay auth.
    // ----------------------------------------------------------
    final client =
        providerContainer.read(relayClientProvider);
    relayClient = client;

    providerContainer.read(localNicknameProvider.notifier)
        .restoreBackgroundIdentity(nickname);
    final chatRepository =
        providerContainer.read(chatRepositoryProvider);

    // ----------------------------------------------------------
    // WorkManager retries a failed token refresh. Ordinary inbox wakes
    // skip Firebase startup and Directory registration entirely.
    Future<void> refreshToken() async {
      try {
        await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
        final pushHandler = PushHandler(
          relayClient: client,
          messaging: FirebaseMessaging.instance,
          directoryClient: providerContainer.read(directoryClientProvider),
          sessionManager: providerContainer.read(sessionManagerProvider),
          getLocalNickname: () async => nickname,
        );
        await pushHandler.registerTokenOnce();
      } catch (_) {
        tokenRegistrationFailed = true;
      }
    }

    final registration = registerToken ? refreshToken() : Future<void>.value();

    var processingQueue = Future<void>.value();

    final acknowledgements = <Future<void>>{};
    var processingFailed = false;

    void confirm(int id) {
      late final Future<void> task;
      task = client.acknowledgeDelivery(id).catchError((Object error) {
        processingFailed = true;
      }).whenComplete(() { acknowledgements.remove(task); });
      acknowledgements.add(task);
    }

    // The roster may be queued behind the invite on this same connection.
    // Keep only bounded, encrypted deliveries for a final pass after draining.
    final pendingInvites = <String, RelayDelivery>{};
    Future<void> receiveInvite(RelayDelivery delivery, Envelope envelope,
        String sender, {bool retry = false}) async {
      final status = await GroupInviteHandoff.process(
        db: db,
        cipher: client.callCipher!,
        envelope: envelope,
        sender: sender,
        recipient: nickname,
        background: true,
        readBlocked: () async {
          // A foreground engine may edit the list while this worker drains.
          final blocked = await providerContainer.read(blockedStoreProvider).read();
          if (!client.ownsDelivery(delivery) || completed) {
            throw StateError('Inactive call identity');
          }
          return blocked;
        },
        onReady: (signed, roomId) async {
          await backgroundChannel.invokeMethod<bool>(
            'registerVerifiedGroupInvitation',
            {'roomId': roomId},
          );
          debugEvent('BACKGROUND_INVITATION_CHECKED');
        },
      );
      final key = base64Encode(envelope.deliveryToken);
      if (status == GroupInviteStatus.waitingForMembers) {
        if (!retry && pendingInvites.length < 16) pendingInvites[key] = delivery;
      } else {
        pendingInvites.remove(key);
      }
      if (status == GroupInviteStatus.processed && delivery.deliveryId != null &&
          client.ownsDelivery(delivery)) {
        confirm(delivery.deliveryId!);
      }
    }

    late final StreamSubscription<RelayDelivery> subscription;

    var generation = 0;
    void signalActivity() {
      unawaited(backgroundChannel.invokeMethod<void>('relayActivity', ++generation));
    }
    backgroundChannel.setMethodCallHandler((call) async {
      if (call.method != 'drain') throw MissingPluginException();
      if (call.arguments != generation || completed) return;
      await processingQueue;
      if (call.arguments != generation || completed) return;
      for (final invite in pendingInvites.values.toList()) {
        if (!client.ownsDelivery(invite)) continue;
        try {
          await receiveInvite(invite, Envelope.decode(invite.bytes),
              invite.senderNickname!.trim().toLowerCase(), retry: true);
        } catch (_) {
          processingFailed = true;
          debugEvent('BACKGROUND_INVITATION_FAILED');
        }
      }
      await Future.wait(acknowledgements.toList());
      await registration;
      if (call.arguments != generation || completed) return;
      await subscription.cancel();
      await complete(success: !processingFailed && !tokenRegistrationFailed);
    });
    subscription =
        client.incomingDelivery.listen(
      (delivery) {
        final bytes = delivery.bytes;
        final deliveryId = delivery.deliveryId;
        signalActivity();

        processingQueue = processingQueue.then(
          (_) async {
            try {
              debugEvent('BACKGROUND_DELIVERY_RECEIVED');

              // The envelope delivery token is the persistent application
              // dedupe key. Relay delivery IDs are transport-local and must
              // not be used for decrypt deduplication.
              if (!client.ownsDelivery(delivery)) return;
              final envelope =
                  Envelope.decode(bytes);

              final alreadyProcessed =
                  await db.messageDao
                      .isProcessedEnvelope(
                    envelope.deliveryToken,
                  );

              if (alreadyProcessed) {
                debugEvent('BACKGROUND_DELIVERY_DUPLICATE');

                if (deliveryId != null && client.ownsDelivery(delivery)) {
                  confirm(deliveryId);
                }

                return;
              }

              if (DeliveryScheduler.isCall(bytes)) {
                final sender = delivery.senderNickname?.trim().toLowerCase() ?? '';
                if (CallSignalCipher.backgroundInvite(envelope.ciphertext) &&
                    sender.isNotEmpty) {
                  await receiveInvite(delivery, envelope, sender);
                }
                // Successful notifications still need foreground dispatch.
                return;
              }

              await db.messageDao.processDeliveryOnce(envelope.deliveryToken, () async {
                final decrypted = await chatRepository.decryptEnvelope(
                  rawEnvelope: bytes,
                  senderNickname: delivery.senderNickname,
                );
                await chatRepository.receiveDecryptedEnvelope(decrypted: decrypted);
                await db.messageDao.markEnvelopeProcessed(envelope.deliveryToken);
              });

              if (deliveryId != null && client.ownsDelivery(delivery)) {
                confirm(deliveryId);
              }
            } catch (_) {
              // No processed marker and no Relay ACK are written when
              // decrypt/application processing fails. The queued envelope
              // therefore remains retryable.
              processingFailed = true;

              debugEvent('BACKGROUND_DELIVERY_RETRY');
            }
          },
        );

      },
    );

    await client.connect(peer: nickname);
    if (!completed) signalActivity();
  } catch (_) {
    debugEvent('BACKGROUND_SYNC_FAILED');

    await complete(
      success: false,
    );
  }
}
