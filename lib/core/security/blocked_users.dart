import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'platform_key_store.dart';

String peerKey(String value) => value.trim().toLowerCase();

/// Account-local, encrypted. Only the active account's caller hashes are
/// mirrored on Android, so FCM can suppress ringing before Flutter starts.
class BlockedUsers {
  BlockedUsers(this._store, String nickname) : owner = peerKey(nickname);

  final PlatformKeyStore _store;
  final String owner;
  String get _key => 'stellar.blocked.v1.$owner';
  bool _saving = false;

  Future<Set<String>> read() async {
    if (owner.isEmpty) return const {};
    final bytes = await _store.readSecret(_key);
    if (bytes == null) return const {};
    return Set.unmodifiable((jsonDecode(utf8.decode(bytes)) as List)
        .cast<String>().map(peerKey).where((e) => e.isNotEmpty && e != owner));
  }

  static Future<void> syncCalls(Iterable<String> peers) async {
    if (!Platform.isAndroid) return;
    await const MethodChannel('stellar/blocked_calls')
        .invokeMethod<void>('replace', peers.toList());
  }

  Future<void> change(String name, bool block) async {
    final peer = peerKey(name);
    if (owner.isEmpty || peer.isEmpty || owner == peer || _saving) {
      throw StateError('Invalid block request');
    }
    _saving = true;
    try {
      final before = await read();
      final next = {...before};
      if (block) {
        next.add(peer);
      } else {
        next.remove(peer);
      }
      await syncCalls(next);
      try {
        await _store.writeSecret(_key, Uint8List.fromList(utf8.encode(jsonEncode(next.toList()))));
      } catch (_) {
        await syncCalls(before);
        rethrow;
      }
    } finally {
      _saving = false;
    }
  }
}
