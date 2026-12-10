import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../domain/models/chat.dart';
import '../../../l10n/stellar_translations.dart';
import '../../state/app_providers.dart';

class GroupMemberPickerSheet extends ConsumerStatefulWidget {
  const GroupMemberPickerSheet({
    super.key,
    this.excludedNicknames = const <String>{},
  });

  final Set<String> excludedNicknames;

  static Future<List<String>?> show(
    BuildContext context, {
    Set<String> excludedNicknames = const <String>{},
  }) {
    return showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: StellarColors.bgElevated,
      builder: (_) => GroupMemberPickerSheet(
        excludedNicknames: excludedNicknames,
      ),
    );
  }

  @override
  ConsumerState<GroupMemberPickerSheet> createState() =>
      _GroupMemberPickerSheetState();
}

class _GroupMemberPickerSheetState
    extends ConsumerState<GroupMemberPickerSheet> {
  final _searchController = TextEditingController();
  final _usernameController = TextEditingController();
  final Set<String> _selected = <String>{};
  final Map<String, String> _selectedNicknames = <String, String>{};
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    _usernameController.dispose();
    super.dispose();
  }

  void _addTypedUsername(BuildContext context) {
    final nickname = _usernameController.text.trim().replaceFirst(RegExp(r'^@'), '');
    final key = nickname.toLowerCase();
    final ownNickname = ref.read(localNicknameProvider)?.trim().toLowerCase();
    final excluded = widget.excludedNicknames.map((value) => value.trim().toLowerCase()).toSet();
    if (nickname.isEmpty || nickname.contains(RegExp(r'\\s'))) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, 'Enter a valid Stellar username'))),
      );
      return;
    }
    if (key == ownNickname || excluded.contains(key) || _selected.contains(key)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, 'This member is already selected'))),
      );
      return;
    }
    setState(() {
      _selected.add(key);
      _selectedNicknames[key] = nickname;
      _usernameController.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final chats = ref.watch(chatListProvider);
    final ownNickname = ref.watch(localNicknameProvider)?.trim().toLowerCase();

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 18,
          bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.78,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                stellarText(context, 'Choose from your chats'),
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _searchController,
                onChanged: (value) => setState(() => _query = value.trim()),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: stellarText(context, 'Search chats'),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _usernameController,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.alternate_email),
                        hintText: stellarText(context, 'Enter a Stellar username'),
                      ),
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _addTypedUsername(context),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: stellarText(context, 'Add username'),
                    onPressed: () => _addTypedUsername(context),
                    icon: const Icon(Icons.person_add_alt_1),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: chats.when(
                  loading: () => const Center(
                    child: CircularProgressIndicator(),
                  ),
                  error: (error, _) => Center(
                    child: Text(
                      stellarText(context, 'Could not load chats'),
                      style: const TextStyle(
                        color: StellarColors.textSecondary,
                      ),
                    ),
                  ),
                  data: (items) {
                    final excluded = widget.excludedNicknames
                        .map((value) => value.trim().toLowerCase())
                        .toSet();
                    final seen = <String>{};
                    final available = items.where((chat) {
                      if (chat.chatType != ChatType.direct) return false;
                      final nickname = chat.peerName?.trim() ?? '';
                      final key = nickname.toLowerCase();
                      if (nickname.isEmpty ||
                          key == ownNickname ||
                          excluded.contains(key) ||
                          !seen.add(key)) {
                        return false;
                      }
                      return _query.isEmpty ||
                          nickname.toLowerCase().contains(_query.toLowerCase()) ||
                          chat.displayName
                              .toLowerCase()
                              .contains(_query.toLowerCase());
                    }).toList(growable: false);

                    if (available.isEmpty) {
                      return Center(
                        child: Text(
                          stellarText(
                            context,
                            _query.isEmpty
                                ? 'No available direct chats'
                                : 'No chats match your search',
                          ),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: StellarColors.textSecondary,
                          ),
                        ),
                      );
                    }

                    return ListView.builder(
                      itemCount: available.length,
                      itemBuilder: (context, index) {
                        final chat = available[index];
                        final nickname = chat.peerName!.trim();
                        final key = nickname.toLowerCase();
                        final isSelected = _selected.contains(key);
                        return CheckboxListTile(
                          value: isSelected,
                          activeColor: StellarColors.accentBlue,
                          title: Text(chat.displayName),
                          subtitle: Text('@$nickname'),
                          onChanged: (value) {
                            setState(() {
                              if (value == true) {
                                _selected.add(key);
                                _selectedNicknames[key] = nickname;
                              } else {
                                _selected.remove(key);
                                _selectedNicknames.remove(key);
                              }
                            });
                          },
                        );
                      },
                    );
                  },
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(stellarText(context, 'Cancel')),
                    ),
                  ),
                  Expanded(
                    child: FilledButton(
                      onPressed: _selected.isEmpty
                          ? null
                          : () {
                              final nicknames = _selected
                                  .map((key) => _selectedNicknames[key] ?? key)
                                  .toList(growable: false);
                              Navigator.of(context).pop(nicknames);
                            },
                      child: Text(
                        "${stellarText(context, 'Add')} (${_selected.length})",
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
