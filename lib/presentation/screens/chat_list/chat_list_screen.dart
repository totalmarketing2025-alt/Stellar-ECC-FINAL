import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../l10n/app_localizations.dart';
import '../../../core/moderation/stellar_broadcast.dart';
import '../../../core/security/reputation_service.dart';
import '../../../domain/models/chat.dart';
import '../../state/app_providers.dart';
import '../../state/security_providers.dart';
import '../../widgets/stellar_avatar.dart';
import '../../widgets/expiry_ring.dart';
import '../../widgets/reputation_prompt.dart';
import '../stories/stories_bar.dart';

class ChatListScreen extends ConsumerStatefulWidget {
  const ChatListScreen({super.key, this.selectedChatId});

  final String? selectedChatId;

  @override
  ConsumerState<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends ConsumerState<ChatListScreen> {
  final _searchController = TextEditingController();
  Timer? _refreshTimer;
  Timer? _expiryRefreshTimer;
  DateTime? _scheduledChatExpiry;
  Timer? _broadcastRefreshTimer;
  List<StellarBroadcast> _broadcasts = [];
  String _chatFilter = 'All';
  bool _searchExpanded = false;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) {
      _refreshTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        ref.invalidate(chatListProvider);
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshBroadcasts();
    });
    _broadcastRefreshTimer =
        Timer.periodic(const Duration(seconds: 30), (_) {
      _expireBroadcastsLocally();
      _refreshBroadcasts();
    });
  }

  void _scheduleChatExpiryRefresh(List<Chat> chats) {
    if (!Platform.isAndroid) return;
    final now = DateTime.now();
    DateTime? nextExpiry;
    for (final chat in chats) {
      final expiry = chat.oldestVisibleExpiry;
      if (expiry != null &&
          expiry.isAfter(now) &&
          (nextExpiry == null || expiry.isBefore(nextExpiry))) {
        nextExpiry = expiry;
      }
    }

    if (nextExpiry == _scheduledChatExpiry) return;
    _expiryRefreshTimer?.cancel();
    _expiryRefreshTimer = null;
    _scheduledChatExpiry = nextExpiry;
    if (nextExpiry == null) return;

    final delay = nextExpiry.difference(now);
    _expiryRefreshTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        _expiryRefreshTimer = null;
        _scheduledChatExpiry = null;
        if (mounted) ref.invalidate(chatListProvider);
      },
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _expiryRefreshTimer?.cancel();
    _broadcastRefreshTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final chatsAsync = ref.watch(chatListProvider);
    final wantedModeEnabled = ref.watch(wantedModeWipeEnabledProvider);

    return Scaffold(
      appBar: AppBar(
        title: _searchExpanded
            ? TextField(
                key: const ValueKey('chat-list-search-field'),
                controller: _searchController,
                autofocus: true,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: l10n.searchChatsContacts,
                  border: InputBorder.none,
                  isDense: true,
                ),
                onChanged: (_) => setState(() {}),
              )
            : wantedModeEnabled
                ? const _WantedHeaderTitle()
                : const _StellarHeaderTitle(),
        actions: [
          IconButton(
            key: const ValueKey('chat-list-search-toggle'),
            tooltip: _searchExpanded
                ? stellarText(context, 'Close search')
                : l10n.searchChatsContacts,
            icon: Icon(_searchExpanded ? Icons.close : Icons.search),
            onPressed: () {
              setState(() {
                if (_searchExpanded) _searchController.clear();
                _searchExpanded = !_searchExpanded;
              });
            },
          ),
          IconButton(
            tooltip: stellarText(context, "My Profile"),
            icon: const Icon(Icons.account_circle_outlined),
            onPressed: () {
              final nickname = ref.read(localNicknameProvider)?.trim();
              if (nickname == null || nickname.isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(stellarText(context, "Your profile is not ready yet."))),
                );
                return;
              }
              context.push('/profile/${Uri.encodeComponent(nickname)}');
            },
          ),
          IconButton(
            tooltip: stellarText(context, 'Settings'),
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => context.push('/settings'),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          const Positioned.fill(
            child: Image(
              image: AssetImage('assets/images/chat_background.png'),
              fit: BoxFit.cover,
            ),
          ),
          const Positioned.fill(
            child: ColoredBox(color: Color(0xA6000000)),
          ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x30241248), Colors.transparent, Color(0x24100A28)],
                ),
              ),
            ),
          ),
          Column(
        children: [
          const StoriesBar(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (final filter in const ['All', 'Unread', 'Mentions', 'Replies'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(stellarText(context, filter)),
                      selected: _chatFilter == filter,
                      onSelected: (_) => setState(() => _chatFilter = filter),
                    ),
                  ),
              ]),
            ),
          ),
          Expanded(
            child: chatsAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (err, st) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.cloud_off_outlined,
                        color: StellarColors.textSecondary,
                        size: 36,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        l10n.couldNotLoadChats,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: () => ref.invalidate(chatListProvider),
                        icon: const Icon(Icons.refresh),
                        label: Text(stellarText(context, 'Try again')),
                      ),
                    ],
                  ),
                ),
              ),
              data: (chats) {
                _scheduleChatExpiryRefresh(chats);
                final filtered = _filterChats(chats, _searchController.text)
                    .where((chat) => switch (_chatFilter) {
                      'Unread' => chat.unreadCount > 0,
                      'Mentions' => chat.unreadMentionCount > 0,
                      'Replies' => chat.unreadReplyCount > 0,
                      _ => true,
                    }).toList();
                final visibleBroadcasts =
                    _chatFilter == 'All' &&
                            _searchController.text.trim().isEmpty
                        ? _broadcasts
                        : <StellarBroadcast>[];
                if (filtered.isEmpty && visibleBroadcasts.isEmpty) {
                  final searchOrFilterActive =
                      _searchController.text.trim().isNotEmpty ||
                          _chatFilter != 'All';
                  return _EmptyState(
                    title: searchOrFilterActive
                        ? stellarText(
                            context,
                            'No chats match this search or filter.',
                          )
                        : l10n.noChatsYet,
                    hint: searchOrFilterActive
                        ? stellarText(
                            context,
                            'Clear search and filters to see all chats.',
                          )
                        : l10n.emptyChatsHint,
                    actionLabel: stellarText(
                      context,
                      searchOrFilterActive
                          ? 'Clear filters'
                          : 'Start a conversation',
                    ),
                    onAction: searchOrFilterActive
                        ? () => setState(() {
                            _searchController.clear();
                            _searchExpanded = false;
                            _chatFilter = 'All';
                          })
                        : () => _showNewChatSheet(context),
                  );
                }
                return ListView.separated(
                  itemCount: visibleBroadcasts.length + filtered.length,
                  separatorBuilder: (_, __) =>
                      const Divider(height: 1, color: StellarColors.bgElevated),
                  itemBuilder: (context, index) {
                    if (index < visibleBroadcasts.length) {
                      return _BroadcastAnnouncementCard(
                        key: ValueKey(visibleBroadcasts[index].broadcastId),
                        broadcast: visibleBroadcasts[index],
                      );
                    }
                    return _ChatListTile(
                      chat: filtered[index - visibleBroadcasts.length],
                      selected: widget.selectedChatId ==
                          filtered[index - visibleBroadcasts.length].chatId,
                      onLongPress: () => _showChatActions(filtered[index - visibleBroadcasts.length]),
                    );
                  },
                );
              },
            ),
          ),
        ],
          ),
        ],
      ),
      floatingActionButton: Container(
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          gradient: StellarColors.stellarGradient,
        ),
        child: FloatingActionButton(
          backgroundColor: Colors.transparent,
          elevation: 0,
          onPressed: () => _showNewChatSheet(context),
          child: const Icon(Icons.add, color: Colors.white),
        ),
      ),
    );
  }

  Future<void> _refreshBroadcasts() async {
    final nickname = ref.read(localNicknameProvider)?.trim();
    if (nickname == null || nickname.isEmpty) return;
    try {
      final items = await ref.read(moderationClientProvider).fetchBroadcasts(
            nickname: nickname,
            limit: 20,
            offset: 0,
          );
      if (!mounted) return;
      final cutoff =
          DateTime.now().millisecondsSinceEpoch - 24 * 60 * 60 * 1000;
      final active = items
          .where((item) => item.createdAt > cutoff)
          .toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

      setState(() => _broadcasts = active.isEmpty ? [] : [active.first]);
    } catch (_) {
      _expireBroadcastsLocally();
    }
  }

  void _expireBroadcastsLocally() {
    if (!mounted || _broadcasts.isEmpty) return;

    final cutoff =
        DateTime.now().millisecondsSinceEpoch - 24 * 60 * 60 * 1000;
    final active = _broadcasts
        .where((item) => item.createdAt > cutoff)
        .toList();

    if (active.length != _broadcasts.length) {
      setState(() => _broadcasts = active);
    }
  }

  List<Chat> _filterChats(List<Chat> chats, String query) {
    if (query.trim().isEmpty) return chats;
    final q = query.toLowerCase();
    return chats.where((c) => c.displayName.toLowerCase().contains(q)).toList();
  }

  Future<void> _showChatActions(Chat chat) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      builder: (sheetContext) => SafeArea(child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(chat.isPinned ? Icons.push_pin_outlined : Icons.push_pin),
            title: Text(chat.isPinned ? stellarText(context, "Unpin Chat") : stellarText(context, "Pin Chat")),
            onTap: () async {
              Navigator.pop(sheetContext);
              try {
                await ref.read(chatRepositoryProvider).setChatPinned(chat.chatId, !chat.isPinned);
                ref.invalidate(chatListProvider);
              } catch (_) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(stellarFriendlyError(context))),
                  );
                }
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline, color: StellarColors.danger),
            title: Text(stellarText(context, "Delete from my chats")),
            onTap: () {
              Navigator.pop(sheetContext);
              _confirmDeleteChat(chat);
            },
          ),
        ],
      )),
    );
  }

  Future<void> _confirmDeleteChat(Chat chat) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(stellarText(context, "Delete from this device?")),
        content: Text(stellarText(
          context,
          chat.chatType == ChatType.group
              ? "This clears the group messages on this device and hides the group until new activity. Your membership remains active."
              : "This removes the conversation only from this device. The other person keeps their copy.",
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(stellarText(context, "Cancel"))),
          TextButton(onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(stellarText(context, "Delete"))),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(chatRepositoryProvider).deleteLocalChat(chat.chatId);
      ref.invalidate(chatListProvider);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarFriendlyError(context))),
        );
      }
    }
  }

  void _showNewChatSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: StellarColors.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.person_add_alt_1, color: StellarColors.accentBlue),
              title: Text(AppLocalizations.of(sheetContext).newDirectChat),
              onTap: () {
                Navigator.pop(sheetContext);
                _promptNewDirectChat(context);
              },
            ),
            ListTile(
              leading: const Icon(Icons.group_add, color: StellarColors.accentPurple),
              title: Text(AppLocalizations.of(sheetContext).newGroup),
              onTap: () {
                Navigator.pop(sheetContext);
                context.push('/group/new');
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _promptNewDirectChat(BuildContext context) async {
    final controller = TextEditingController();
    final nickname = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: StellarColors.bgElevated,
        title: Text(stellarText(context, "Start a chat")),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(hintText: stellarText(context, "@nickname")),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(stellarText(context, "Cancel")),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
            child: Text(stellarText(context, "Start")),
          ),
        ],
      ),
    );

    if (nickname == null || nickname.isEmpty || !mounted) return;

    final peerName = nickname
        .trim()
        .replaceFirst(RegExp(r'^@'), '')
        .toLowerCase();

    if (peerName.isEmpty) return;

    final repo = ref.read(chatRepositoryProvider);
    final chatId = 'direct_$peerName';
    await repo.createDirectChat(
      chatId: chatId,
      displayName: peerName,
      peerName: peerName,
      peerDeviceId: 1,
    );
    ref.invalidate(chatListProvider);
    if (mounted) {
      if (Platform.isWindows) {
        context.go('/chat/$chatId');
      } else {
        context.push('/chat/$chatId');
      }
    }
  }
}

class _ChatListTile extends ConsumerWidget {
  const _ChatListTile({
    required this.chat,
    required this.onLongPress,
    this.selected = false,
  });
  final Chat chat;
  final VoidCallback onLongPress;
  final bool selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GestureDetector(
      onSecondaryTap: Platform.isWindows ? onLongPress : null,
      child: ListTile(
        selected: selected,
        selectedTileColor: StellarColors.accentBlue.withOpacity(0.12),
        onTap: () {
          final location = '/chat/${chat.chatId}';
          if (Platform.isWindows) {
            context.go(location);
          } else {
            context.push(location);
          }
        },
        onLongPress: onLongPress,
        leading: StellarAvatar(
          seed: chat.chatId,
          label: chat.displayName,
          photoBytes: chat.chatType == ChatType.direct && chat.peerName != null
              ? ref
                  .watch(profilePhotoBytesProvider(chat.peerName!))
                  .asData
                  ?.value
              : null,
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                chat.displayName,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            if (chat.isPinned)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: Icon(
                  Icons.push_pin,
                  size: 15,
                  color: StellarColors.textSecondary,
                ),
              ),
          ],
        ),
        subtitle: Text(
          chat.lastMessagePreview ?? 'No messages yet',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: StellarColors.textSecondary),
        ),
        trailing: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (chat.oldestVisibleExpiry != null)
              ExpiryRing(expiresAt: chat.oldestVisibleExpiry!, size: 18),
            if (chat.unreadCount > 0) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: StellarColors.accentPurple,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text('${chat.unreadCount}',
                    style: const TextStyle(color: Colors.white, fontSize: 12)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.title,
    required this.hint,
    required this.actionLabel,
    required this.onAction,
  });

  final String title;
  final String hint;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: StellarColors.stellarGradient,
              ),
              child: const Icon(Icons.chat_bubble_outline, color: Colors.white),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              hint,
              textAlign: TextAlign.center,
              style: TextStyle(color: StellarColors.textSecondary),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onAction,
              icon: const Icon(Icons.add),
              label: Text(actionLabel),
            ),
          ],
        ),
      ),
    );
  }
}



class _BroadcastAnnouncementCard extends ConsumerStatefulWidget {
  const _BroadcastAnnouncementCard({
    super.key,
    required this.broadcast,
  });

  final StellarBroadcast broadcast;

  @override
  ConsumerState<_BroadcastAnnouncementCard> createState() =>
      _BroadcastAnnouncementCardState();
}

class _BroadcastAnnouncementCardState
    extends ConsumerState<_BroadcastAnnouncementCard> {
  late final Future<Uint8List?>? _imageFuture;

  bool get _isImage =>
      widget.broadcast.attachmentMimeType?.toLowerCase().startsWith('image/') ??
      false;

  @override
  void initState() {
    super.initState();
    _imageFuture = _isImage ? _fetchAttachment() : null;
  }

  Future<Uint8List?> _fetchAttachment() async {
    final nickname = ref.read(localNicknameProvider)?.trim();
    if (nickname == null || nickname.isEmpty) return null;
    final bytes = await ref.read(moderationClientProvider).fetchBroadcastAttachment(
          broadcastId: widget.broadcast.broadcastId,
          nickname: nickname,
        );
    await ReputationService.instance.checkAttachment(bytes);
    return bytes;
  }

  Future<void> _openAttachment() async {
    try {
      final bytes = await (_imageFuture ?? _fetchAttachment());
      if (!mounted || bytes == null) return;

      if (_isImage) {
        await ReputationService.instance.checkAttachment(bytes);
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          barrierColor: Colors.black87,
          builder: (_) => Dialog(
            backgroundColor: Colors.black,
            insetPadding: const EdgeInsets.all(12),
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 5,
              child: Image.memory(bytes, fit: BoxFit.contain),
            ),
          ),
        );
        return;
      }

      final mime = widget.broadcast.attachmentMimeType ?? 'Unknown file';
      final content = mime.toLowerCase().startsWith('text/plain')
          ? utf8.decode(bytes, allowMalformed: true)
          : '$mime\n${bytes.length} bytes';

      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: StellarColors.bgSurface,
          title: Text(stellarText(context, "Broadcast attachment")),
          content: SingleChildScrollView(
            child: SelectableText(content),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(stellarText(context, "CLOSE")),
            ),
          ],
        ),
      );
    } on BlockedAttachment {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, 'Vulcan blocked this attachment'))),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarFriendlyError(context))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final broadcast = widget.broadcast;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF142D46), Color(0xFF101D32)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: StellarColors.accentBlue.withOpacity(0.55),
        ),
        boxShadow: [
          BoxShadow(
            color: StellarColors.accentBlue.withOpacity(0.10),
            blurRadius: 14,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.campaign_rounded,
                  color: StellarColors.accentBlue, size: 22),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'STELLAR BROADCAST',
                  style: TextStyle(
                    color: StellarColors.textPrimary,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
              _broadcastBadge('BROADCAST', StellarColors.accentBlue),
              const SizedBox(width: 6),
              _broadcastBadge('NO REPLY', StellarColors.danger),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            broadcast.title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 7),
          Linkify(
            text: broadcast.message,
            style: const TextStyle(
              color: StellarColors.textPrimary,
              height: 1.45,
            ),
            linkStyle: const TextStyle(
              color: StellarColors.accentBlue,
              decoration: TextDecoration.underline,
            ),
            onOpen: (link) async {
              final uri = Uri.tryParse(link.url);
              if (uri == null || uri.host.isEmpty ||
                  (uri.scheme != 'https' && uri.scheme != 'http')) {
                return;
              }
              try {
                if (!await confirmReputationLink(context, uri) || !context.mounted) return;
                if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
              } catch (_) {
                // Do not include the private URL in the error message.
              }
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(stellarText(context, 'Unable to open link'))),
              );
            },
          ),
          if (_isImage) ...[
            const SizedBox(height: 12),
            FutureBuilder<Uint8List?>(
              future: _imageFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(
                    child: Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(),
                    ),
                  );
                }
                if (snapshot.error is BlockedAttachment) {
                  return Text(
                    stellarText(context, 'Vulcan blocked this attachment'),
                    style: const TextStyle(color: StellarColors.danger),
                  );
                }
                if (!snapshot.hasData || snapshot.data == null) {
                  return const Text(
                    'Image preview unavailable',
                    style: TextStyle(color: StellarColors.textSecondary),
                  );
                }
                final preview = GestureDetector(
                  onTap: _openAttachment,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.memory(
                      snapshot.data!,
                      height: 190,
                      width: double.infinity,
                      cacheWidth: Platform.isAndroid
                          ? (MediaQuery.sizeOf(context).width *
                                  MediaQuery.devicePixelRatioOf(context))
                              .round()
                          : null,
                      cacheHeight: Platform.isAndroid
                          ? (190 * MediaQuery.devicePixelRatioOf(context))
                              .round()
                          : null,
                      fit: BoxFit.cover,
                    ),
                  ),
                );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    preview,
                    const SizedBox(height: 5),
                    Text(
                      stellarText(context, "Tap image to zoom"),
                      style: const TextStyle(
                        color: StellarColors.textSecondary,
                        fontSize: 11,
                      ),
                    ),
                  ],
                );
              },
            ),
          ] else if (broadcast.hasAttachment) ...[
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _openAttachment,
              icon: const Icon(Icons.attach_file),
              label: Text(stellarText(context, "OPEN ATTACHMENT")),
            ),
          ],
        ],
      ),
    );
  }

  Widget _broadcastBadge(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(
        color: color.withOpacity(0.13),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withOpacity(0.65)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 9,
          fontWeight: FontWeight.bold,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}

class _StellarHeaderTitle extends StatelessWidget {
  const _StellarHeaderTitle();

  @override
  Widget build(BuildContext context) {
    return const Text.rich(
      TextSpan(
        children: [
          TextSpan(text: 'Stellar '),
          TextSpan(
            text: '✨️',
            style: TextStyle(
              color: StellarColors.accentPurple,
              shadows: [
                Shadow(color: StellarColors.accentPurple, blurRadius: 12),
                Shadow(color: StellarColors.accentPurple, blurRadius: 5),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WantedHeaderTitle extends StatefulWidget {
  const _WantedHeaderTitle();

  @override
  State<_WantedHeaderTitle> createState() => _WantedHeaderTitleState();
}

class _WantedHeaderTitleState extends State<_WantedHeaderTitle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
    lowerBound: 0.35,
    upperBound: 1.0,
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text('Stellar '),
        FadeTransition(
          opacity: _pulse,
          child: const Text(
            'WANTED',
            style: TextStyle(
              color: Color(0xFFB66DFF),
              fontWeight: FontWeight.w900,
              letterSpacing: 1.2,
            ),
          ),
        ),
      ],
    );
  }
}
