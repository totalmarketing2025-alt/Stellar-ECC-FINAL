import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/security/blocked_users.dart';
import '../../l10n/stellar_translations.dart';
import '../state/app_providers.dart';

class BlockUserTile extends ConsumerWidget {
  const BlockUserTile(this.peer, {super.key});
  final String peer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.watch(blockedStoreProvider);
    final name = peerKey(peer);
    if (name.isEmpty || store.owner.isEmpty || name == store.owner) {
      return const SizedBox.shrink();
    }
    return ref.watch(blockedUsersProvider).when(
      loading: () => const LinearProgressIndicator(),
      error: (_, __) => _retry(context, ref),
      data: (users) {
        final blocked = users.contains(name);
        final label = stellarText(context, blocked ? 'Unblock user' : 'Block user');
        return ListTile(
          leading: Icon(blocked ? Icons.person_add_alt : Icons.block),
          title: Text(label),
          subtitle: Text('@$name'),
          onTap: () async {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dialog) => AlertDialog(
                title: Text('$label @$name?'),
                content: Text(stellarText(context, blocked
                    ? 'Allow new messages, calls and stories on this device.'
                    : 'Stop new messages, calls and stories from this user on this device. Existing chats and shared group membership remain.')),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(dialog), child: Text(stellarText(context, 'Cancel'))),
                  FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(label)),
                ],
              ),
            );
            if (!context.mounted || confirmed != true || ref.read(blockedStoreProvider) != store) return;
            final container = ProviderScope.containerOf(context, listen: false);
            try {
              await store.change(name, !blocked);
              container.invalidate(blockedUsersProvider);
            } catch (_) {
              if (context.mounted) _feedback(context, 'Could not update blocked users');
            }
          },
        );
      },
    );
  }
}

Widget _retry(BuildContext context, WidgetRef ref) => TextButton(
  onPressed: () => ref.invalidate(blockedUsersProvider),
  child: Text(stellarText(context, 'Retry')),
);

class BlockedUsersScreen extends ConsumerWidget {
  const BlockedUsersScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    appBar: AppBar(title: Text(stellarText(context, 'Blocked users'))),
    body: ref.watch(blockedUsersProvider).when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(child: _retry(context, ref)),
      data: (users) => users.isEmpty
          ? Center(child: Text(stellarText(context, 'No blocked users')))
          : ListView(children: [
              for (final peer in users.toList()..sort())
                BlockUserTile(peer, key: ValueKey(peer)),
            ]),
    ),
  );
}

void _feedback(BuildContext context, String text) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(stellarText(context, text))));
}

Future<void> reportContent(BuildContext context, WidgetRef ref, {
  required String author,
  required String id,
  required bool story,
}) async {
  final me = ref.read(localNicknameProvider);
  final target = peerKey(author);
  if (me == null || me.isEmpty || target.isEmpty || target == peerKey(me) || id.trim().isEmpty) return;
  const reasons = ['Spam', 'Harassment or abuse', 'Scam or fraud', 'Other'];
  var reason = reasons.first;
  var details = '';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(builder: (context, update) => AlertDialog(
      scrollable: true,
      title: Text(stellarText(context, story ? 'Report story' : 'Report message')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text('@$target'),
        Text(stellarText(context, 'This report sends the author, item ID, reason and your notes.')),
        DropdownButtonFormField<String>(
          isExpanded: true,
          value: reason,
          items: [for (final item in reasons)
            DropdownMenuItem(value: item, child: Text(stellarText(context, item)))],
          onChanged: (value) => update(() => reason = value ?? reason),
        ),
        TextField(maxLength: 500, maxLines: 3, onChanged: (value) => details = value,
          decoration: InputDecoration(labelText: stellarText(context, 'Details (optional)'))),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog), child: Text(stellarText(context, 'Cancel'))),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(stellarText(context, 'Submit report'))),
      ],
    )),
  );
  if (!context.mounted || confirmed != true || me != ref.read(localNicknameProvider)) return;
  try {
    await ref.read(moderationClientProvider).submitReport(
      target: target, reason: reason, nickname: me,
      description: '${story ? "Story" : "Message"} ID: $id\n${details.trim()}',
    );
    if (context.mounted) _feedback(context, 'Report submitted');
  } catch (_) {
    if (context.mounted) _feedback(context, 'Could not submit report');
  }
}
