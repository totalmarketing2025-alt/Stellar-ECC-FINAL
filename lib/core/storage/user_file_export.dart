import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// Returns null on cancellation and propagates storage failures to the UI.
/// In file_picker 8.3.7 Windows selects a destination only. Android and iOS
/// write the supplied bytes themselves, including for document-provider URIs.
Future<String?> saveUserFile({
  required String dialogTitle,
  required String fileName,
  required Uint8List bytes,
}) =>
    saveWithPicker(
      windows: Platform.isWindows,
      bytes: bytes,
      pick: (data) => FilePicker.platform.saveFile(
        dialogTitle: dialogTitle,
        fileName: fileName,
        bytes: data,
      ),
    );

@visibleForTesting
Future<String?> saveWithPicker({
  required bool windows,
  required Uint8List bytes,
  required Future<String?> Function(Uint8List?) pick,
}) async {
  final path = await pick(windows ? null : bytes);
  if (!windows || path == null) return path;
  if (path.trim().isEmpty) return null;

  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type != FileSystemEntityType.file && type != FileSystemEntityType.notFound) {
    throw FileSystemException('Expected a regular file destination');
  }

  // Write beside the chosen destination. A failed or partial write must
  // leave any previous recovery backup intact. The native dialog confirms
  // overwrites, then rename commits the flushed file on the same volume.
  final folder = await File(path).parent.createTemp('.stellar-');
  final staged = File(p.join(folder.path, 'export.tmp'));
  try {
    await staged.writeAsBytes(bytes, flush: true);
    if (await staged.length() != bytes.length) {
      throw FileSystemException('Incomplete file export');
    }
    await staged.rename(path);
    return path;
  } finally {
    // Only remove our own temporary file and its empty directory.
    try {
      if (await staged.exists()) await staged.delete();
      await folder.delete();
    } on FileSystemException {
      // Preserve the original write error or successful commit.
    }
  }
}
