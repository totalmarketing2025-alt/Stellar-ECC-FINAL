import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import '../security/contact_verification_screen.dart';
import '../../widgets/user_safety.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../core/security/reputation_service.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../domain/models/message.dart';
import '../../../domain/models/call_event.dart';
import '../../../domain/models/chat.dart';
import '../../../domain/models/contact.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../state/app_providers.dart';
import '../../widgets/stellar_avatar.dart';
import '../../widgets/message_bubble.dart';
import '../../widgets/typing_indicator.dart';
import '../../widgets/call_event_card.dart';
import '../../widgets/ttl_picker_sheet.dart';
import '../../widgets/attachment_picker_sheet.dart';
import '../../widgets/attachment_view_policy_sheet.dart';
import '../../../core/media/attachment_payload.dart';
import '../../../core/security/debug_event.dart';

Map<String, Color> _groupSenderColors(Iterable<String> nicknames) {
  final normalized = nicknames
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty)
      .fold<Map<String, String>>({}, (names, name) {
        names.putIfAbsent(name.toLowerCase(), () => name);
        return names;
      })
      .keys
      .toList()
    ..sort();

  if (normalized.isEmpty) return const {};
  return {
    for (var index = 0; index < normalized.length; index++)
      normalized[index]: HSLColor.fromAHSL(
        1,
        (index * 360 / normalized.length + 14) % 360,
        0.72,
        0.66,
      ).toColor(),
  };
}

bool _isInternalChatControlMessage(Message message) {
  final text = message.bodyPlaintext.trimLeft();
  const prefixes = <String>[
    'STELLAR_GROUP_HISTORY_REQUEST_V1:',
    'STELLAR_GROUP_HISTORY_PAGE_V1:',
    'STELLAR_GROUP_DISTRIBUTION_V1:',
    'STELLAR_GROUP_TTL_V1:',
    'STELLAR_READ_V1:',
    'STELLAR_EDIT_V1:',
    'STELLAR_DELETE_V1:',
    'STELLAR_PIN_V1:',
    'STELLAR_TYPING_V1:',
    'STELLAR_REACTION_V1:',
  ];
  return prefixes.any(text.startsWith);
}

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.chatId, this.desktopMode = false});
  final String chatId;
  final bool desktopMode;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> with WidgetsBindingObserver {
  final _composerController = TextEditingController();
  final _scrollController = ScrollController();
  final _searchController = TextEditingController();
  final _messageViewportKey = GlobalKey();
  final Map<String, GlobalKey> _messageKeys = {};
  final Set<String> _readMarkInFlight = {};
  List<Message> _lastLoadedMessages = const [];
  bool _searchMode = false;
  Timer? _typingStopTimer;
  Timer? _typingHeartbeatTimer;
  bool _typingActive = false;
  Timer? _refreshTimer;
  Timer? _messageExpiryRefreshTimer;
  Timer? _messageSearchDebounce;
  List<Message> _olderMessages = const [];
  List<Message>? _searchResults;
  bool _hasMoreMessages = true;
  bool _loadingOlderMessages = false;
  int _searchRequest = 0;
  int _historyRequest = 0;
  int _cacheRevision = 0;
  String _searchSenderId = '';
  DateTime? _scheduledMessageExpiry;
  Message? _replyingTo;
  int _perMessageTtlOverride = -1; // -1 = use chat default

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _scrollController.addListener(_scheduleVisibleReadCheck);
    _scrollController.addListener(_maybeLoadOlderMessages);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _markChatReadOnOpen();
        _syncGroupHistoryOnOpen();
      }
    });
    if (!Platform.isAndroid) {
      _refreshTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        ref.invalidate(chatMessagesProvider(widget.chatId));
        ref.invalidate(chatListProvider);
      });
    }
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chatId == widget.chatId) return;
    _olderMessages = const [];
    _lastLoadedMessages = const [];
    _replyingTo = null;
    _messageExpiryRefreshTimer?.cancel();
    _scheduledMessageExpiry = null;
    _searchMode = false;
    _searchController.clear();
    _searchResults = null;
    _searchRequest++;
    _historyRequest++;
    _cacheRevision++;
    _searchSenderId = '';
    _hasMoreMessages = true;
    _loadingOlderMessages = false;
    _messageSearchDebounce?.cancel();
    _messageKeys.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      _refreshAfterExpiry();
    }
  }

  void _maybeLoadOlderMessages() {
    if (!Platform.isAndroid || !_scrollController.hasClients || _loadingOlderMessages ||
        !_hasMoreMessages ||
        _searchController.text.trim().isNotEmpty ||
        _searchSenderId.isNotEmpty) return;
    final position = _scrollController.position;
    if (position.maxScrollExtent - position.pixels <= 280) {
      unawaited(_loadOlderMessages());
    }
  }

  Future<void> _loadOlderMessages() async {
    if (_loadingOlderMessages || !_hasMoreMessages || !mounted) return;
    final recent = _lastLoadedMessages;
    final before = _olderMessages.isNotEmpty
        ? _olderMessages.first
        : recent.isNotEmpty
            ? recent.first
            : null;
    if (before == null) {
      _hasMoreMessages = false;
      return;
    }

    final request = ++_historyRequest;
    final revision = _cacheRevision;
    setState(() => _loadingOlderMessages = true);
    try {
      final older = await ref.read(chatRepositoryProvider).loadOlderMessages(
        chatId: widget.chatId,
        before: before,
      );
      if (!mounted || request != _historyRequest) return;
      setState(() {
        _olderMessages = [...older, ..._olderMessages];
        if (older.length < ChatRepository.chatHistoryPageSize) {
          _hasMoreMessages = false;
        }
      });
      if (revision != _cacheRevision) unawaited(_validateCachedMessages());
    } catch (_) {
      debugEvent('CHAT_LOAD_OLDER_MESSAGES_FAILED');
    } finally {
      if (mounted && request == _historyRequest) {
        setState(() => _loadingOlderMessages = false);
      }
    }
  }

  void _onMessageSearchChanged(String value) {
    if (!Platform.isAndroid) {
      setState(() {});
      return;
    }
    final query = value.trim();
    _searchRequest++;
    _messageSearchDebounce?.cancel();
    if (query.isEmpty && _searchSenderId.isEmpty) {
      setState(() => _searchResults = null);
      return;
    }
    setState(() => _searchResults = null);
    _messageSearchDebounce = Timer(const Duration(milliseconds: 250), () {
      unawaited(_searchAllMessages(query, ++_searchRequest));
    });
  }

  Future<void> _searchAllMessages(String query, int request) async {
    try {
      final results = await ref.read(chatRepositoryProvider).searchChatMessages(
        chatId: widget.chatId,
        query: query,
        senderNickname:
            _searchSenderId.isEmpty ? null : _searchSenderId,
      );
      if (!mounted || _searchRequest != request) return;
      setState(() => _searchResults = results);
    } catch (_) {
      if (mounted && _searchRequest == request) {
        debugEvent('CHAT_SEARCH_FAILED');
        setState(() => _searchResults = const []);
      }
    }
  }

  // The latest page, Android search and previously paged rows are separate
  // snapshots. Recheck the latter when the repository publishes a change.
  void _refreshCachedMessages() {
    if (Platform.isAndroid && _searchMode &&
        !(_messageSearchDebounce?.isActive ?? false)) {
      final query = _searchController.text.trim();
      if (query.isNotEmpty || _searchSenderId.isNotEmpty) {
        unawaited(_searchAllMessages(query, ++_searchRequest));
      }
    }
    if (_loadingOlderMessages || _olderMessages.isNotEmpty || _replyingTo != null) {
      unawaited(_validateCachedMessages());
    }
  }

  Future<void> _validateCachedMessages() async {
    final revision = ++_cacheRevision;
    final chatId = widget.chatId;
    final reply = _replyingTo;
    final snapshot = <String, Message>{
      for (final m in _olderMessages) if (!m.isDeleted) m.messageId: m,
      if (reply != null) reply.messageId: reply,
    };
    if (snapshot.isEmpty) return;
    final changes = <String, Message?>{};
    try {
      // Only reload bodies for rows that changed, not the whole history.
      final dao = ref.read(chatRepositoryProvider).db.messageDao;
      final live = await dao.visibleRevisions(chatId, snapshot.keys);
      for (final entry in snapshot.entries) {
        if (!mounted || revision != _cacheRevision) return;
        final edit = live[entry.key];
        if (edit == null) {
          changes[entry.key] = null;
        } else if (edit != (entry.value.editRevision, entry.value.replyToId)) {
          final row = await dao.displayRow(chatId, entry.key);
          final updated = row == null ? null : Message.fromRow(row);
          changes[entry.key] = updated == null || updated.isDeleted
              ? null
              : updated.copyWith(reactions: entry.value.reactions);
        }
      }
    } catch (_) {
      // Don't retain unverified copies after a failed database read.
      debugEvent('CHAT_CACHE_REFRESH_FAILED');
      changes.addAll({for (final id in snapshot.keys) id: null});
    }
    if (!mounted || revision != _cacheRevision || changes.isEmpty) return;
    Message? refresh(Message m) =>
        changes.containsKey(m.messageId) ? changes[m.messageId] : m;
    setState(() {
      _olderMessages = _olderMessages.map(refresh).whereType<Message>()
          .toList(growable: false);
      if (_replyingTo != null) _replyingTo = refresh(_replyingTo!);
    });
  }

  void _afterMessageChange(Message message, {bool deleted = false}) {
    if (!mounted || message.chatId != widget.chatId) return;
    _cacheRevision++;
    _searchRequest++;
    if (deleted) {
      bool keep(Message m) => m.messageId != message.messageId;
      setState(() {
        _olderMessages = _olderMessages.where(keep).toList(growable: false);
        _searchResults = _searchResults?.where(keep).toList(growable: false);
        if (_replyingTo?.messageId == message.messageId) _replyingTo = null;
      });
    }
    ref.invalidate(chatMessagesProvider(widget.chatId));
    ref.invalidate(chatListProvider);
  }

  Message? get _activeReply {
    final target = _replyingTo;
    if (target == null || target.chatId != widget.chatId || target.isDeleted ||
        !target.expiresAt.isAfter(DateTime.now())) {
      return null;
    }
    return target;
  }

  void _refreshAfterExpiry() {
    final now = DateTime.now();
    bool live(Message m) => m.expiresAt.isAfter(now);
    setState(() {
      _olderMessages = _olderMessages.where(live).toList(growable: false);
      _searchResults = _searchResults?.where(live).toList(growable: false);
      _replyingTo = _activeReply;
    });
    ref.invalidate(chatMessagesProvider(widget.chatId));
    ref.invalidate(chatListProvider);
  }

  void _scheduleMessageExpiryRefresh(Iterable<Message> messages, DateTime now) {
    DateTime? nextExpiry;
    for (final message in messages) {
      final expiry = message.expiresAt;
      if (expiry.isAfter(now) &&
          (nextExpiry == null || expiry.isBefore(nextExpiry))) {
        nextExpiry = expiry;
      }
    }

    if (nextExpiry == _scheduledMessageExpiry) return;
    _messageExpiryRefreshTimer?.cancel();
    _messageExpiryRefreshTimer = null;
    _scheduledMessageExpiry = nextExpiry;
    if (nextExpiry == null) return;

    final delay = nextExpiry.difference(DateTime.now());
    _messageExpiryRefreshTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        _messageExpiryRefreshTimer = null;
        _scheduledMessageExpiry = null;
        if (mounted) _refreshAfterExpiry();
      },
    );
  }

  void _scheduleVisibleReadCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _markVisibleMessagesRead(_lastLoadedMessages);
    });
  }

  void _syncGroupHistoryOnOpen() {
    unawaited(
      ref.read(chatRepositoryProvider).syncGroupHistory(widget.chatId).then((_) {
        if (!mounted) return;
        ref.invalidate(chatMessagesProvider(widget.chatId));
        ref.invalidate(chatListProvider);
      }).catchError((Object error) {
        debugEvent('CHAT_GROUP_HISTORY_SYNC_ERROR');
      }),
    );
  }

  void _markChatReadOnOpen() {
    final readOperation = ref
        .read(chatRepositoryProvider)
        .markChatRead(widget.chatId);

    // markChatRead persists the local read state before awaiting network
    // receipts, so refresh the unread badge immediately.
    ref.invalidate(chatMessagesProvider(widget.chatId));
    ref.invalidate(chatListProvider);

    unawaited(
      readOperation.then((_) {
        if (!mounted) return;
        ref.invalidate(chatMessagesProvider(widget.chatId));
        ref.invalidate(chatListProvider);
      }).catchError((Object error) {
        debugEvent('CHAT_MARK_READ_ERROR');
      }),
    );
  }

  Future<void> _refreshLocalMessages() async {
    if (!mounted) return;
    final chatId = widget.chatId;
    try {
      ref.invalidate(chatMessagesProvider(chatId));
      await ref.read(chatMessagesProvider(chatId).future);
    } catch (_) {
      if (mounted) ref.invalidate(chatMessagesProvider(chatId));
    }
    if (mounted) ref.invalidate(chatListProvider);
  }


  void _markVisibleMessagesRead(List<Message> messages) {
    final viewport = _messageViewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
    final localNickname = ref.read(localNicknameProvider)?.toLowerCase();
    if (localNickname == null) return;

    for (final message in messages) {
      if (message.readAt != null || message.isDeleted ||
          !message.expiresAt.isAfter(DateTime.now()) ||
          message.senderId.toLowerCase() == localNickname ||
          _readMarkInFlight.contains(message.messageId)) {
        continue;
      }
      final box = _messageKeys[message.messageId]
          ?.currentContext
          ?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final messageRect = box.localToGlobal(Offset.zero) & box.size;
      if (!messageRect.overlaps(viewportRect)) continue;

      _readMarkInFlight.add(message.messageId);
      unawaited(
        ref
            .read(chatRepositoryProvider)
            .markMessageRead(message.messageId)
            .then((_) {
          if (mounted) {
            ref.invalidate(chatMessagesProvider(widget.chatId));
            ref.invalidate(chatListProvider);
          }
        }).catchError((Object _) {}).whenComplete(() {
          _readMarkInFlight.remove(message.messageId);
        }),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.removeListener(_scheduleVisibleReadCheck);
    _scrollController.removeListener(_maybeLoadOlderMessages);
    _messageSearchDebounce?.cancel();
    _refreshTimer?.cancel();
    _messageExpiryRefreshTimer?.cancel();
    _typingStopTimer?.cancel();
    _typingHeartbeatTimer?.cancel();
    if (_typingActive) _sendTypingSignal(false);
    _searchController.dispose();
    _composerController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final messagesAsync = ref.watch(chatMessagesProvider(widget.chatId));
    ref.listen(chatMessagesProvider(widget.chatId), (_, next) {
      if (!next.isLoading && next.hasValue) _refreshCachedMessages();
    });
    final now = DateTime.now();
    final reply = _activeReply;
    _scheduleMessageExpiryRefresh([
      ...?messagesAsync.valueOrNull,
      ..._olderMessages,
      ...?_searchResults,
      if (reply != null) reply,
    ], now);
    final chatsAsync = ref.watch(chatListProvider);
    final uploadProgress = ref.watch(attachmentUploadProgressProvider);
    final chat = chatsAsync.maybeWhen(
      data: (chats) => chats.where((c) => c.chatId == widget.chatId).cast<Chat?>().firstOrNull,
      orElse: () => null,
    );
    final blocked = chat?.chatType == ChatType.direct &&
        (ref.watch(blockedUsersProvider).valueOrNull?.contains(chat?.peerName?.trim().toLowerCase()) ?? false);
    final groupState = chat?.chatType == ChatType.group
        ? ref.watch(groupMembershipStateProvider(widget.chatId)).asData?.value
        : null;
    final groupPolicy = chat?.chatType == ChatType.group
        ? ref.watch(groupPolicyProvider(widget.chatId)).asData?.value
        : null;
    final activeGroup = chat?.chatType != ChatType.group ||
        (groupState?['active'] as int? ?? 1) == 1;
    final groupMembers = chat?.chatType == ChatType.group
        ? ref.watch(groupMembersProvider(widget.chatId)).asData?.value ?? const []
        : const [];
    final historicalGroupSenders = chat?.chatType == ChatType.group
        ? ref.watch(chatSendersProvider(widget.chatId)).asData?.value ??
            const <String>[]
        : const <String>[];
    final groupSenderOptions = {
      ...groupMembers.map((member) => member.nickname),
      ...historicalGroupSenders,
    }.toList(growable: false)
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    final localNickname = ref.watch(localNicknameProvider) ?? '';
    final localGroupMember = groupMembers
        .where((member) =>
            member.nickname.toLowerCase() == localNickname.toLowerCase())
        .firstOrNull;
    final localGroupPrivileged = localGroupMember?.role == GroupRole.owner ||
        localGroupMember?.role == GroupRole.admin;
    final canSendGroupMessages = activeGroup &&
        ((groupPolicy?['members_can_send'] as int? ?? 1) == 1 ||
            localGroupPrivileged);
    final canSendGroupMedia = activeGroup &&
        ((groupPolicy?['members_can_send_media'] as int? ?? 1) == 1 ||
            localGroupPrivileged);
    final groupSenderColors = chat?.chatType == ChatType.group
        ? _groupSenderColors([
            ...groupMembers.map((member) => member.nickname),
            ...(messagesAsync.asData?.value.map((message) => message.senderId) ??
                const <String>[]),
            ref.watch(localNicknameProvider) ?? '',
          ])
        : const <String, Color>{};

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !widget.desktopMode,
        leading: widget.desktopMode
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: stellarText(context, "Back"),
                onPressed: () {
                  if (context.canPop()) {
                    context.pop();
                  } else {
                    context.go('/chats');
                  }
                },
              ),
        titleSpacing: 0,
        title: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: chat?.chatType == ChatType.direct && chat?.peerName != null
              ? () => context.push('/profile/${Uri.encodeComponent(chat!.peerName!)}')
              : null,
          child: Row(
            children: [
              StellarAvatar(
                seed: widget.chatId,
                label: chat?.displayName ?? '?',
                size: 36,
                photoBytes: chat?.chatType == ChatType.direct &&
                        chat?.peerName != null
                    ? ref
                        .watch(profilePhotoBytesProvider(chat!.peerName!))
                        .asData
                        ?.value
                    : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  chat?.displayName ?? widget.chatId,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
        actions: [
          IconButton(
            tooltip: stellarText(context, "Search messages"),
            icon: Icon(_searchMode ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              _searchMode = !_searchMode;
              _searchController.clear();
              _searchSenderId = '';
              _searchResults = null;
              _searchRequest++;
              _messageSearchDebounce?.cancel();
            }),
          ),
          const _StellarConnectionIndicator(),
          if (chat?.chatType == ChatType.group)
            IconButton(
              icon: const Icon(Icons.group_outlined),
              tooltip: stellarText(context, "Members"),
              onPressed: () => context.push(
                '/group/${Uri.encodeComponent(widget.chatId)}/manage',
              ),
            ),
          IconButton(
            icon: const Icon(Icons.call_outlined),
            tooltip: stellarText(context, "Voice call"),
            onPressed: !blocked && chat?.chatType == ChatType.direct
                ? () => context.push('/call/voice/${widget.chatId}')
                : chat?.chatType == ChatType.group && activeGroup
                    ? () => context.push('/group/call/${Uri.encodeComponent(widget.chatId)}')
                    : null,
          ),
          IconButton(
            icon: const Icon(Icons.videocam_outlined),
            tooltip: stellarText(context, "Video call"),
            onPressed: !blocked && chat?.chatType == ChatType.direct
                ? () => context.push('/call/video/${widget.chatId}')
                : chat?.chatType == ChatType.group && activeGroup
                    ? () => context.push('/group/call/${Uri.encodeComponent(widget.chatId)}?video=1')
                    : null,
          ),
        ],
      ),
      body: Column(
        children: [
          if (chat?.chatType == ChatType.direct && chat?.peerName != null)
            ContactKeyWarning(chat!.peerName!, chat.peerDeviceId ?? 1),
          _DisappearingBanner(
            ttlSeconds: chat?.defaultTtlSeconds ?? TtlPreset.oneHour,
            onTap: () => _showChatTtlPicker(chat),
          ),
          if (_searchMode)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
              child: Column(
                children: [
                  TextField(
                    controller: _searchController,
                    autofocus: true,
                    decoration: InputDecoration(
                      hintText: stellarText(context, "Search messages"),
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () {
                          _searchController.clear();
                          _onMessageSearchChanged('');
                        },
                      ),
                    ),
                    onChanged: _onMessageSearchChanged,
                  ),
                  if (chat?.chatType == ChatType.group)
                    DropdownButtonFormField<String>(
                      value: _searchSenderId,
                      decoration: InputDecoration(
                        labelText: stellarText(context, 'Filter by sender'),
                        isDense: true,
                      ),
                      items: [
                        DropdownMenuItem(
                          value: '',
                          child: Text(stellarText(context, 'All senders')),
                        ),
                        ...groupSenderOptions.map(
                          (sender) => DropdownMenuItem(
                            value: sender,
                            child: Text(sender),
                          ),
                        ),
                      ],
                      onChanged: (value) {
                        _searchSenderId = value ?? '';
                        _onMessageSearchChanged(_searchController.text);
                      },
                    ),
                ],
              ),
            ),
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: Image.asset(
                    'assets/images/chat_background.png',
                    fit: BoxFit.cover,
                  ),
                ),
                Positioned.fill(
                  child: ColoredBox(
                    color: Colors.black.withOpacity(0.42),
                  ),
                ),
                Positioned.fill(
                  child: messagesAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (err, st) => Center(
                      child: Text(
                        stellarText(context, 'Could not load messages.'),
                        style: const TextStyle(color: StellarColors.danger),
                      ),
                    ),
                    data: (messages) {
                      if (messages.length < ChatRepository.chatHistoryPageSize) {
                        _hasMoreMessages = false;
                      }
                      // A refreshed page can overlap the previous cursor after a
                      // deletion. Prefer the newly loaded copy for each ID.
                      final recentIds = messages.map((m) => m.messageId).toSet();
                      final allMessages = [
                        ..._olderMessages.where((m) => !recentIds.contains(m.messageId)),
                        ...messages,
                      ].where((m) => m.expiresAt.isAfter(now) &&
                          !_isInternalChatControlMessage(m)).toList(growable: false);
                      _lastLoadedMessages = allMessages;
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!mounted) return;
                        if (_searchController.text.trim().isEmpty) {
                          _markVisibleMessagesRead(allMessages);
                          _maybeLoadOlderMessages();
                        }
                      });
                      final query = _searchController.text.trim().toLowerCase();
                      final hasSearchFilter =
                          query.isNotEmpty || _searchSenderId.isNotEmpty;
                      if (Platform.isAndroid &&
                          hasSearchFilter &&
                          _searchResults == null) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final visibleMessages = !hasSearchFilter
                          ? allMessages
                          : Platform.isAndroid
                              ? (_searchResults ?? const <Message>[])
                                  .where((m) => !m.isDeleted && m.expiresAt.isAfter(now) &&
                                      !_isInternalChatControlMessage(m))
                                  .toList(growable: false)
                              : allMessages
                                  .where((message) =>
                                      !message.isDeleted &&
                                      (query.isEmpty ||
                                          message.bodyPlaintext
                                              .toLowerCase()
                                              .contains(query)) &&
                                      (_searchSenderId.isEmpty ||
                                          message.senderId.toLowerCase() ==
                                              _searchSenderId.toLowerCase()))
                                  .toList();
                      final visibleIds = visibleMessages
                          .map((message) => message.messageId)
                          .toSet();
                      _messageKeys.removeWhere(
                        (messageId, _) => !visibleIds.contains(messageId),
                      );
                      if (visibleMessages.isEmpty) {
                        return Center(
                          child: Text(
                            _searchMode && hasSearchFilter
                                ? stellarText(context, "No matching messages")
                                : 'No messages yet — say hello 👋',
                            style: const TextStyle(
                              color: StellarColors.textSecondary,
                            ),
                          ),
                        );
                      }
                      final messagesById = {
                        for (final entry in allMessages)
                          entry.messageId: entry,
                        for (final entry in visibleMessages)
                          entry.messageId: entry,
                      };
                      final timeline = _buildChatTimeline(visibleMessages);
                      return SizedBox.expand(
                        key: _messageViewportKey,
                        child: ListView.builder(
                        controller: _scrollController,
                        reverse: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        itemCount: timeline.length +
                            (query.isEmpty && _loadingOlderMessages ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (index >= timeline.length) {
                            return const Padding(
                              padding: EdgeInsets.all(16),
                              child: Center(
                                child: SizedBox.square(
                                  dimension: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                ),
                              ),
                            );
                          }
                          final item = timeline[timeline.length - 1 - index];
                          final localNickname =
                              ref.read(localNicknameProvider);

                          if (item.callGroup != null) {
                            return CallEventCard(
                              events: item.callGroup!.messages,
                              localNickname: localNickname ?? '',
                            );
                          }

                          final message = item.message!;
                          return MessageBubble(
                            key: _messageKeys.putIfAbsent(
                              message.messageId,
                              () => GlobalKey(),
                            ),
                            message: message,
                            senderColor: groupSenderColors[message.senderId.trim().toLowerCase()],
                            uploadReceivedBytes:
                                message.status == MessageStatus.sending
                                    ? uploadProgress[message.messageId]
                                        ?.receivedBytes
                                    : null,
                            uploadTotalBytes:
                                message.status == MessageStatus.sending
                                    ? uploadProgress[message.messageId]
                                        ?.totalBytes
                                    : null,
                            replyMessage: message.replyToId == null
                                ? null
                                : messagesById[message.replyToId],
                            onReport: localNickname == null || message.isDeleted ||
                                    message.senderId.trim().toLowerCase() == localNickname.trim().toLowerCase()
                                ? null
                                : () => reportContent(context, ref, author: message.senderId,
                                    id: message.messageId, story: false),
                            onForward: () => _forwardMessage(message),
                            onRetryAfterKeyChange: blocked ? null : () async {
                              try {
                                await ref.read(chatRepositoryProvider)
                                    .retryAfterKeyChange(widget.chatId, message.messageId);
                              } catch (_) {
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(stellarText(context,
                                      'Not sent. Check contact verification and message expiry.'))),
                                );
                              }
                            },
                            isOutgoing: message.senderId == localNickname,
                            onReply: () {
                              if (!mounted || message.chatId != widget.chatId ||
                                  message.isDeleted || !message.expiresAt.isAfter(DateTime.now())) {
                                return;
                              }
                              setState(() => _replyingTo = message);
                              // A long-press menu can outlive the tapped message.
                              unawaited(_validateCachedMessages());
                            },
                            onReact: (emoji) {
                              ref
                                  .read(chatRepositoryProvider)
                                  .addReaction(message.messageId, emoji)
                                  .then((_) {
                                if (!mounted) return;
                                ref.invalidate(
                                  chatMessagesProvider(widget.chatId),
                                );
                                ref.invalidate(chatListProvider);
                              }).catchError((Object error) {
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(stellarFriendlyError(context)),
                                  ),
                                );
                              });
                            },
                            onEdit: () => _editMessage(message),
                            onDeleteForEveryone: () => _deleteForEveryone(message),
                            onTogglePin: () async {
                              try {
                                await ref.read(chatRepositoryProvider).setMessagePinned(
                                      message.messageId,
                                      !message.isPinned,
                                    );
                                ref.invalidate(chatMessagesProvider(widget.chatId));
                              } catch (_) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text(stellarFriendlyError(context))),
                                  );
                                }
                              }
                            },
                            onDelete: () async {
                              await ref
                                  .read(chatRepositoryProvider)
                                  .deleteMessage(message.messageId);
                              _afterMessageChange(message, deleted: true);
                            },
                            onLoadAttachment: (blobId) => ref
                                .read(chatRepositoryProvider)
                                .loadAttachment(blobId),
                            onBeginEphemeralView: (messageId) => ref
                                .read(chatRepositoryProvider)
                                .beginAttachmentView(messageId),
                            onFinishEphemeralView: (messageId) => ref
                                .read(chatRepositoryProvider)
                                .finishAttachmentView(messageId),
                          );
                        },
                        ),
                      );
                    },
                    // Keep the last rendered messages visible during the
                    // periodic/provider refresh; new rows replace them as soon
                    // as the local query completes.
                    skipLoadingOnReload: true,
                  ),
                ),
              ],
            ),
          ),
          ..._typingIndicatorWidgets(),
          if ((chat?.unreadCount ?? 0) > 0)
            _NewMessagesBanner(
              count: chat!.unreadCount,
              onTap: () async {
                if (mounted && _scrollController.hasClients) {
                  await _scrollController.animateTo(
                    0,
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeOut,
                  );
                  _scheduleVisibleReadCheck();
                }
              },
            ),
          if (reply != null) _ReplyPreview(
            message: reply,
            onCancel: () => setState(() => _replyingTo = null),
          ),
          if (chat?.chatType == ChatType.group && !activeGroup)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                stellarText(context, 'You are no longer a group member'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: StellarColors.textSecondary),
              ),
            )
          else
            if (!canSendGroupMessages || !canSendGroupMedia)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Text(
                  stellarText(
                    context,
                    !canSendGroupMessages
                        ? 'Only group admins can send messages'
                        : 'Attachments are restricted by the group owner',
                  ),
                  style: const TextStyle(
                    color: StellarColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ),
            if (blocked)
              BlockUserTile(chat!.peerName!)
            else
            _Composer(
              controller: _composerController,
              onSend: _handleSend,
              onVoice: _recordVoiceMessage,
              onAttach: _handleAttach,
              onChanged: _handleComposerChanged,
              canSend: canSendGroupMessages,
              canAttach: canSendGroupMedia,
            ),
        ],
      ),
    );
  }

  List<_ChatTimelineItem> _buildChatTimeline(List<Message> messages) {
    final timeline = <_ChatTimelineItem>[];
    final groups = <String, _CallEventTimelineGroup>{};

    for (final message in messages) {
      final event = CallEventPayload.tryParse(message.bodyPlaintext);
      // A direct chat ID is local to each device (for example, each side
      // stores a different peer-based ID). The message is already scoped to
      // this chat by the database, so do not compare the sender's embedded ID.
      if (event == null) {
        // Call history payloads are internal control messages. If an older or
        // malformed payload cannot be parsed, never expose its raw JSON bubble.
        if (!message.bodyPlaintext.startsWith(CallEventPayload.prefix)) {
          timeline.add(_ChatTimelineItem.message(message));
        }
        continue;
      }

      final group = groups.putIfAbsent(event.callId, () {
        final created = _CallEventTimelineGroup();
        timeline.add(_ChatTimelineItem.call(created));
        return created;
      });
      group.messages.add(message);
    }

    return timeline;
  }

  Future<void> _forwardMessage(Message message) async {
    if (message.isEphemeralAttachment) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            stellarText(context, 'View-once media cannot be forwarded.'),
          ),
        ),
      );
      return;
    }
    final chatsAsync = ref.read(chatListProvider);
    final blocked = ref.read(blockedUsersProvider).valueOrNull;
    final chats = chatsAsync.maybeWhen(
      data: (items) => items
          .where((chat) => chat.chatId != widget.chatId &&
              (chat.chatType == ChatType.group ||
               blocked?.contains(chat.peerName?.trim().toLowerCase()) == false))
          .toList(),
      orElse: () => <Chat>[],
    );

    if (chats.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, "No other chats available to forward to."))),
      );
      return;
    }

    final target = await showModalBottomSheet<Chat>(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(stellarText(sheetContext, "Forward to chat"), style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            for (final chat in chats)
              ListTile(
                leading: StellarAvatar(
                  seed: chat.chatId,
                  label: chat.displayName,
                  size: 38,
                ),
                title: Text(chat.displayName),
                subtitle: Text(chat.chatType == ChatType.group ? stellarText(context, "Group") : stellarText(context, "Direct chat")),
                onTap: () => Navigator.pop(sheetContext, chat),
              ),
          ],
        ),
      ),
    );

    if (!mounted || target == null) return;

    try {
      Uint8List? attachmentBytes;
      if (message.mediaBlobId != null) {
        attachmentBytes = await ref
            .read(chatRepositoryProvider)
            .loadAttachment(message.mediaBlobId!);
      }

      await ref.read(chatRepositoryProvider).sendDirectMessage(
        chatId: target.chatId,
        plaintext: message.bodyPlaintext,
        ttlSeconds: target.defaultTtlSeconds,
        attachmentBytes: attachmentBytes,
        attachmentMimeType: attachmentBytes == null
            ? null
            : message.mediaMimeType,
      );

      if (!mounted) return;
      ref.invalidate(chatMessagesProvider(target.chatId));
      ref.invalidate(chatListProvider);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${stellarText(context, 'Message forwarded to')} ${target.displayName}',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error is BlockedAttachment
            ? stellarText(context, 'Vulcan blocked this attachment')
            : stellarFriendlyError(context))),
      );
    }
  }

  Future<void> _handleAttach() async {
    final path = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => const AttachmentPickerSheet(),
    );
    if (!mounted || path == null) return;

    if (path == 'ttl') {
      final chatsAsync = ref.read(chatListProvider);
      final selectedChat = chatsAsync.maybeWhen(
        data: (chats) => chats.where((c) => c.chatId == widget.chatId).cast<Chat?>().firstOrNull,
        orElse: () => null,
      );
      await _showComposerTtlPicker(selectedChat);
      return;
    }

    final file = File(path);
    if (!await file.exists()) return;

    final fileLength = await file.length();

    if (fileLength > AttachmentPayload.maxBytes) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              stellarText(context, 'Attachment is too large. Maximum size is 8 MB.'),
            ),
            duration: Duration(seconds: 4),
          ),
        );
      }
      return;
    }

    final bytes = await file.readAsBytes();
    final mimeType = _guessMimeType(path);
    var viewPolicy = const AttachmentViewPolicy.normal();
    if (mimeType.startsWith('image/') || mimeType.startsWith('video/')) {
      final selectedPolicy = await showModalBottomSheet<AttachmentViewPolicy>(
        context: context,
        backgroundColor: StellarColors.bgElevated,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => const AttachmentViewPolicySheet(),
      );
      if (!mounted || selectedPolicy == null) return;
      viewPolicy = selectedPolicy;
    }

    final chatsAsync = ref.read(chatListProvider);
    final chat = chatsAsync.maybeWhen(
      data: (chats) => chats.where((c) => c.chatId == widget.chatId).cast<Chat?>().firstOrNull,
      orElse: () => null,
    );
    final ttl = _perMessageTtlOverride >= 0 ? _perMessageTtlOverride : (chat?.defaultTtlSeconds ?? TtlPreset.oneHour);

    final replyId = _activeReply?.messageId;
    try {
      await ref.read(chatRepositoryProvider).sendDirectMessage(
            chatId: widget.chatId,
            plaintext: '📎 Attachment',
            ttlSeconds: ttl,
            attachmentBytes: bytes,
            attachmentMimeType: mimeType,
            attachmentViewMode: viewPolicy.mode,
            attachmentViewSeconds: viewPolicy.seconds,
            replyToId: replyId,
          );

      if (mounted && replyId != null && _replyingTo?.messageId == replyId) {
        setState(() => _replyingTo = null);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(stellarFriendlyError(context)),
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } finally {
      ref.invalidate(chatMessagesProvider(widget.chatId));
      ref.invalidate(chatListProvider);
    }
  }


  Future<void> _recordVoiceMessage() async {
    final recorder = AudioRecorder();
    String? recordingPath;
    bool recordingStarted = false;

    try {
      final hasPermission = await recorder.hasPermission();
      if (!hasPermission) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(stellarText(context, "Microphone permission is required."))),
          );
        }
        return;
      }

      final directory = await getTemporaryDirectory();
      recordingPath =
          '${directory.path}/stellar_voice_${DateTime.now().microsecondsSinceEpoch}.m4a';

      await recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 96000,
          sampleRate: 44100,
        ),
        path: recordingPath,
      );
      recordingStarted = true;

      if (!mounted) return;

      final shouldSend = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: Text(stellarText(context, "Voice message")),
          content: const Text(
            'Recording is in progress. Press Stop & Send when finished, '
            'or Cancel to discard the recording.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(stellarText(context, "Cancel")),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.stop),
              label: Text(stellarText(context, "Stop & Send")),
            ),
          ],
        ),
      );

      final stoppedPath = await recorder.stop();
      recordingStarted = false;

      if (shouldSend != true || stoppedPath == null || !mounted) return;

      final file = File(stoppedPath);
      if (!await file.exists()) {
        throw StateError('The recording file was not created.');
      }

      final length = await file.length();
      if (length == 0) {
        throw StateError('The recording is empty.');
      }

      if (length > AttachmentPayload.maxBytes) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                stellarText(context, 'Voice message exceeds the 8 MB limit.'),
              ),
            ),
          );
        }
        return;
      }

      final bytes = await file.readAsBytes();
      if (!mounted) return;

      await _sendVoiceMessage(bytes);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    } finally {
      if (recordingStarted) {
        try {
          await recorder.stop();
        } catch (_) {}
      }

      try {
        await recorder.dispose();
      } catch (_) {}

      if (recordingPath != null) {
        try {
          final file = File(recordingPath);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _sendVoiceMessage(Uint8List bytes) async {
    final chatsAsync = ref.read(chatListProvider);
    final chat = chatsAsync.maybeWhen(
      data: (chats) => chats
          .where((c) => c.chatId == widget.chatId)
          .cast<Chat?>()
          .firstOrNull,
      orElse: () => null,
    );

    final ttl = _perMessageTtlOverride >= 0
        ? _perMessageTtlOverride
        : (chat?.defaultTtlSeconds ?? TtlPreset.oneHour);

    final replyId = _activeReply?.messageId;
    await ref.read(chatRepositoryProvider).sendDirectMessage(
      chatId: widget.chatId,
      plaintext: '🎤 Voice message',
      ttlSeconds: ttl,
      attachmentBytes: bytes,
      attachmentMimeType: 'audio/mp4',
      replyToId: replyId,
    );

    if (!mounted) return;
    if (replyId != null && _replyingTo?.messageId == replyId) {
      setState(() => _replyingTo = null);
    }
    ref.invalidate(chatMessagesProvider(widget.chatId));
    ref.invalidate(chatListProvider);
  }

  String _guessMimeType(String path) {
    final ext = path.split('.').last.toLowerCase();
    switch (ext) {
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'mp4':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'pdf':
        return 'application/pdf';
      default:
        return 'application/octet-stream';
    }
  }

  void _sendTypingSignal(bool isTyping) {
    unawaited(
      ref
          .read(chatRepositoryProvider)
          .sendTypingState(widget.chatId, isTyping)
          .catchError((Object _) {}),
    );
  }

  void _handleComposerChanged(String value) {
    _typingStopTimer?.cancel();
    if (value.trim().isEmpty) {
      if (_typingActive) _sendTypingSignal(false);
      _typingActive = false;
      _typingHeartbeatTimer?.cancel();
      return;
    }
    if (!_typingActive) {
      _typingActive = true;
      _sendTypingSignal(true);
      _typingHeartbeatTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        if (_typingActive) _sendTypingSignal(true);
      });
    }
    _typingStopTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!_typingActive) return;
      _typingActive = false;
      _typingHeartbeatTimer?.cancel();
      _sendTypingSignal(false);
    });
  }

  List<Widget> _typingIndicatorWidgets() {
    final names = ref.watch(chatTypingIndicatorProvider)[widget.chatId] ?? <String>{};
    if (names.isEmpty) return const [];
    final label = names.length == 1
        ? '${names.first} ${stellarText(context, "is typing")}'
        : '${names.take(2).join(', ')} ${stellarText(context, "are typing")}';
    return [TypingIndicator(label: label)];
  }

  Future<void> _editMessage(Message message) async {
    final controller = TextEditingController(text: message.bodyPlaintext);
    final value = await showDialog<String>(context: context, builder: (dialogContext) => AlertDialog(
      title: Text(stellarText(context, "Edit message")),
      content: TextField(controller: controller, autofocus: true, maxLines: 5, maxLength: 4000),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(stellarText(context, "Cancel"))),
        FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: Text(stellarText(context, "Save")))],
    ));
    controller.dispose();
    if (value == null || value.trim().isEmpty) return;
    try {
      await ref.read(chatRepositoryProvider).editMessage(message.messageId, value);
      _afterMessageChange(message);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    }
  }

  Future<void> _deleteForEveryone(Message message) async {
    final confirmed = await showDialog<bool>(context: context, builder: (dialogContext) => AlertDialog(
      title: Text(stellarText(context, "Delete for everyone?")),
      content: Text(stellarText(context, "This message will be removed for everyone when their devices receive the update.")),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(stellarText(context, "Cancel"))),
        FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(stellarText(context, "Delete for everyone")))],
    ));
    if (confirmed != true) return;
    try {
      await ref.read(chatRepositoryProvider).deleteMessageForEveryone(message.messageId);
      _afterMessageChange(message, deleted: true);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    }
  }

  Future<void> _handleSend() async {
    if (_typingActive) { _typingActive = false; _typingStopTimer?.cancel(); _typingHeartbeatTimer?.cancel(); _sendTypingSignal(false); }
    final text = _composerController.text.trim();
    if (text.isEmpty) return;

    final chatsAsync = ref.read(chatListProvider);
    final chat = chatsAsync.maybeWhen(
      data: (chats) => chats.where((c) => c.chatId == widget.chatId).cast<Chat?>().firstOrNull,
      orElse: () => null,
    );
    final ttl = _perMessageTtlOverride >= 0 ? _perMessageTtlOverride : (chat?.defaultTtlSeconds ?? TtlPreset.oneHour);

    // chatId convention from ChatListScreen._promptNewDirectChat is

    final replyId = _activeReply?.messageId;

    try {
      await ref.read(chatRepositoryProvider).sendDirectMessage(
            chatId: widget.chatId,
            plaintext: text,
            ttlSeconds: ttl,
            replyToId: replyId,
          );
    } catch (_) {
      if (mounted) {
        // Keep the draft and reply context when a group policy blocks sending.
        await _refreshLocalMessages();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(stellarText(context, 'Could not send message')),
            duration: const Duration(seconds: 8),
          ),
        );
      }
      return;
    }

    if (mounted && _composerController.text.trim() == text) {
      _composerController.clear();
    }
    if (replyId != null && _replyingTo?.messageId == replyId && mounted) {
      setState(() => _replyingTo = null);
    }
    await _refreshLocalMessages();
  }

  Future<void> _showChatTtlPicker(Chat? chat) async {
    if (chat == null) return;
    final selected = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      builder: (_) => TtlPickerSheet(current: chat.defaultTtlSeconds, title: stellarText(context, "Default disappearing timer")),
    );
    if (selected != null) {
      await ref.read(chatRepositoryProvider).updateChatTtl(widget.chatId, selected);
      ref.invalidate(chatListProvider);
    }
  }

  Future<void> _showComposerTtlPicker(Chat? chat) async {
    final selected = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      builder: (_) => TtlPickerSheet(
        current: _perMessageTtlOverride >= 0 ? _perMessageTtlOverride : (chat?.defaultTtlSeconds ?? TtlPreset.oneHour),
        title: stellarText(context, "This message disappears after"),
      ),
    );
    if (selected != null) setState(() => _perMessageTtlOverride = selected);
  }
}


class _StellarConnectionIndicator extends ConsumerStatefulWidget {
  const _StellarConnectionIndicator();

  @override
  ConsumerState<_StellarConnectionIndicator> createState() =>
      _StellarConnectionIndicatorState();
}

class _StellarConnectionIndicatorState
    extends ConsumerState<_StellarConnectionIndicator> {
  Timer? _timer;
  StreamSubscription<bool>? _connectionSubscription;
  bool _online = false;
  bool _pulse = true;

  @override
  void initState() {
    super.initState();
    final relay = ref.read(relayClientProvider);
    _online = relay.isConnected;
    if (Platform.isAndroid) {
      _connectionSubscription =
          relay.connectionStateChanges.listen(_setOnline);
      if (_online) _startPulse();
    } else {
      _updateStatus();
      _timer = Timer.periodic(
        const Duration(milliseconds: 650),
        (_) => _updateStatus(),
      );
    }
  }

  void _updateStatus() {
    if (!mounted) return;
    final online = ref.read(relayClientProvider).isConnected;
    setState(() {
      if (online != _online) {
        _pulse = true;
      } else if (online) {
        _pulse = !_pulse;
      }
      _online = online;
    });
  }

  void _setOnline(bool online) {
    if (!mounted || online == _online) return;
    setState(() {
      _online = online;
      _pulse = true;
    });
    if (online) {
      _startPulse();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _startPulse() {
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(milliseconds: 650),
      (_) {
        if (mounted && _online) setState(() => _pulse = !_pulse);
      },
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _connectionSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = _online
        ? StellarColors.success.withOpacity(_pulse ? 0.98 : 0.48)
        : StellarColors.textSecondary.withOpacity(0.30);

    return Padding(
      padding: const EdgeInsets.only(left: 4, right: 2),
      child: Center(
        child: AnimatedOpacity(
          opacity: _online ? (_pulse ? 1.0 : 0.58) : 0.52,
          duration: const Duration(milliseconds: 280),
          child: Text(
            'S+V🔒',
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.2,
            ),
          ),
        ),
      ),
    );
  }
}

class _NewMessagesBanner extends StatelessWidget {
  const _NewMessagesBanner({
    required this.count,
    required this.onTap,
  });

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Material(
        color: StellarColors.bgElevated,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.mark_chat_unread_outlined,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Text(
                  count == 1 ? 'New message' : '$count new messages',
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DisappearingBanner extends StatelessWidget {
  const _DisappearingBanner({required this.ttlSeconds, required this.onTap});
  final int ttlSeconds;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        color: StellarColors.bgElevated,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.timer_outlined, size: 14, color: StellarColors.textSecondary),
            const SizedBox(width: 6),
            Text(
              'Messages disappear after ${TtlPreset.label(ttlSeconds)} · tap to change',
              style: const TextStyle(fontSize: 12, color: StellarColors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReplyPreview extends StatelessWidget {
  const _ReplyPreview({required this.message, required this.onCancel});
  final Message message;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: StellarColors.bgSurface,
      child: Row(
        children: [
          Container(width: 3, height: 32, color: StellarColors.accentBlue),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message.senderId,
                    style: const TextStyle(color: StellarColors.accentBlue, fontSize: 12, fontWeight: FontWeight.w600)),
                Text(message.bodyPlaintext, maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          IconButton(icon: const Icon(Icons.close, size: 18), onPressed: onCancel),
        ],
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.onSend,
    required this.onVoice,
    required this.onAttach,
    required this.onChanged,
    required this.canSend,
    required this.canAttach,
  });
  final TextEditingController controller;
  final VoidCallback onSend;
  final VoidCallback onVoice;
  final VoidCallback onAttach;
  final ValueChanged<String> onChanged;
  final bool canSend;
  final bool canAttach;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.add_circle_outline, color: StellarColors.textSecondary),
              onPressed: canAttach ? onAttach : null,
            ),
            IconButton(
              tooltip: stellarText(context, "Voice message"),
              icon: const Icon(Icons.mic_none_outlined, color: StellarColors.textSecondary),
              onPressed: canAttach ? onVoice : null,
            ),
            Expanded(
              child: TextField(
                controller: controller,
                minLines: 1,
                maxLines: 5,
                onChanged: canSend ? onChanged : null,
                enabled: canSend,
                decoration: InputDecoration(hintText: stellarText(context, "Message")),
              ),
            ),
            const SizedBox(width: 4),
            Container(
              decoration: const BoxDecoration(shape: BoxShape.circle, gradient: StellarColors.stellarGradient),
              child: IconButton(
                icon: const Icon(Icons.arrow_upward, color: Colors.white),
                onPressed: onSend,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}


class _ChatTimelineItem {
  const _ChatTimelineItem.message(this.message) : callGroup = null;
  const _ChatTimelineItem.call(this.callGroup) : message = null;

  final Message? message;
  final _CallEventTimelineGroup? callGroup;
}

class _CallEventTimelineGroup {
  final List<Message> messages = <Message>[];
}
