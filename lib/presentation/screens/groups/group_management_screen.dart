import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../domain/models/contact.dart';
import '../../../domain/models/chat.dart';
import '../../../l10n/stellar_translations.dart';
import '../../state/app_providers.dart';
import '../../widgets/stellar_avatar.dart';
import '../../widgets/ttl_picker_sheet.dart';
import 'group_member_picker_sheet.dart';

class GroupManagementScreen extends ConsumerWidget {
  const GroupManagementScreen({super.key, required this.chatId});
  final String chatId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final membersAsync = ref.watch(groupMembersProvider(chatId));
    final stateAsync = ref.watch(groupMembershipStateProvider(chatId));
    final policyAsync = ref.watch(groupPolicyProvider(chatId));
    final chats = ref.watch(chatListProvider).asData?.value ?? const <Chat>[];
    var currentTtl = TtlPreset.oneHour;
    for (final chat in chats) {
      if (chat.chatId == chatId) {
        currentTtl = chat.defaultTtlSeconds;
        break;
      }
    }
    final groupState = stateAsync.asData?.value;
    final needsKeySync = groupState != null &&
        (groupState['active'] as int? ?? 1) == 1 &&
        (groupState['local_key_epoch'] as int? ?? 0) <
            (groupState['membership_epoch'] as int? ?? 1);
    final localNickname =
        ref.watch(localNicknameProvider)?.trim().toLowerCase() ?? '';

    return Scaffold(
      appBar: AppBar(title: Text(stellarText(context, 'Group Settings'))),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(
              Icons.timer_outlined,
              color: StellarColors.accentPurple,
            ),
            title: Text(stellarText(context, 'Default disappearing timer')),
            onTap: () => showModalBottomSheet<int>(
              context: context,
              backgroundColor: StellarColors.bgElevated,
              builder: (_) => TtlPickerSheet(
                current: currentTtl,
                title: stellarText(context, 'Default disappearing timer'),
              ),
            ).then((selectedTtl) async {
              if (selectedTtl == null || selectedTtl == currentTtl) return;
              try {
                await ref.read(chatRepositoryProvider)
                    .updateChatTtl(chatId, selectedTtl);
                ref.invalidate(chatListProvider);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(stellarText(context, 'Group timer updated'))),
                  );
                }
              } catch (error) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('${stellarText(context, 'Could not update group timer')}: $error')),
                  );
                }
              }
            }),
            subtitle: Text(stellarText(context, TtlPreset.label(currentTtl))),
          ),
          policyAsync.when(
            loading: () => const SizedBox.shrink(),
            error: (error, _) => Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '${stellarText(context, 'Could not load group settings')}: $error',
                style: const TextStyle(color: StellarColors.danger),
              ),
            ),
            data: (policy) {
              final isOwner =
                  (groupState?['active'] as int? ?? 1) == 1 &&
                  (groupState?['owner_nickname'] as String?)
                          ?.trim()
                          .toLowerCase() ==
                      localNickname;
              final canSend = (policy['members_can_send'] as int? ?? 1) == 1;
              final canSendMedia =
                  (policy['members_can_send_media'] as int? ?? 1) == 1;
              final slowMode = policy['slow_mode_seconds'] as int? ?? 0;
              return Column(
                children: [
                  SwitchListTile(
                    secondary: const Icon(Icons.chat_bubble_outline),
                    title: Text(stellarText(context, 'Members can send messages')),
                    subtitle: Text(stellarText(
                      context,
                      'When off, only the owner and admins can post',
                    )),
                    value: canSend,
                    onChanged: isOwner
                        ? (value) => _updatePolicy(
                              context,
                              ref,
                              policy,
                              membersCanSend: value,
                            )
                        : null,
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.attach_file),
                    title: Text(stellarText(context, 'Members can send media')),
                    value: canSendMedia,
                    onChanged: isOwner
                        ? (value) => _updatePolicy(
                              context,
                              ref,
                              policy,
                              membersCanSendMedia: value,
                            )
                        : null,
                  ),
                  ListTile(
                    leading: const Icon(Icons.hourglass_bottom),
                    title: Text(stellarText(context, 'Slow mode')),
                    trailing: DropdownButton<int>(
                      value: slowMode,
                      items: [
                        for (final seconds in const [0, 10, 30, 60, 300])
                          DropdownMenuItem(
                            value: seconds,
                            child: Text(stellarText(context, switch (seconds) {
                              0 => 'Off',
                              10 => '10 seconds',
                              30 => '30 seconds',
                              60 => '1 minute',
                              _ => '5 minutes',
                            })),
                          ),
                      ],
                      onChanged: isOwner
                          ? (value) {
                              if (value != null) {
                                _updatePolicy(
                                  context,
                                  ref,
                                  policy,
                                  slowModeSeconds: value,
                                );
                              }
                            }
                          : null,
                    ),
                  ),
                ],
              );
            },
          ),
          if (needsKeySync)
            ListTile(
              leading: const Icon(Icons.sync, color: StellarColors.accentBlue),
              title: Text(stellarText(context, 'Group encryption needs synchronization')),
              trailing: TextButton(
                onPressed: () => _retryGroupKeySync(context, ref),
                child: Text(stellarText(context, 'Retry')),
              ),
            ),
          if ((groupState?['active'] as int? ?? 1) == 1)
            ListTile(
              leading: const Icon(Icons.history, color: StellarColors.accentBlue),
              title: Text(stellarText(context, 'Sync group history')),
              subtitle: Text(stellarText(
                context,
                'Ask current members to send available unexpired history',
              )),
              onTap: () => _syncHistory(context, ref),
            ),
          if ((groupState?['active'] as int? ?? 1) == 1)
            ListTile(
              leading: const Icon(Icons.logout, color: StellarColors.danger),
              title: Text(stellarText(context, 'Leave Group')),
              onTap: () => _leaveGroup(context, ref),
            ),
          if ((groupState?['active'] as int? ?? 1) == 1 &&
              (groupState?['owner_nickname'] as String?)
                      ?.trim()
                      .toLowerCase() ==
                  localNickname)
            ListTile(
              leading: const Icon(Icons.group_off, color: StellarColors.danger),
              title: Text(stellarText(context, 'Close group for everyone')),
              onTap: () => _closeGroup(context, ref),
            ),
          const Divider(color: StellarColors.bgElevated),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  stellarText(context, 'Members'),
                  style: const TextStyle(
                    color: StellarColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                membersAsync.when(
                  loading: () => const SizedBox.shrink(),
                  error: (error, _) => const SizedBox.shrink(),
                  data: (members) => stateAsync.when(
                    loading: () => const SizedBox.shrink(),
                    error: (error, _) => const SizedBox.shrink(),
                    data: (state) {
                      final ownerNames = state?['owner_nickname'] is String
                          ? <String>[state!['owner_nickname'] as String]
                          : members
                              .where((member) => member.role == GroupRole.owner)
                              .map((member) => member.nickname)
                              .toList(growable: false);
                      final owner = ownerNames.isEmpty ? '' : ownerNames.first;
                      final active = (state?['active'] as int? ?? 1) == 1;
                      final canManage = active &&
                          owner.trim().toLowerCase() == localNickname;
                      if (!canManage) return const SizedBox.shrink();
                      return TextButton.icon(
                        onPressed: () => _addMembers(context, ref, members),
                        icon: const Icon(
                          Icons.person_add_alt_1,
                          size: 16,
                          color: StellarColors.accentBlue,
                        ),
                        label: Text(
                          stellarText(context, 'Add'),
                          style: const TextStyle(
                            color: StellarColors.accentBlue,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          membersAsync.when(
            loading: () => const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            ),
            error: (error, _) => Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                "${stellarText(context, 'Could not load group members')}: $error",
                style: const TextStyle(color: StellarColors.danger),
              ),
            ),
            data: (members) => stateAsync.when(
              loading: () => const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (error, _) => Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  "${stellarText(context, 'Could not load group members')}: $error",
                  style: const TextStyle(color: StellarColors.danger),
                ),
              ),
              data: (state) {
                final ownerNames = state?['owner_nickname'] is String
                    ? <String>[state!['owner_nickname'] as String]
                    : members
                        .where((member) => member.role == GroupRole.owner)
                        .map((member) => member.nickname)
                        .toList(growable: false);
                final owner = ownerNames.isEmpty ? '' : ownerNames.first;
                final active = (state?['active'] as int? ?? 1) == 1;
                if (!active) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      stellarText(context, 'You are no longer a group member'),
                      style: const TextStyle(color: StellarColors.textSecondary),
                    ),
                  );
                }
                if (members.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      stellarText(context, 'No other members yet'),
                      style: const TextStyle(color: StellarColors.textSecondary),
                    ),
                  );
                }
                final isOwner =
                    owner.trim().toLowerCase() == localNickname;
                final isAdmin = members.any((member) =>
                    member.nickname.toLowerCase() == localNickname &&
                    member.role == GroupRole.admin);
                final canManage = isOwner || isAdmin;
                return Column(
                  children: members
                      .map(
                        (member) => ListTile(
                          leading: StellarAvatar(
                            seed: member.nickname,
                            label: member.nickname,
                            size: 40,
                          ),
                          title: Text(member.nickname),
                          subtitle: Text(
                            stellarText(
                              context,
                              switch (member.role) {
                                 GroupRole.owner => 'Owner',
                                 GroupRole.admin => 'Admin',
                                 GroupRole.member => 'Member',
                               },
                            ),
                          ),
                          trailing: member.role == GroupRole.owner
                              ? null
                              : isOwner
                                      ? PopupMenuButton<String>(
                                          tooltip: stellarText(context, 'Member options'),
                                          onSelected: (role) =>
                                              _changeRole(context, ref, member, role),
                                          itemBuilder: (context) => [
                                            PopupMenuItem(
                                              value: GroupRole.admin.name,
                                              child: Text(stellarText(context, 'Make admin')),
                                            ),
                                            PopupMenuItem(
                                              value: GroupRole.member.name,
                                              child: Text(stellarText(context, 'Make member')),
                                            ),
                                            const PopupMenuDivider(),
                                            PopupMenuItem(
                                              value: 'remove',
                                              child: Text(stellarText(context, 'Remove member')),
                                            ),
                                          ],
                                          icon: const Icon(Icons.more_vert),
                                        )
                                      : canManage && member.role == GroupRole.member
                                          ? IconButton(
                                              tooltip: stellarText(context, 'Remove member'),
                                              icon: const Icon(
                                                Icons.remove_circle_outline,
                                                color: StellarColors.danger,
                                              ),
                                              onPressed: () => _removeMember(
                                                context,
                                                ref,
                                                member,
                                              ),
                                            )
                                          : null,
                        ),
                      )
                      .toList(growable: false),
                );
              },
            ),
          ),
          const Divider(color: StellarColors.bgElevated),
          ListTile(
            leading: const Icon(
              Icons.info_outline,
              color: StellarColors.textSecondary,
            ),
            title: Text(stellarText(context, 'Group member changes are encrypted')),
          ),
        ],
      ),
    );
  }

  Future<void> _updatePolicy(
    BuildContext context,
    WidgetRef ref,
    Map<String, Object?> current, {
    bool? membersCanSend,
    bool? membersCanSendMedia,
    int? slowModeSeconds,
  }) async {
    try {
      await ref.read(chatRepositoryProvider).updateGroupPolicy(
        groupId: chatId,
        membersCanSend: membersCanSend ??
            ((current['members_can_send'] as int? ?? 1) == 1),
        membersCanSendMedia: membersCanSendMedia ??
            ((current['members_can_send_media'] as int? ?? 1) == 1),
        slowModeSeconds:
            slowModeSeconds ?? current['slow_mode_seconds'] as int? ?? 0,
      );
      ref.invalidate(groupPolicyProvider(chatId));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Group settings updated'))),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(
            '${stellarText(context, 'Could not update group settings')}: $error',
          )),
        );
      }
    }
  }

  Future<void> _syncHistory(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(chatRepositoryProvider).syncGroupHistory(chatId);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(
            context,
            'History request sent to current members',
          ))),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(
            '${stellarText(context, 'Could not request group history')}: $error',
          )),
        );
      }
    }
  }

  Future<void> _changeRole(
    BuildContext context,
    WidgetRef ref,
    GroupMember member,
    String role,
  ) async {
    if (role == 'remove') {
      await _removeMember(context, ref, member);
      return;
    }
    try {
      await ref.read(chatRepositoryProvider).updateGroupMemberRole(
        groupId: chatId,
        nickname: member.nickname,
        role: role,
      );
      ref.invalidate(groupMembersProvider(chatId));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Group role updated'))),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${stellarText(context, 'Could not update group role')}: $error')),
        );
      }
    }
  }

  Future<void> _closeGroup(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(stellarText(dialogContext, 'Close group for everyone?')),
        content: Text(stellarText(
          dialogContext,
          'All members will stop receiving new messages. Their saved history will remain on their devices.',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(stellarText(dialogContext, 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(stellarText(dialogContext, 'Close group')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await ref.read(chatRepositoryProvider).closeGroupForEveryone(chatId);
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Group closed for everyone'))),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${stellarText(context, 'Could not close group')}: $error')),
        );
      }
    }
  }

  Future<void> _leaveGroup(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(stellarText(dialogContext, 'Leave group?')),
        content: Text(stellarText(
          dialogContext,
          'Your leave request goes to the owner; you may receive messages until it is processed.',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(stellarText(dialogContext, 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(stellarText(dialogContext, 'Leave Group')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    try {
      final state = await ref.read(groupMembershipStateProvider(chatId).future);
      final owner = state?['owner_nickname'] as String? ?? '';
      final localNickname =
          ref.read(localNicknameProvider)?.trim().toLowerCase() ?? '';
      if (owner.trim().toLowerCase() == localNickname) {
        final members = await ref.read(groupMembersProvider(chatId).future);
        final candidates = members
            .where((member) => member.nickname.trim().toLowerCase() != localNickname)
            .toList(growable: false);
        if (candidates.isEmpty) {
          throw StateError(stellarText(context, 'Add another member before leaving as owner'));
        }
        final selectedOwner = await showDialog<String>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(stellarText(dialogContext, 'Choose new owner')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: candidates
                  .map((member) => ListTile(
                        leading: StellarAvatar(
                          seed: member.nickname,
                          label: member.nickname,
                          size: 36,
                        ),
                        title: Text(member.nickname),
                        onTap: () => Navigator.pop(dialogContext, member.nickname),
                      ))
                  .toList(growable: false),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(stellarText(dialogContext, 'Cancel')),
              ),
            ],
          ),
        );
        if (selectedOwner == null || !context.mounted) return;
        await ref.read(chatRepositoryProvider).transferGroupOwnership(
              groupId: chatId,
              newOwnerNickname: selectedOwner,
            );
      }

      await ref.read(chatRepositoryProvider).leaveGroup(chatId);
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Leave request sent'))),
        );
        Navigator.of(context).maybePop();
      }
    } catch (error) {
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${stellarText(context, 'Could not leave group')}: $error')),
        );
      }
    }
  }

  Future<void> _retryGroupKeySync(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(chatRepositoryProvider).retryGroupKeySync(chatId);
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Group encryption synchronized'))),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${stellarText(context, 'Could not synchronize group encryption')}: $error')),
        );
      }
    }
  }

  Future<void> _addMembers(
    BuildContext context,
    WidgetRef ref,
    List<GroupMember> currentMembers,
  ) async {
    final selected = await GroupMemberPickerSheet.show(
      context,
      excludedNicknames: currentMembers
          .map((member) => member.nickname)
          .toSet(),
    );
    if (selected == null || selected.isEmpty || !context.mounted) return;

    try {
      await ref.read(chatRepositoryProvider).addGroupMembers(
            groupId: chatId,
            memberNicknames: selected,
          );
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stellarText(context, 'Group members updated'))),
        );
      }
    } catch (error) {
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "${stellarText(context, 'Could not add group members')}: $error",
            ),
          ),
        );
      }
    }
  }

  Future<void> _removeMember(
    BuildContext context,
    WidgetRef ref,
    GroupMember member,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(stellarText(dialogContext, 'Remove member?')),
        content: Text(
          stellarText(dialogContext, 'This member will lose access to new group messages.'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(stellarText(dialogContext, 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(stellarText(dialogContext, 'Remove')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    try {
      await ref.read(chatRepositoryProvider).removeGroupMember(
            groupId: chatId,
            nickname: member.nickname,
          );
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
    } catch (error) {
      ref.invalidate(groupMembersProvider(chatId));
      ref.invalidate(groupMembershipStateProvider(chatId));
      ref.invalidate(chatListProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "${stellarText(context, 'Could not remove group member')}: $error",
            ),
          ),
        );
      }
    }
  }
}
