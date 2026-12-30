import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../storage/database.dart';
import '../security/debug_event.dart';
import '../security/platform_key_store.dart';
import 'package:cryptography/cryptography.dart' as crypto;

/// Handles attachment lifecycle: encrypt-on-write, decrypt-on-read, and
/// participates in the same TTL/secure-erase model as text messages
/// (Phase 2 §2B, ExpirySweeper._shredFile). Each media file gets its own
/// random AES-256-GCM key wrapped by the platform Keystore/Secure Enclave,
/// rather than reusing the DB's master key — limits blast radius if a
/// single wrapped key were ever compromised.
class MediaAttachmentService {
  MediaAttachmentService({required this.db, required this.keyStore});

  final StellarDatabase db;
  final PlatformKeyStore keyStore;
  final _uuid = const Uuid();
  final _aesGcm = crypto.AesGcm.with256bits();

  Future<String> storeAttachment({
    required Uint8List rawBytes,
    required String messageId,
    required String mimeType,
    required int ttlSeconds,
  }) async {
    final blobId = _uuid.v4();
    final dir = await getApplicationSupportDirectory();
    final mediaDir = Directory(p.join(dir.path, 'media'));
    if (!await mediaDir.exists()) await mediaDir.create(recursive: true);

    final filePath = p.join(mediaDir.path, '$blobId.enc');

    var keyStored = false;
    var fileCreated = false;

    try {
      final secretKey = crypto.SecretKey(_randomBytes(32));
      final secretKeyBytes = await secretKey.extractBytes();
      // Mark the resource as rollback-owned before the async write.
      // A storage implementation may persist the key and still throw.
      keyStored = true;
      await keyStore.writeSecret(
        'media_key_$blobId',
        Uint8List.fromList(secretKeyBytes),
      );

      final nonce = _randomBytes(12);
      final secretBox = await _aesGcm.encrypt(
        rawBytes,
        secretKey: secretKey,
        nonce: nonce,
      );

      final file = File(filePath);
      // Mark the path as rollback-owned before the async write.
      // This also cleans up a partial file if writeAsBytes throws.
      fileCreated = true;
      final cipherText = secretBox.cipherText;
      final macBytes = secretBox.mac.bytes;
      final sink = file.openWrite();
      try {
        sink.add(nonce);
        sink.add(cipherText);
        sink.add(macBytes);
        await sink.flush();
      } finally {
        await sink.close();
      }

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await db.mediaBlobDao.insert(
        blobId: blobId,
        messageId: messageId,
        mimeType: mimeType,
        filePath: filePath,
        expiresAt: ttlSeconds <= 0 ? 253402300799 : now + ttlSeconds,
      );

      return blobId;
    } catch (_) {
      if (fileCreated) {
        try {
          await File(filePath).delete();
        } catch (_) {}
      }

      if (keyStored) {
        try {
          await wipeAttachmentKey(blobId);
        } catch (_) {}
      }

      rethrow;
    }
  }

  Future<Uint8List> loadAttachment(String blobId, String filePath) async {
    try {
      final keyBytes = await keyStore.readSecret('media_key_$blobId');
      if (keyBytes == null) {
        throw StateError('Attachment unavailable');
      }

      if (keyBytes.length != 32) {
        throw StateError('Attachment unavailable');
      }

      final file = File(filePath);
      if (!await file.exists()) {
        throw StateError('Attachment unavailable');
      }

      final fileBytes = await file.readAsBytes();

      // nonce (12) + MAC (16) + ciphertext (at least 0)
      if (fileBytes.length < 28) {
        throw StateError('Attachment unavailable');
      }

      final secretKey = crypto.SecretKey(keyBytes);

      final nonce = Uint8List.sublistView(fileBytes, 0, 12);
      final mac = Uint8List.sublistView(fileBytes, fileBytes.length - 16);
      final cipherText = Uint8List.sublistView(fileBytes, 12, fileBytes.length - 16);

      final secretBox = crypto.SecretBox(
        cipherText,
        nonce: nonce,
        mac: crypto.Mac(mac),
      );

      final decrypted = await _aesGcm.decrypt(
        secretBox,
        secretKey: secretKey,
      );

      return Uint8List.fromList(decrypted);
    } catch (e) {
      if (e is StateError) {
        rethrow;
      }

      // Normalize file and AES-GCM failures to a safe UI-facing error.
      throw StateError('Attachment unavailable');
    }
  }

  /// Reconcile files left by versions that dropped their metadata on a
  /// cascade. Only consider our private v4 UUID filenames. Leave a grace
  /// period for uploads being written by the app or a background isolate.
  Future<void> recoverUnlinkedFiles() async {
    final dir = await getApplicationSupportDirectory();
    await queueOldMedia(db, Directory(p.join(dir.path, 'media')));
  }

  static Future<void> queueOldMedia(StellarDatabase db, Directory folder) async {
    if (await FileSystemEntity.type(folder.path, followLinks: false)
        != FileSystemEntityType.directory) return;
    final before = DateTime.now().subtract(const Duration(hours: 1));
    final ownFile = RegExp(
      r'^([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})\.enc$',
    );
    await for (final entry in folder.list(followLinks: false)) {
      if (entry is! File) continue;
      final match = ownFile.firstMatch(p.basename(entry.path));
      if (match == null) continue;
      final id = match.group(1)!;
      if (await db.mediaBlobDao.byId(id) != null) continue;
      final stat = await entry.stat();
      if (stat.type == FileSystemEntityType.file && stat.modified.isBefore(before)) {
        db.mediaBlobDao.enqueueIfUnreferenced(id, entry.path);
      }
    }
  }

  /// A deleted message has already committed its cleanup row. File and
  /// key deletion are idempotent, so a process stop between them is safe.
  static Future<void> drainCleanup(
    StellarDatabase db,
    MediaAttachmentService? service, {
    String? messageId,
  }) async {
    for (final row in db.mediaBlobDao.pendingCleanup(messageId: messageId)) {
      try {
        final blobId = row['blob_id'] as String;
        final file = File(row['file_path'] as String);
        if (service != null) await service.wipeAttachmentKey(blobId);
        if (await file.exists()) await file.delete();
        // Production always has a service. Never forget a pending key wipe
        // if a caller without access to secure storage removed just the file.
        if (service != null) db.mediaBlobDao.finishCleanup(blobId);
      } catch (_) {
        debugEvent('MEDIA_CLEANUP_RETRY');
      }
    }
  }

  /// Called by ExpirySweeper alongside file shredding, to also remove the
  /// now-orphaned per-attachment key from secure storage.
  Future<void> wipeAttachmentKey(String blobId) => keyStore.deleteSecret('media_key_$blobId');

  Uint8List _randomBytes(int length) {
    final rand = Random.secure();
    return Uint8List.fromList(List.generate(length, (_) => rand.nextInt(256)));
  }
}
