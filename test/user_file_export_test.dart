import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:stellar_ecc/core/security/account_recovery.dart';
import 'package:stellar_ecc/core/storage/user_file_export.dart';

void main() {
  late Directory root;
  final bytes = Uint8List.fromList([0, 255, 12, 94, 0]);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('stellar-export-');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<String?> writeTo(String? path, Uint8List source) => saveWithPicker(
        windows: true,
        bytes: source,
        pick: (data) async {
          expect(data, isNull);
          return path;
        },
      );

  test('Windows writes the selected attachment and replaces all previous bytes',
      () async {
    final destination = File(p.join(root.path, 'Прилог 1.bin'));
    expect(await writeTo(destination.path, bytes), destination.path);
    expect(await destination.readAsBytes(), bytes);
    final smaller = Uint8List.fromList([1, 2]);
    await writeTo(destination.path, smaller);
    expect(await destination.readAsBytes(), smaller);
    expect(await root.list().map((f) => f.path).toList(), [destination.path]);
  });

  test('Windows encrypted recovery export can be restored from disk', () async {
    const phrase = 'river winter meadow mountain lantern';
    final identity = Uint8List.fromList(List<int>.generate(64, (i) => i));
    final backup = await AccountRecoveryService.createBackup(
      nickname: 'alice',
      identityKeyPair: identity,
      registrationId: 42,
      passphrase: phrase,
    );
    final path = p.join(root.path, 'account.stellar');
    expect(await writeTo(path, backup.fileBytes), path);
    final restored = await AccountRecoveryService.openBackup(
      backup: await File(path).readAsBytes(),
      passphrase: phrase,
    );
    expect(restored.nickname, 'alice');
    expect(restored.identityKeyPair, identity);
    expect(restored.recoveryKey, backup.recoveryKey);
  });

  test('cancelled or empty choice never commits a backup', () async {
    expect(await writeTo(null, bytes), isNull);
    expect(await writeTo('', bytes), isNull);
    expect(await root.list().isEmpty, isTrue);
  });

  test('invalid destination fails and keeps the prior file intact', () async {
    final original = File(p.join(root.path, 'old.stellar'));
    await original.writeAsString('old backup');
    await expectLater(writeTo(p.join(original.path, 'copy'), bytes),
        throwsA(isA<FileSystemException>()));
    await expectLater(writeTo(root.path, bytes), throwsA(isA<FileSystemException>()));
    expect(await original.readAsString(), 'old backup');
    expect(await root.list().length, 1);
  });

  test('mobile picker is the only writer for a document URI', () async {
    const uri = 'content://test.documents/42';
    var calls = 0;
    final path = await saveWithPicker(
      windows: false,
      bytes: bytes,
      pick: (payload) async {
        calls++;
        expect(payload, same(bytes));
        return uri;
      },
    );
    expect(path, uri);
    expect(calls, 1);
  });
}
