import 'package:flutter/material.dart';

import '../../core/security/reputation_service.dart';
import '../../l10n/stellar_translations.dart';

Future<bool> confirmReputationLink(BuildContext context, Uri uri,
    {ReputationService? service}) async {
  if (uri.host.isEmpty || (uri.scheme != 'https' && uri.scheme != 'http')) {
    return false;
  }
  final checks = service ?? ReputationService.instance;
  final verdict = checks.checkLink(uri);
  if (verdict == LinkVerdict.disabled || verdict == LinkVerdict.unlisted) {
    return true;
  }

  final blocked = verdict == LinkVerdict.blocked;
  final message = switch (verdict) {
    LinkVerdict.blocked => 'Vulcan blocked this domain',
    LinkVerdict.review => 'Cyber Lab flagged this domain for review',
    _ => 'This domain could not be checked',
  };
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(stellarText(dialog, message)),
      content: SingleChildScrollView(
          child: Text(uri.host, textDirection: TextDirection.ltr)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog, false),
          child: Text(stellarText(dialog, blocked ? 'CLOSE' : 'Cancel')),
        ),
        if (!blocked)
          TextButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(stellarText(dialog, 'Open anyway')),
          ),
      ],
    ),
  );
  // A refresh may have completed while the confirmation was on screen.
  return !blocked &&
      confirmed == true &&
      checks.checkLink(uri) != LinkVerdict.blocked;
}
