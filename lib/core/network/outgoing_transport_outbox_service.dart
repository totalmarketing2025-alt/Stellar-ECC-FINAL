import 'dart:async';
import 'dart:typed_data';

import '../storage/database.dart';
import 'relay_client.dart';
import '../security/debug_event.dart';

/// Durable recovery worker for outgoing encrypted relay envelopes.
///
/// The outbox contains only opaque, already-encrypted envelope bytes.
/// Plaintext message content is intentionally never stored here.
class OutgoingTransportOutboxService {
  OutgoingTransportOutboxService({
    required this.db,
    required this.relayClient,
    required this.onRelaySent,
    this.onUploadProgress,
    this.onUploadFinished,
  });

  final StellarDatabase db;
  final RelayClient relayClient;

  /// Called after an envelope has definitely been handed to the relay
  /// and the durable outbox has transitioned to relay_sent.
  final Future<void> Function(String messageId) onRelaySent;
  final void Function(String messageId, int receivedBytes, int totalBytes)?
      onUploadProgress;
  final void Function(String messageId)? onUploadFinished;

  Timer? _timer;
  Timer? _retryTimer;
  int? _retryAtSeconds;
  final _direct = _Drain();
  final _uploads = _Drain();
  bool _disposed = false;

  Future<void> start() async {
    if (_disposed) return;

    _timer ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(flush()),
    );

    await flush();
  }

  void scheduleFlush() {
    if (_disposed) return;
    unawaited(flush().catchError((Object error) {
      debugEvent('TRANSPORT_FLUSH_ERROR');
    }));
  }

  Future<void> flush() async {
    await Future.wait([
      _drain(_direct, false),
      _drain(_uploads, true),
    ]);
  }

  Future<void> _drain(_Drain lane, bool uploads) async {
    if (_disposed) return;

    final active = lane.active;
    if (active != null) {
      lane.requested = true;
      await active.future;
      return;
    }

    final completion = Completer<void>();
    lane.active = completion;

    try {
      do {
        lane.requested = false;

        while (!_disposed) {
          final rows = await db.transportOutboxDao.due(
            limit: uploads ? 1 : 10,
            uploads: uploads,
            directLimit: RelayClient.directEnvelopeMaxBytes,
          );

          if (rows.isEmpty) {
            break;
          }

          for (final row in rows) {
            if (_disposed) break;
            await _process(row);
          }
        }
      } while (!_disposed && lane.requested);
    } finally {
      lane.active = null;
      completion.complete();
    }
  }

  Future<void> _process(Map<String, Object?> row) async {
    final transportId = row['transport_id'] as String;
    final envelopeBytes = row['envelope_bytes'] as Uint8List;
    final state = row['state'] as String;

    try {
      final recipient = row['recipient_route'] as String?;
      if (state == 'pending' && recipient != null &&
          db.contactTrust.read(recipient.trim().toLowerCase(), 1)?.changed == true) {
        // Already queued envelopes also wait for an explicit comparison.
        await db.transportOutboxDao.retry(
          transportId: transportId,
          attemptCount: row['attempt_count'] as int,
          nextAttemptAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 10,
          lastError: 'CONTACT_REVIEW',
        );
        _scheduleRetryFlush(10);
        return;
      }
      final transportType =
          row['transport_type'] as String? ?? 'message';

      if (transportType == 'ack' ||
          transportType == 'control' ||
          transportType == 'group_distribution') {
        // These encrypted sidecar envelopes only need to wake the recipient
        // so the app can sync. They must never create a user-visible message
        // notification; only the actual chat-message path below does that.
        await relayClient.sendWithReceipt(
          receiptId: transportId,
          envelopeBytes: envelopeBytes,
          wakeKind: 'receipt',
        );

        await db.transportOutboxDao.markRelaySent(transportId);
        debugEvent('TRANSPORT_OUTBOX_SILENT_RECEIPT_CONFIRMED');
        await onRelaySent(transportId);
        return;
      }

      if (transportType == 'message_receipt') {
        if (state == 'pending') {
          // Both direct and uploaded envelopes use durable receipt acceptance.
          if (relayClient.supportsSendReceipt(envelopeBytes)) {
            await relayClient.sendWithReceipt(
              receiptId: transportId,
              envelopeBytes: envelopeBytes,
            );
          } else {
            await relayClient.sendWithReceipt(
              receiptId: transportId,
              envelopeBytes: envelopeBytes,
              onUploadProgress: (received, total) =>
                  onUploadProgress?.call(
                row['message_id'] as String,
                received,
                total,
              ),
            );
          }

          await db.transportOutboxDao.markRelaySent(transportId);
          debugEvent('TRANSPORT_OUTBOX_MESSAGE_ACCEPTED');
        } else if (state != 'relay_sent') {
          throw StateError('Unknown transport outbox state: $state');
        }

        // For relay_sent rows, recover only the post-send lifecycle.
        await onRelaySent(transportId);
        onUploadFinished?.call(row['message_id'] as String);
        return;
      }

      if (state == 'pending') {
        await relayClient.send(envelopeBytes);

        await db.transportOutboxDao.markRelaySent(transportId);

        debugEvent('TRANSPORT_OUTBOX_RELAY_SENT');

        await onRelaySent(transportId);
      } else if (state == 'relay_sent') {
        // The relay send already succeeded before a possible crash.
        // Recover the post-send lifecycle through ChatRepository.
        debugEvent('TRANSPORT_OUTBOX_RELAY_ALREADY_SENT');

        await onRelaySent(transportId);
      } else {
        throw StateError(
          'Unknown transport outbox state: $state',
        );
      }
    } catch (error) {
      onUploadFinished?.call(row['message_id'] as String);
      final attempt = (row['attempt_count'] as int) + 1;
      final delaySeconds = _retryDelaySeconds(attempt);
      final nextAttemptAt =
          DateTime.now().millisecondsSinceEpoch ~/ 1000 +
              delaySeconds;

      await db.transportOutboxDao.retry(
        transportId: transportId,
        attemptCount: attempt,
        nextAttemptAt: nextAttemptAt,
        lastError: 'TRANSPORT_RETRY',
      );
      _scheduleRetryFlush(delaySeconds);

      debugEvent('TRANSPORT_OUTBOX_RETRY');

    }
  }

  int _retryDelaySeconds(int attempt) {
    const maxDelay = 300;

    var delay = 3;

    for (var i = 1; i < attempt; i++) {
      if (delay >= maxDelay ~/ 2) {
        delay = maxDelay;
        break;
      }

      delay *= 2;
    }

    return delay > maxDelay ? maxDelay : delay;
  }

  void _scheduleRetryFlush(int delaySeconds) {
    if (_disposed || !relayClient.isConnected) return;

    final target = DateTime.now().millisecondsSinceEpoch ~/ 1000 +
        delaySeconds;
    if (_retryTimer?.isActive == true &&
        _retryAtSeconds != null &&
        _retryAtSeconds! <= target) {
      return;
    }

    _retryTimer?.cancel();
    _retryAtSeconds = target;
    _retryTimer = Timer(Duration(seconds: delaySeconds), () {
      _retryTimer = null;
      _retryAtSeconds = null;
      if (!_disposed && relayClient.isConnected) {
        unawaited(flush());
      }
    });
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAtSeconds = null;
  }
}


class _Drain {
  bool requested = false;
  Completer<void>? active;
}
