import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/security/reputation_feed.dart';
import '../../core/security/reputation_service.dart';
import '../../l10n/stellar_translations.dart';

class ReputationSettings extends StatefulWidget {
  const ReputationSettings({super.key, this.service});
  final ReputationService? service;

  @override
  State<ReputationSettings> createState() => _ReputationSettingsState();
}

class _ReputationSettingsState extends State<ReputationSettings> {
  Timer? _timer;
  ReputationService get _checks => widget.service ?? ReputationService.instance;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_checks.enabled && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _toggle(bool value) async {
    try {
      await _checks.setEnabled(value);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarFriendlyError(context))),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _checks,
        builder: (context, _) {
          String tr(String text) => stellarText(context, text);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SwitchListTile(
                title: Text(tr('Local link and attachment checks')),
                subtitle: Text(tr(
                    'Download signed lists from Vulcan and I-WORKS Cyber Lab. Links, files and their hashes stay on this device during checks.')),
                value: _checks.enabled,
                onChanged: !_checks.ready || _checks.changing ? null : _toggle,
              ),
              if (!_checks.ready)
                ListTile(title: Text(tr('Local storage unavailable'))),
              if (_checks.enabled) ...[
                for (final feed in ReputationFeed.values)
                  _status(context, feed),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                      tr('Only exact matches are detected. Without a current Vulcan list, files open unchecked.'),
                      style: Theme.of(context).textTheme.bodySmall),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: _checks.refreshing || _checks.changing
                        ? null
                        : () => _checks.refresh(),
                    icon: _checks.refreshing
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh),
                    label: Text(tr('Refresh')),
                  ),
                ),
              ],
            ],
          );
        },
      );

  Widget _status(BuildContext context, ReputationFeed feed) {
    String tr(String text) => stellarText(context, text);
    final data = _checks.active(feed);
    final baseline = feed == ReputationFeed.vulcan;
    final failed = _checks.failed(feed);
    final info = <String>[
      if (data == null)
        tr(_checks.expired(feed) ? 'List expired' : 'No current list')
      else ...[
        '${tr('Domains')} · ${data.domains.length}'
            '${baseline ? '   SHA-256 · ${data.hashes.length}' : ''}',
        '${tr('Valid until')} ${DateTime.fromMillisecondsSinceEpoch(data.expires).toString().substring(0, 16)}',
      ],
      if (failed) tr('Update failed'),
    ];
    return ListTile(
      leading: Icon(data == null || failed
          ? Icons.info_outline
          : Icons.verified_outlined),
      title: Text(baseline ? 'Vulcan' : 'I-WORKS Cyber Lab'),
      subtitle: Text(info.join('\n')),
    );
  }
}
