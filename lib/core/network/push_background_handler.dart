import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/firebase_options.dart';
import '../calls/call_signal_authenticator.dart';
import '../calls/group_call_protocol.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'delivery_scheduler.dart';
import 'envelope.dart';
import 'relay_client.dart';
import 'push_handler.dart';
import '../storage/database.dart';
import '../storage/providers.dart';
import '../../presentation/state/app_providers.dart';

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
    } catch (error, stackTrace) {
      developer.log(
        'FIX5-B backgroundComplete failed.',
        name: 'stellar_ecc.push.background',
        error: error,
        stackTrace: stackTrace,
      );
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
      developer.log(
        'FIX5-B no local nickname; ending background sync.',
        name: 'stellar_ecc.push.background',
      );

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

    Future<bool> showVerifiedGroupInvitation({
      required String plaintext,
      required String senderNickname,
    }) async {
      try {
        const prefix = 'STELLAR_CALL_V1:';
        if (!plaintext.startsWith(prefix)) return false;

        final raw = jsonDecode(plaintext.substring(prefix.length));
        if (raw is! Map) return false;
        final payload = <String, dynamic>{
          for (final entry in raw.entries)
            entry.key.toString(): entry.value,
        };
        if (payload['type'] != 'group-invite' ||
            !GroupCallProtocol.isValidGroupSignal(payload)) {
          return false;
        }

        final sender = GroupCallProtocol.normalize(senderNickname);
        final roomId = payload['roomId'];
        final chatId = payload['chatId'];
        final kind = payload['kind'];
        final sentAt = payload['sentAt'];
        final signatureValue = payload.remove('signature');

        if (sender.isEmpty ||
            roomId is! String ||
            roomId.length != 32 ||
            !RegExp(r'^[a-f0-9]{32}').hasMatch(roomId) ||
            payload['callId'] != roomId ||
            chatId is! String ||
            chatId.isEmpty ||
            (kind != 'voice' && kind != 'video') ||
            sentAt is! int ||
            (DateTime.now().millisecondsSinceEpoch - sentAt).abs() >
                const Duration(seconds: 45).inMilliseconds ||
            signatureValue is! String ||
            signatureValue.trim().isEmpty ||
            signatureValue.length > 256) {
          return false;
        }

        final signature = Uint8List.fromList(base64Decode(signatureValue));
        if (signature.length != 64) return false;

        final directoryClient =
            providerContainer.read(directoryClientProvider);
        final remote = await directoryClient.lookupBundle(sender);
        final identityKey = IdentityKey.fromBytes(
          base64Decode(remote.identityKey),
          0,
        );
        final authenticated = CallSignalAuthenticator.verifyAndPreserveSignature(
          identityKey: identityKey,
          recipient: nickname,
          payload: payload,
          signature: signature,
        );
        if (authenticated == null) return false;

        final chat = await db.chatDao.byId(chatId);
        if (chat == null || chat['chat_type'] != 'group') return false;
        final rows = await db.chatDao.groupMembers(chatId);
        final members = GroupCallProtocol.members(
          rows.map((row) => row['nickname']?.toString() ?? ''),
        );
        if (!GroupCallProtocol.validMembers(members, nickname) ||
            !members.contains(sender) ||
            GroupCallProtocol.membershipDigest(members) !=
                payload['membersDigest']) {
          return false;
        }

        // Keep the invite envelope queued for the foreground coordinator.
        final shown = await backgroundChannel.invokeMethod<bool>(
          'registerVerifiedGroupInvitation',
          {'roomId': roomId},
        );
        developer.log(
          shown == true
              ? 'Verified background group invitation notification shown.'
              : 'Verified background group invitation notification blocked.',
          name: 'stellar_ecc.push.background',
        );
        return shown == true;
      } catch (error, stackTrace) {
        developer.log(
          'Background group invitation verification failed.',
          name: 'stellar_ecc.push.background',
          error: error,
          stackTrace: stackTrace,
        );
        return false;
      }
    }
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

    late final StreamSubscription<RelayDelivery> subscription;

    var generation = 0;
    void signalActivity() {
      unawaited(backgroundChannel.invokeMethod<void>('relayActivity', ++generation));
    }
    backgroundChannel.setMethodCallHandler((call) async {
      if (call.method != 'drain') throw MissingPluginException();
      if (call.arguments != generation || completed) return;
      await processingQueue;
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
              developer.log(
                'FIX5-D encrypted envelope received: '
                '${bytes.length} bytes',
                name: 'stellar_ecc.push.background',
              );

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
                developer.log(
                  'FIX5-D envelope already processed; '
                  'skipping Signal decrypt.',
                  name: 'stellar_ecc.push.background',
                );

                if (deliveryId != null && client.ownsDelivery(delivery)) {
                  confirm(deliveryId);
                }

                return;
              }

              if (DeliveryScheduler.isCall(bytes)) {
                final plaintextCall = utf8.decode(envelope.ciphertext);
                final sender = delivery.senderNickname?.trim();
                if (sender != null && sender.isNotEmpty &&
                    !(await providerContainer.read(blockedUsersProvider.future))
                        .contains(sender.toLowerCase())) {
                  await showVerifiedGroupInvitation(
                    plaintext: plaintextCall,
                    senderNickname: sender,
                  );
                }
                // Call signals have their own authenticated foreground
                // router. Leave them unprocessed and unacknowledged here.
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
            } catch (error, stackTrace) {
              // No processed marker and no Relay ACK are written when
              // decrypt/application processing fails. The queued envelope
              // therefore remains retryable.
              processingFailed = true;

              developer.log(
                'FIX10 envelope processing failed; '
                'leaving delivery queued for retry.',
                name: 'stellar_ecc.push.background',
                error: error,
                stackTrace: stackTrace,
              );
            }
          },
        );

      },
    );

    await client.connect(peer: nickname);
    if (!completed) signalActivity();
  } catch (error, stackTrace) {
    developer.log(
      'FIX5-B background message sync failed.',
      name: 'stellar_ecc.push.background',
      error: error,
      stackTrace: stackTrace,
    );

    await complete(
      success: false,
    );
  }
}
