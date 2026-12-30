import 'dart:async';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'database.dart';
import '../media/media_attachment_service.dart';
import '../security/debug_event.dart';

/// Enforces the "messages disappear after their TTL" guarantee while the
/// app is running (a foreground ticker), and is additionally invoked from
/// a platform-scheduled background task (WorkManager on Android /
/// BGTaskScheduler on iOS — wired up in the native platform channels,
/// see android/app and ios/Runner background task registration) since
/// neither OS guarantees a Dart isolate timer fires while backgrounded.
class ExpirySweeper {
  ExpirySweeper(this._db, {this.interval = const Duration(seconds: 15), MediaAttachmentService? mediaService})
      : _mediaService = mediaService;

  final StellarDatabase _db;
  final Duration interval;
  final MediaAttachmentService? _mediaService;
  Timer? _timer;
  Future<void>? _sweeping;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => sweepOnce());
    final service = _mediaService;
    if (service != null) {
      unawaited(service.recoverUnlinkedFiles().then((_) =>
          MediaAttachmentService.drainCleanup(_db, service)).catchError((Object error) {
        debugEvent('MEDIA_RECONCILE_RETRY');
      }));
    }
    // An opened View Once item is always consumed if the process stopped
    // before its viewer closed. This is a startup-only recovery step.
    unawaited(
      _db.messageDao
          .expireInterruptedViewOnce()
          .then((_) => sweepOnce())
          .catchError((Object error) {
            debugEvent('EXPIRY_SWEEPER_STARTUP_ERROR');
          }),
    );
  }

  void stop() => _timer?.cancel();

  Future<void> sweepOnce() => _sweeping ??= _sweep().whenComplete(() {
    _sweeping = null;
  });

  Future<void> _sweep() async {
    _db.callInvites.sweep();
    // Old media may have an earlier deadline than its message. A single
    // storage failure must not block the rest of this batch.
    final expiredMedia = await _db.mediaBlobDao.expired();
    for (final row in expiredMedia) {
      try {
        final blobId = row['blob_id'] as String;
        await _mediaService?.wipeAttachmentKey(blobId);
        await _shredFile(row['file_path'] as String);
        await _db.mediaBlobDao.delete(blobId);
      } catch (_) {
        debugEvent('EXPIRY_MEDIA_DELETE_RETRY');
      }
    }

    final expiredMessages = await _db.messageDao.expired();
    for (final row in expiredMessages) {
      final messageId = row['message_id'] as String;
      try {
        await _db.messageDao.secureDelete(messageId);
      } on SqliteException {
        // Retry this row on the next sweep without blocking other expirations.
        debugEvent('EXPIRY_MESSAGE_DELETE_RETRY');
      }
    }
    // Also covers earlier crashes and pre-upgrade files whose metadata
    // deadline was later than the parent message's deadline.
    await MediaAttachmentService.drainCleanup(_db, _mediaService);
  }

  /// Overwrite-then-delete for media files, matching the secure-erase
  /// approach used for the message text column (Phase 2 §2B / §2C).
  Future<void> _shredFile(String path) async {
    final file = File(path);
    if (!await file.exists()) return;

    final length = await file.length();
    final garbage = List<int>.generate(length, (i) => (i * 37 + 11) % 256);
    await file.writeAsBytes(garbage, flush: true);
    await file.delete();
  }
}
