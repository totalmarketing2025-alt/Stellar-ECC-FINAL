import 'package:flutter/material.dart';

import '../../core/theme/stellar_theme.dart';
import '../../l10n/stellar_translations.dart';
import '../../l10n/app_localizations.dart';
import '../../domain/models/call_event.dart';
import '../../domain/models/message.dart';

/// One timeline card for all encrypted history events belonging to a call.
class CallEventCard extends StatelessWidget {
  const CallEventCard({
    super.key,
    required this.events,
    required this.localNickname,
  });

  final List<Message> events;
  final String localNickname;

  static int _outcomeRank(String? outcome) {
    switch (outcome) {
      case 'completed':
        return 5;
      case 'declined':
      case 'busy':
        return 4;
      case 'no_answer':
        return 3;
      case 'cancelled':
        return 2;
      case 'failed':
        return 1;
      default:
        return 0;
    }
  }

  static String _durationLabel(int seconds) {
    final minutes = seconds ~/ 60;
    final remaining = seconds % 60;
    if (minutes == 0) return '${remaining}s';
    if (remaining == 0) return '${minutes}m';
    return '${minutes}m ${remaining}s';
  }

  static String _timeLabel(DateTime value) {
    final hour = value.hour % 12 == 0 ? 12 : value.hour % 12;
    final minute = value.minute.toString().padLeft(2, '0');
    return '$hour:$minute ${value.hour >= 12 ? 'PM' : 'AM'}';
  }

  @override
  Widget build(BuildContext context) {
    Message? startedMessage;
    CallEventPayload? started;
    Message? answeredMessage;
    CallEventPayload? answered;
    CallEventPayload? terminal;
    Message? fallbackMessage;
    CallEventPayload? fallbackEvent;
    final declinedParticipants = <String>{};
    final failedParticipants = <String>{};

    for (final message in events) {
      final event = CallEventPayload.tryParse(message.bodyPlaintext);
      if (event == null) continue;
      if (event.groupCall && fallbackEvent == null) {
        fallbackEvent = event;
        fallbackMessage = message;
      }

      if (event.phase == 'started') {
        if (startedMessage == null ||
            message.sentAt.isBefore(startedMessage.sentAt)) {
          startedMessage = message;
          started = event;
        }
      } else if (event.phase == 'answered') {
        if (answeredMessage == null ||
            message.sentAt.isBefore(answeredMessage.sentAt)) {
          answeredMessage = message;
          answered = event;
        }
      } else if (event.groupCall &&
          event.phase == 'ended' &&
          event.outcome == 'declined' &&
          event.remoteNickname != null) {
        declinedParticipants.add(event.remoteNickname!);
      } else if (event.groupCall &&
          event.phase == 'ended' &&
          event.outcome == 'failed' &&
          event.remoteNickname != null) {
        failedParticipants.add(event.remoteNickname!);
      } else if (terminal == null ||
          _outcomeRank(event.outcome) > _outcomeRank(terminal.outcome) ||
          (_outcomeRank(event.outcome) == _outcomeRank(terminal.outcome) &&
              (event.durationSeconds ?? 0) >
                  (terminal.durationSeconds ?? 0))) {
        terminal = event;
      }
    }

    final event = started ?? answered ?? terminal ?? fallbackEvent;
    if (event == null) return const SizedBox.shrink();

    final directionMessage =
        startedMessage ?? answeredMessage ?? fallbackMessage;
    final outgoing = directionMessage != null &&
        directionMessage.senderId.toLowerCase() ==
            localNickname.toLowerCase();

    final video = event.kind == 'video';
    final l10n = AppLocalizations.of(context);
    final title = event.groupCall
        ? (outgoing
            ? (video
                ? l10n.groupOutgoingVideoCall
                : l10n.groupOutgoingVoiceCall)
            : (video
                ? l10n.groupIncomingVideoCall
                : l10n.groupIncomingVoiceCall))
        : stellarText(
            context,
            '${outgoing ? 'Outgoing' : 'Incoming'} ${video ? 'video' : 'voice'} call',
          );

    String subtitle;
    switch (terminal?.outcome) {
      case 'completed':
        final duration = terminal?.durationSeconds;
        subtitle = duration == null
            ? stellarText(context, 'Completed')
            : '${stellarText(context, 'Completed')} · ${_durationLabel(duration)}';
        break;
      case 'declined':
        subtitle = stellarText(context, 'Declined');
        break;
      case 'busy':
        subtitle = stellarText(context, 'Busy');
        break;
      case 'no_answer':
        subtitle = stellarText(context, 'No answer');
        break;
      case 'cancelled':
        subtitle = stellarText(context, 'Cancelled');
        break;
      case 'failed':
        subtitle = stellarText(context, 'Failed');
        break;
      default:
        if (declinedParticipants.isNotEmpty) {
          subtitle = '${stellarText(context, 'Declined')}: '
              '${declinedParticipants.join(', ')}';
        } else if (failedParticipants.isNotEmpty) {
          subtitle = '${stellarText(context, 'Failed')}: '
              '${failedParticipants.join(', ')}';
        } else {
          subtitle = answered != null
              ? stellarText(context, 'Answered')
              : stellarText(context, outgoing ? 'Calling…' : 'Incoming call');
        }
    }

    final timestamp = startedMessage?.sentAt ?? answeredMessage?.sentAt ??
        events.map((m) => m.sentAt).reduce(
              (a, b) => a.isBefore(b) ? a : b,
            );

    final iconColor = terminal?.outcome == 'failed'
        ? StellarColors.danger
        : terminal?.outcome == 'completed'
            ? StellarColors.success
            : StellarColors.accentBlue;

    return Align(
      alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width > 760
              ? 560
              : MediaQuery.of(context).size.width * 0.82,
        ),
        margin: const EdgeInsets.symmetric(vertical: 5),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: StellarColors.bgSurface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: iconColor.withOpacity(0.55),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: iconColor.withOpacity(0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(
                video ? Icons.videocam_outlined : Icons.call_outlined,
                color: iconColor,
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: 13,
                      color: StellarColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _timeLabel(timestamp),
                    style: const TextStyle(
                      fontSize: 10,
                      color: StellarColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
