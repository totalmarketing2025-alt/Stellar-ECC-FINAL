import 'dart:async';
import '../../core/security/blocked_users.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/providers.dart';
import '../../core/security/platform_key_store.dart';
import '../../core/crypto/signal_stores.dart';
import '../../core/crypto/session_manager.dart';
import '../../core/crypto/group_crypto.dart';
import '../../core/network/relay_client.dart';
import '../../core/network/directory_client.dart';
import '../../core/guard/guard_case_service.dart';
import '../../core/security/account_deletion_service.dart';
import '../../core/media/media_attachment_service.dart';
import '../../core/profile/profile_photo_service.dart';
import '../../core/profile/profile_photo_sync_service.dart';
import '../../core/moderation/moderation_client.dart';
import '../../core/stories/stories_service.dart';
import '../../core/moderation/moderation_admin_client.dart';
import '../../core/calls/call_signal_router.dart';
import '../../core/calls/call_coordinator.dart';
import '../../core/calls/call_platform_bridge.dart';
import '../../core/calls/minimized_call.dart';
import '../../core/calls/call_service.dart';
import '../../core/calls/call_signal_cipher.dart';
import '../../core/calls/call_compatibility.dart';
import '../../core/calls/group_call_coordinator.dart';
import '../../data/repositories/chat_repository.dart';
import '../../domain/models/chat.dart';
import '../../domain/models/contact.dart';
import '../../domain/models/message.dart';
import '../../core/security/debug_event.dart';

const _relayUrl =
    'wss://stellar-ecc-final.totalmarketing2025.workers.dev/v1/connect';
const _directoryUrl =
    'https://stellar-ecc-directory.totalmarketing2025.workers.dev';
const _moderationUrl =
    'https://stellar-ecc-final.totalmarketing2025.workers.dev';

class AttachmentUploadProgress {
  const AttachmentUploadProgress(this.receivedBytes, this.totalBytes);

  final int receivedBytes;
  final int totalBytes;
}

final attachmentUploadProgressProvider =
    StateProvider<Map<String, AttachmentUploadProgress>>((ref) => {});

/// Call UI may be minimized while the shared call coordinator keeps media alive.
final minimizedCallProvider = StateProvider<MinimizedCall?>((ref) => null);
final restoredCallSpeakerOnProvider = StateProvider<bool?>((ref) => null);

final platformKeyStoreProvider = Provider<PlatformKeyStore>(
  (ref) => PlatformKeyStore(),
);

final identityKeyStoreProvider = Provider<StellarIdentityKeyStore>((ref) {
  return StellarIdentityKeyStore(
    ref.watch(databaseProvider),
    ref.watch(platformKeyStoreProvider),
  );
});

final sessionManagerProvider = Provider<SessionManager>((ref) {
  final db = ref.watch(databaseProvider);
  return SessionManager(
    identityStore: ref.watch(identityKeyStoreProvider),
    preKeyStore: StellarPreKeyStore(db),
    signedPreKeyStore: StellarSignedPreKeyStore(db),
    sessionStore: StellarSessionStore(db),
  );
});

final moderationAdminClientProvider =
    Provider<ModerationAdminClient>((ref) {
  final client = ModerationAdminClient(
    baseUrl: _moderationUrl,
  );

  ref.onDispose(client.logout);

  return client;
});

final moderationClientProvider = Provider<ModerationClient>((ref) {
  final client = ModerationClient(
    baseUrl: _moderationUrl,
    identityStore: ref.watch(identityKeyStoreProvider),
  );

  ref.onDispose(client.dispose);

  return client;
});

final storiesServiceProvider = Provider<StoriesService>((ref) {
  return StoriesService(
    moderationClient: ref.watch(moderationClientProvider),
    sessionManager: ref.watch(sessionManagerProvider),
    directoryClient: ref.watch(directoryClientProvider),
    keyStore: ref.watch(platformKeyStoreProvider),
  );
});

final directoryClientProvider = Provider<DirectoryClient>((ref) {
  final client = DirectoryClient(baseUrl: _directoryUrl);

  ref.onDispose(client.dispose);

  return client;
});

final accountDeletionServiceProvider = Provider<AccountDeletionService>((ref) {
  return AccountDeletionService(
    directoryClient: ref.watch(directoryClientProvider),
    identityKeyStore: ref.watch(identityKeyStoreProvider),
  );
});

final guardCaseServiceProvider = Provider<GuardCaseService>((ref) {
  return GuardCaseService(
    directoryClient: ref.watch(directoryClientProvider),
    keyStore: ref.watch(platformKeyStoreProvider),
    identityStore: ref.watch(identityKeyStoreProvider),
  );
});

// Separate provider permits isolated Guard widget tests without initializing
// the application's relay connection or secure nickname controller.
final guardNicknameProvider = Provider<String?>((ref) =>
    ref.watch(localNicknameProvider));

final relayClientProvider = Provider<RelayClient>((ref) {
  final client = RelayClient(
    relayUrl: _relayUrl,
    callCipher: CallSignalCipher(ref.watch(sessionManagerProvider),
        ref.watch(directoryClientProvider).lookupBundle),
    identityStore: ref.watch(identityKeyStoreProvider),
  );
  ref.onDispose(() => unawaited(client.dispose()));
  return client;
});

final callSignalRouterProvider = Provider<CallSignalRouter>((ref) {
  final router = CallSignalRouter();
  ref.onDispose(router.dispose);
  return router;
});

final callPlatformBridgeProvider = Provider<CallPlatformBridge>((ref) {
  final bridge = CallPlatformBridge();
  ref.onDispose(bridge.dispose);
  return bridge;
});

final callServiceProvider = Provider<CallService>((ref) {
  final nickname = ref.watch(localNicknameProvider);
  if (nickname == null || nickname.isEmpty) {
    throw StateError('localNicknameProvider must be set before callServiceProvider is used');
  }

  final service = CallService(
    relayClient: ref.watch(relayClientProvider),
    sessionManager: ref.watch(sessionManagerProvider),
    platformBridge: ref.watch(callPlatformBridgeProvider),
    directoryClient: ref.watch(directoryClientProvider),
    localNickname: nickname,
  );
  ref.onDispose(service.end);
  return service;
});

final callCompatibilityProvider = Provider<CallCompatibility>((ref) =>
    CallCompatibility(
      lookup: ref.watch(directoryClientProvider).lookupBundle,
      trust: ref.watch(databaseProvider).contactTrust,
      blocked: () => ref.read(blockedUsersProvider.future),
    ));

final Provider<CallCoordinator> callCoordinatorProvider = Provider<CallCoordinator>((ref) {
  final coordinator = CallCoordinator(
    checkCallPeers: ref.watch(callCompatibilityProvider).requireAll,
    isBlocked: (peer) async =>
        (await ref.read(blockedUsersProvider.future)).contains(peerKey(peer)),
    signalRouter: ref.watch(callSignalRouterProvider),
    callService: ref.watch(callServiceProvider),
    platformBridge: ref.watch(callPlatformBridgeProvider),
    isGroupCallActive: () =>
        ref.read(groupCallCoordinatorProvider).activeRoom != null,
    groupUpgradeRoomForPeer: (peer) =>
        ref.read(groupCallCoordinatorProvider).groupUpgradeRoomForPeer(peer),
    isGroupUpgradeReady: (roomId) =>
        ref.read(groupCallCoordinatorProvider).isGroupUpgradeReady(roomId),
    resolveDirectChat: (peer) => ref.read(chatRepositoryProvider)
        .findDirectChatId(peerName: peer, peerDeviceId: 1),
    onCallHistoryEvent: (event) async {
      final repo = ref.read(chatRepositoryProvider);

      // Direct-chat IDs are local to each device. Incoming call signals carry
      // the caller's ID, so resolve history against the authenticated peer
      // before falling back to the event's original ID.
      Map<String, Object?>? chatRow;
      final peer = event.remoteNickname?.trim();
      if (peer != null && peer.isNotEmpty) {
        chatRow = await repo.db.chatDao.directByPeer(peer);
      }
      chatRow ??= await repo.db.chatDao.byId(event.chatId);
      if (chatRow == null || chatRow['chat_type'] != 'direct') {
        throw StateError(
          'Cannot resolve local direct chat for call history '
          'callId=${event.callId} peer=${event.remoteNickname ?? 'unknown'}',
        );
      }

      final localChatId = chatRow['chat_id'] as String;
      final localEvent = event.copyWith(chatId: localChatId);
      final encodedEvent = localEvent.encode();

      // A previous attempt may have persisted the message and outbox
      // before a relay flush error. Reuse that durable record instead
      // of creating a duplicate Call History message.
      final existingRows =
          await repo.db.messageDao.forChat(localChatId);

      for (final row in existingRows) {
        if (row['sender_id'] != repo.localNickname ||
            row['body_plaintext'] != encodedEvent) {
          continue;
        }

        final messageId = row['message_id'] as String?;
        if (messageId == null) continue;

        final status = row['status'] as String?;
        final transports =
            await repo.db.transportOutboxDao.forMessageId(messageId);

        final alreadyPersisted =
            transports.isNotEmpty ||
            status == 'keyChanged' ||
            status == 'sent' ||
            status == 'delivered' ||
            status == 'read';

        if (alreadyPersisted) {
          ref.invalidate(chatMessagesProvider(localChatId));
          ref.invalidate(chatListProvider);
          debugEvent('CALL_HISTORY_EVENT_REUSED');
          return;
        }
      }

      final ttlValue = chatRow['default_ttl_sec'];
      final ttl = ttlValue is int && ttlValue > 0 ? ttlValue : 3600;

      await repo.sendDirectMessage(
        chatId: localChatId,
        plaintext: encodedEvent,
        ttlSeconds: ttl,
      );

      ref.invalidate(chatMessagesProvider(localChatId));
      ref.invalidate(chatListProvider);
    },
  );

  coordinator.start();
  ref.onDispose(coordinator.dispose);

  return coordinator;
});

final Provider<GroupCallCoordinator> groupCallCoordinatorProvider = Provider<GroupCallCoordinator>((ref) {
  final nickname = ref.watch(localNicknameProvider);
  if (nickname == null || nickname.isEmpty) {
    throw StateError('A local nickname is required for group calls');
  }
  final coordinator = GroupCallCoordinator(
    readBlocked: () => ref.read(blockedUsersProvider.future),
    checkCallPeers: ref.watch(callCompatibilityProvider).requireAll,
    db: ref.watch(databaseProvider),
    relay: ref.watch(relayClientProvider),
    directory: ref.watch(directoryClientProvider),
    sessionManager: ref.watch(sessionManagerProvider),
    signalRouter: ref.watch(callSignalRouterProvider),
    localNickname: nickname,
    hasDirectCall: () => ref.read(callCoordinatorProvider).activeSession != null,
    activeDirectPeer: () =>
        ref.read(callCoordinatorProvider).activeSession?.remoteNickname,
    activeDirectMicrophone: () {
      final direct = ref.read(callCoordinatorProvider);
      final session = direct.activeSession;
      if (session == null || session.isTerminal) return null;
      return (
        callId: session.callId,
        microphone: direct.microphoneFor(session.localChatId, session.kind),
      );
    },
    prepareDirectMedia: ({required video}) =>
        ref.read(callCoordinatorProvider)
            .prepareMediaForGroupUpgrade(video: video),
    onDirectUpgradeComplete: (roomId) =>
        ref.read(callCoordinatorProvider).completeGroupUpgrade(roomId),
    requestCallPermissions: ({required video}) =>
        ref.read(callPlatformBridgeProvider)
            .requestCallPermissions(video: video),
    onGroupCallHistoryEvent: (event) async {
      final repo = ref.read(chatRepositoryProvider);
      final chatRow = await repo.db.chatDao.byId(event.chatId);
      if (chatRow == null || chatRow['chat_type'] != 'group') {
        throw StateError('Cannot resolve group call history chat');
      }
      final encodedEvent = event.encode();
      final rows = await repo.db.messageDao.forChat(event.chatId);
      for (final row in rows) {
        if (row['sender_id'] != repo.localNickname ||
            row['body_plaintext'] != encodedEvent) continue;
        final messageId = row['message_id'] as String?;
        if (messageId == null) continue;
        final status = row['status'] as String?;
        final transports =
            await repo.db.transportOutboxDao.forMessageId(messageId);
        if (transports.isNotEmpty ||
            status == 'sent' || status == 'delivered' || status == 'read') {
          ref.invalidate(chatMessagesProvider(event.chatId));
          ref.invalidate(chatListProvider);
          return;
        }
      }
      final ttlValue = chatRow['default_ttl_sec'];
      final ttl = ttlValue is int && ttlValue > 0 ? ttlValue : 3600;
      await repo.sendDirectMessage(
        chatId: event.chatId,
        plaintext: encodedEvent,
        ttlSeconds: ttl,
      );
      ref.invalidate(chatMessagesProvider(event.chatId));
      ref.invalidate(chatListProvider);
    },
  );
  coordinator.start();
  ref.onDispose(coordinator.dispose);
  return coordinator;
});

final groupCryptoProvider = Provider<GroupCrypto>((ref) {
  final db = ref.watch(databaseProvider);
  return GroupCrypto(
    senderKeyStore: StellarSenderKeyStore(db),
    sessionManager: ref.watch(sessionManagerProvider),
  );
});

final mediaAttachmentServiceProvider = Provider<MediaAttachmentService>((ref) {
  return MediaAttachmentService(
    db: ref.watch(databaseProvider),
    keyStore: ref.watch(platformKeyStoreProvider),
  );
});

/// Locally encrypted profile-photo storage.
final profilePhotoServiceProvider = Provider<ProfilePhotoService>((ref) {
  return ProfilePhotoService(
    keyStore: ref.watch(platformKeyStoreProvider),
  );
});


/// Synchronizes profile photos with the directory and encrypted local cache.
final profilePhotoSyncServiceProvider =
    Provider<ProfilePhotoSyncService>((ref) {
  return ProfilePhotoSyncService(
    directoryClient: ref.watch(directoryClientProvider),
    identityKeyStore: ref.watch(identityKeyStoreProvider),
    localPhotoService: ref.watch(profilePhotoServiceProvider),
  );
});

/// Refreshes a profile photo from the directory while retaining the
/// encrypted local copy as a fallback when the network is unavailable.
final profilePhotoBytesProvider =
    FutureProvider.autoDispose.family<Uint8List?, String>(
  (ref, nickname) async {
    final localService = ref.watch(profilePhotoServiceProvider);
    final syncService = ref.watch(profilePhotoSyncServiceProvider);
    final localNickname = ref.watch(localNicknameProvider);

    final normalizedNickname = nickname.trim().toLowerCase();
    final isOwnProfile = localNickname != null &&
        normalizedNickname == localNickname.trim().toLowerCase();

    Uint8List? cached = await localService.loadPhoto(normalizedNickname);
    Uint8List? legacyCached;

    // Older versions stored the trimmed nickname with its original casing.
    // Try that owner key before concluding that no local photo exists.
    final originalNickname = nickname.trim();
    if (cached == null &&
        originalNickname.isNotEmpty &&
        originalNickname != normalizedNickname) {
      legacyCached = await localService.loadPhoto(originalNickname);

      if (legacyCached != null) {
        try {
          // Save using the canonical owner/AAD before removing the legacy key.
          await localService.savePhoto(
            userId: normalizedNickname,
            imageBytes: legacyCached,
          );
          cached = legacyCached;

          try {
            await localService.removePhoto(originalNickname);
          } catch (_) {
            // The canonical copy is safe; a leftover legacy copy is harmless.
          }
        } catch (_) {
          // Keep the readable legacy bytes available as a fallback.
        }
      }
    }

    try {
      final remote =
          await syncService.fetchAndCachePhoto(normalizedNickname);

      if (remote != null) return remote;

      // Preserve a local photo on the owner's profile if no remote copy exists.
      if (isOwnProfile) return cached ?? legacyCached;

      // A missing or invalid remote record must not erase a readable
      // local copy. Keep the cache and let a later refresh retry.
      return cached ?? legacyCached;
    } catch (_) {
      // A network/server error is not proof that the photo was deleted.
      return cached ?? legacyCached;
    }
  },
);

/// Persistent local Stellar nickname.
///
/// The nickname is stored in PlatformKeyStore so it survives app restarts.
/// The in-memory Riverpod state is kept in sync through [load] and [setNickname].
class LocalNicknameController extends StateNotifier<String?> {
  LocalNicknameController(this._keyStore, this._relayClient) : super(null);

  final PlatformKeyStore _keyStore;
  final RelayClient _relayClient;

  static const _storageKey = 'stellar.local_nickname';

  void restoreBackgroundIdentity(String nickname) {
    state = nickname;
  }

  Future<void> load() async {
    final value = await _keyStore.readSecret(_storageKey);
    state = value == null ? null : String.fromCharCodes(value);
    if (state != null && state!.isNotEmpty) {
      // Restoring the local identity is enough to continue to the unlock
      // screen. A network handshake must not hold the cold-start route open.
      // RelayClient owns its reconnect/backoff loop when the connection fails.
      unawaited(_relayClient.connect(peer: state!).catchError((_) {}));
    }
  }

  Future<void> setNickname(String nickname, {bool waitForRelay = true}) async {
    final value = nickname.trim();
    if (value.isEmpty) {
      throw ArgumentError('Nickname cannot be empty');
    }

    await _keyStore.writeSecret(
      _storageKey,
      Uint8List.fromList(value.codeUnits),
    );

    await BlockedUsers.syncCalls(await BlockedUsers(_keyStore, value).read());
    state = value;
    final connecting = _relayClient.connect(peer: value);
    if (waitForRelay) {
      await connecting;
    } else {
      // The directory has accepted registration and the nickname is durable.
      // A transient relay outage must not send the user back to registration.
      // RelayClient owns authenticated reconnects with backoff, as on startup.
      unawaited(connecting.catchError((_) {}));
    }
  }

  Future<void> clear() async {
    await BlockedUsers.syncCalls(const []);
    await _keyStore.deleteSecret(_storageKey);
    state = null;
    await _relayClient.disconnect();
  }
}

final blockedStoreProvider = Provider<BlockedUsers>((ref) =>
    BlockedUsers(ref.watch(platformKeyStoreProvider), ref.watch(localNicknameProvider) ?? ''));

final blockedUsersProvider = FutureProvider<Set<String>>((ref) async {
  final users = await ref.watch(blockedStoreProvider).read();
  return users;
});

final localNicknameProvider =
    StateNotifierProvider<LocalNicknameController, String?>((ref) {
      return LocalNicknameController(
        ref.watch(platformKeyStoreProvider),
        ref.watch(relayClientProvider),
      );
    });

class ChatTypingIndicatorController
    extends StateNotifier<Map<String, Set<String>>> {
  ChatTypingIndicatorController() : super(const {});
  final Map<String, Timer> _expiryTimers = <String, Timer>{};

  void updateRemote(String chatId, String nickname, bool isTyping) {
    final normalized = nickname.trim().toLowerCase();
    if (chatId.isEmpty || normalized.isEmpty) return;
    final key = '$chatId:$normalized';
    _expiryTimers.remove(key)?.cancel();

    final next = <String, Set<String>>{
      for (final entry in state.entries)
        entry.key: Set<String>.from(entry.value),
    };
    if (isTyping) {
      final names = next.putIfAbsent(chatId, () => <String>{});
      names.add(nickname.trim());
      _expiryTimers[key] = Timer(const Duration(seconds: 5), () {
        _remove(chatId, nickname, key);
      });
    } else {
      next[chatId]?.removeWhere((name) => name.toLowerCase() == normalized);
      if (next[chatId]?.isEmpty == true) next.remove(chatId);
    }
    state = next;
  }

  void _remove(String chatId, String nickname, String key) {
    _expiryTimers.remove(key);
    final next = <String, Set<String>>{
      for (final entry in state.entries)
        entry.key: Set<String>.from(entry.value),
    };
    next[chatId]?.removeWhere((name) => name.toLowerCase() == nickname.toLowerCase());
    if (next[chatId]?.isEmpty == true) next.remove(chatId);
    state = next;
  }

  @override
  void dispose() {
    for (final timer in _expiryTimers.values) {
      timer.cancel();
    }
    _expiryTimers.clear();
    super.dispose();
  }
}

final chatTypingIndicatorProvider = StateNotifierProvider<
    ChatTypingIndicatorController, Map<String, Set<String>>>(
  (ref) => ChatTypingIndicatorController(),
);

final Provider<ChatRepository> chatRepositoryProvider =
    Provider<ChatRepository>((ref) {
  final nickname = ref.watch(localNicknameProvider);
  if (nickname == null) {
    throw StateError(
      'localNicknameProvider must be set before chatRepositoryProvider is used',
    );
  }
  final blocks = ref.watch(blockedStoreProvider);
  final repository = ChatRepository(
    // The foreground and headless Android engines have separate provider
    // caches. Read the persisted policy when sending or draining the queue.
    isBlocked: (peer) async =>
        blocks.owner != peerKey(nickname) ||
        (await blocks.read()).contains(peerKey(peer)),
    db: ref.watch(databaseProvider),
    sessionManager: ref.watch(sessionManagerProvider),
    groupCrypto: ref.watch(groupCryptoProvider),
    relayClient: ref.watch(relayClientProvider),
    directoryClient: ref.watch(directoryClientProvider),
    localNickname: nickname,
    mediaService: ref.watch(mediaAttachmentServiceProvider),
    moderationClient: ref.watch(moderationClientProvider),
    onTypingChanged: (chatId, nickname, isTyping) =>
        ref.read(chatTypingIndicatorProvider.notifier)
            .updateRemote(chatId, nickname, isTyping),
    onChatChanged: (chatId) {
      ref.invalidate(chatMessagesProvider(chatId));
      ref.invalidate(chatListProvider);
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(groupPolicyProvider(chatId));
      ref.invalidate(chatSendersProvider(chatId));
    },
    onUploadProgress: (messageId, receivedBytes, totalBytes) {
      final notifier = ref.read(attachmentUploadProgressProvider.notifier);
      notifier.state = {
        ...notifier.state,
        messageId: AttachmentUploadProgress(receivedBytes, totalBytes),
      };
    },
    onUploadFinished: (messageId) {
      final notifier = ref.read(attachmentUploadProgressProvider.notifier);
      final updated = Map<String, AttachmentUploadProgress>.from(
        notifier.state,
      )..remove(messageId);
      notifier.state = updated;
    },
  );

  ref.onDispose(repository.dispose);

  return repository;
});

/// Chat list — refreshed on demand after data changes. Android screens also
/// schedule a one-shot refresh when the next expiring preview reaches its TTL.
final AutoDisposeFutureProvider<List<Chat>> chatListProvider =
    FutureProvider.autoDispose<List<Chat>>((ref) async {
  final repo = ref.watch(chatRepositoryProvider);
  return repo.loadChats();
});

final AutoDisposeFutureProviderFamily<List<GroupMember>, String>
    groupMembersProvider = FutureProvider.autoDispose
        .family<List<GroupMember>, String>((ref, chatId) async {
  final rows = await ref.watch(databaseProvider).chatDao.groupMembers(chatId);
  return rows.map((row) {
    final roleName = row['role'] as String? ?? 'member';
    final role = GroupRole.values.firstWhere(
      (value) => value.name == roleName,
      orElse: () => GroupRole.member,
    );
    return GroupMember(
      nickname: row['nickname'] as String,
      role: role,
      joinedAt: DateTime.fromMillisecondsSinceEpoch(
        (row['joined_at'] as int) * 1000,
      ),
    );
  }).toList(growable: false);
});

final AutoDisposeFutureProviderFamily<Map<String, Object?>?, String>
    groupMembershipStateProvider = FutureProvider.autoDispose
        .family<Map<String, Object?>?, String>((ref, chatId) async {
  return ref.watch(databaseProvider).chatDao.groupMembershipState(chatId);
});

final AutoDisposeFutureProviderFamily<Map<String, Object?>, String>
    groupPolicyProvider = FutureProvider.autoDispose
        .family<Map<String, Object?>, String>((ref, chatId) async {
  return ref.watch(databaseProvider).chatDao.groupPolicy(chatId);
});

final AutoDisposeFutureProviderFamily<List<String>, String>
    chatSendersProvider = FutureProvider.autoDispose
        .family<List<String>, String>((ref, chatId) async {
  return ref.watch(chatRepositoryProvider).loadChatSenders(chatId);
});

final AutoDisposeFutureProviderFamily<List<Message>, String>
    chatMessagesProvider = FutureProvider.autoDispose
        .family<List<Message>, String>((ref, chatId) async {
      final repo = ref.watch(chatRepositoryProvider);
      return Platform.isAndroid
          ? repo.loadRecentMessages(chatId)
          : repo.loadMessages(chatId);
    });

/// App-lock state — whether the user has passed biometric/PIN auth for
/// this app session. Reset to false on cold start and on background
/// timeout (see presentation/state/app_lock_controller.dart, module 6).
final isUnlockedProvider = StateProvider<bool>((ref) => false);

/// Set only after startup confirms no PIN exists on this device.
final pinSetupRequiredProvider = StateProvider<bool>((ref) => false);

/// Whether the existing app PIN is required on each cold launch.
/// Defaults to true so existing installs preserve their current lock behavior.
final pinRequiredOnOpenProvider = StateProvider<bool>((ref) => true);

// Call notification navigation is not a call decision. This ID is used only
// after PIN unlock and must match a live authenticated incoming offer.
final pendingIncomingCallNavigationProvider = StateProvider<String?>((ref) => null);
