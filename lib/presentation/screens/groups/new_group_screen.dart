import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';
import '../../state/app_providers.dart';
import 'group_member_picker_sheet.dart';

class NewGroupScreen extends ConsumerStatefulWidget {
  const NewGroupScreen({super.key});

  @override
  ConsumerState<NewGroupScreen> createState() => _NewGroupScreenState();
}

class _NewGroupScreenState extends ConsumerState<NewGroupScreen> {
  final _nameController = TextEditingController();
  final _members = <String>{};
  bool _creating = false;
  String? _pendingGroupId;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(stellarText(context, 'New Group')),
        actions: [
          TextButton(
            onPressed: _canCreate ? _createGroup : null,
            child: _creating
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(stellarText(context, 'Create')),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _nameController,
            maxLength: 64,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              labelText: stellarText(context, 'Group name'),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  stellarText(context, 'Members'),
                  style: const TextStyle(
                    color: StellarColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _creating ? null : _selectMembers,
                icon: const Icon(Icons.person_add_alt_1, size: 18),
                label: Text(stellarText(context, 'Choose from chats')),
              ),
            ],
          ),
          if (_members.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Text(
                stellarText(context, 'Choose people from your existing chats'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: StellarColors.textSecondary,
                ),
              ),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _members
                  .map(
                    (nickname) => Chip(
                      label: Text('@$nickname'),
                      backgroundColor: StellarColors.bgSurface,
                      deleteIcon: const Icon(Icons.close, size: 16),
                      onDeleted: _creating
                          ? null
                          : () => setState(() => _members.remove(nickname)),
                    ),
                  )
                  .toList(growable: false),
            ),
        ],
      ),
    );
  }

  bool get _canCreate =>
      !_creating &&
      _members.isNotEmpty &&
      _nameController.text.trim().isNotEmpty;

  Future<void> _selectMembers() async {
    final selected = await GroupMemberPickerSheet.show(context);
    if (!mounted || selected == null) return;
    setState(() {
      _members.addAll(selected);
    });
  }

  Future<void> _createGroup() async {
    if (!_canCreate) return;
    setState(() => _creating = true);
    final chatId = _pendingGroupId ??= 'group_${const Uuid().v4()}';
    try {
      final repo = ref.read(chatRepositoryProvider);
      await repo.createGroupChat(
        chatId: chatId,
        displayName: _nameController.text.trim(),
        memberNicknames: _members.toList(growable: false),
      );
      ref.invalidate(chatListProvider);
      if (mounted) context.go('/chat/$chatId');
    } catch (error) {
      ref.invalidate(chatListProvider);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "${stellarText(context, 'Could not create group')}: $error",
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }
}
