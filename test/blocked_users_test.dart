import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/blocked_users.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';

class _Store extends PlatformKeyStore {
  final entries = <String, Uint8List>{};
  @override
  Future<Uint8List?> readSecret(String key) async => entries[key];
  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    entries[key] = value;
  }
}

void main() {
  test('blocking survives restart, normalizes names and isolates accounts', () async {
    final store = _Store();
    final alice = BlockedUsers(store, 'Alice');
    await alice.change(' BOB ', true);
    await alice.change('bob', true);
    expect(await BlockedUsers(store, 'alice').read(), {'bob'});
    expect(await BlockedUsers(store, 'carol').read(), isEmpty);
    await alice.change('BoB', false);
    expect(await alice.read(), isEmpty);
    await expectLater(alice.change(' Alice ', true), throwsStateError);
    await expectLater(alice.change(' ', true), throwsStateError);
  });
}
