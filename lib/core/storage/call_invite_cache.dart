import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// The headless engine consumes a Signal message key exactly once. Hand the
/// signed group invite to the foreground in SQLCipher for at most 45 seconds.
/// Never store SDP, ICE or media. The foreground rechecks signature and age.
class CallInviteCache {
  CallInviteCache(this.db);
  final Database db;

  static void migrate(Database db) {
    db.execute('''CREATE TABLE IF NOT EXISTS call_invite_cache(
      token BLOB PRIMARY KEY, sender TEXT NOT NULL, digest BLOB NOT NULL,
      invite TEXT NOT NULL, expires INTEGER NOT NULL)''');
    CallInviteCache(db).sweep();
  }

  void sweep() {
    db.execute('DELETE FROM call_invite_cache WHERE expires <= ?',
        [DateTime.now().millisecondsSinceEpoch]);
  }

  Uint8List _digest(Uint8List frame) =>
      Uint8List.fromList(sha256.convert(frame).bytes);

  String? read(Uint8List token, String sender, Uint8List frame) {
    final rows = db.select(
        'SELECT invite FROM call_invite_cache WHERE token=? AND sender=? AND digest=? AND expires>?',
        [token, sender, _digest(frame), DateTime.now().millisecondsSinceEpoch]);
    return rows.isEmpty ? null : rows.single['invite'] as String;
  }

  void store(Uint8List token, String sender, Uint8List frame, String invite) {
    final now = DateTime.now().millisecondsSinceEpoch;
    sweep();
    db.execute('INSERT OR IGNORE INTO call_invite_cache VALUES(?,?,?,?,?)',
        [token, sender, _digest(frame), invite, now + 45000]);
  }

  void remove(Uint8List token) {
    db.execute('DELETE FROM call_invite_cache WHERE token=?', [token]);
  }
}
