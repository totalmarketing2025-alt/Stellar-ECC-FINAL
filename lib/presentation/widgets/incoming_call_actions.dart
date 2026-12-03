import 'package:flutter/material.dart';

import '../../core/theme/stellar_theme.dart';
import '../../l10n/app_localizations.dart';

/// Shared incoming-call buttons for both voice and video call screens.
class IncomingCallActions extends StatelessWidget {
  const IncomingCallActions({
    super.key,
    required this.onAnswer,
    required this.onDecline,
  });

  final VoidCallback onAnswer;
  final VoidCallback onDecline;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    const pillShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(32)),
    );

    ButtonStyle buttonStyle(Color color) => FilledButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          minimumSize: const Size.fromHeight(56),
          shape: pillShape,
          textStyle: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          Expanded(
            child: SizedBox(
              height: 56,
              child: FilledButton.icon(
                style: buttonStyle(StellarColors.success),
                onPressed: onAnswer,
                icon: const Icon(Icons.call, size: 20),
                label: Text(l10n.answer, maxLines: 1, softWrap: false),
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: SizedBox(
              height: 56,
              child: FilledButton.icon(
                style: buttonStyle(StellarColors.danger),
                onPressed: onDecline,
                icon: const Icon(Icons.call_end, size: 20),
                label: Text(l10n.decline, maxLines: 1, softWrap: false),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
