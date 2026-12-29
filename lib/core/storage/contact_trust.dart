import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:sqlite3/sqlite3.dart';

/// Snapshot displayed to one user. A candidate key is not trusted until the
/// user compares it with the other participant through an independent channel.
class ContactTrustSnapshot {
  const ContactTrustSnapshot(this.name, this.deviceId, this.pinned,
      this.candidate, this.verifiedLocal);

  final String name;
  final int deviceId;
  final Uint8List pinned;
  final Uint8List? candidate;
  final Uint8List? verifiedLocal;

  Uint8List get displayed => candidate ?? pinned;
  bool get changed => candidate != null;
  bool verifiedFor(Uint8List local) =>
      !changed && listEquals(verifiedLocal, local);
}

/// The existing SQLCipher identity pin remains the source of truth.
/// Verified status is scoped to the local key, peer, device and exact pin.
class ContactTrust {
  ContactTrust(this._db);
  final Database _db;

  /// Local connection only. Re-read the selected contact after the write.
  Stream<void> get changes => _db.updates
      .where((e) =>
          e.tableName == 'trusted_identity' || e.tableName == 'contact_trust')
      .map((_) {});

  static void migrate(Database db) {
    db.execute('''CREATE TABLE IF NOT EXISTS contact_trust (
      name TEXT NOT NULL, device_id INTEGER NOT NULL,
      verified_local BLOB, verified_peer BLOB, candidate BLOB,
      PRIMARY KEY(name,device_id),
      FOREIGN KEY(name,device_id) REFERENCES trusted_identity(name,device_id)
        ON DELETE CASCADE
    )''');
  }

  ContactTrustSnapshot? read(String name, int deviceId) {
    final rows = _db.select('''
      SELECT t.key_bytes, c.candidate,
        CASE WHEN c.verified_peer=t.key_bytes THEN c.verified_local END AS verified
      FROM trusted_identity t LEFT JOIN contact_trust c USING(name,device_id)
      WHERE t.name=? AND t.device_id=?''', [name, deviceId]);
    if (rows.isEmpty) return null;
    final row = rows.single;
    return ContactTrustSnapshot(name, deviceId, row['key_bytes'] as Uint8List,
        row['candidate'] as Uint8List?, row['verified'] as Uint8List?);
  }

  ContactTrustSnapshot forSending(String name, int deviceId) {
    final state = read(name.trim().toLowerCase(), deviceId);
    if (state == null || state.changed) {
      throw StateError('A current contact key is required');
    }
    return state;
  }

  /// A mismatch never replaces a pin. While unresolved, even an old
  /// still-functional session cannot send. Keep receiving matching content.
  bool allows(String name, int deviceId, Uint8List key,
      {required bool sending}) {
    final state = read(name, deviceId);
    if (state == null) return true;
    if (listEquals(state.pinned, key)) return !sending || !state.changed;
    _db.execute('''
      INSERT INTO contact_trust(name,device_id,candidate)
      SELECT name,device_id,? FROM trusted_identity
      WHERE name=? AND device_id=? AND key_bytes=?
      ON CONFLICT(name,device_id) DO UPDATE SET candidate=excluded.candidate,
        verified_local=NULL, verified_peer=NULL
      ''', [key, name, deviceId, state.pinned]);
    return false;
  }

  // Only called after validating the signed prekey and directory address.
  // If the directory still has the old key, keep the hold and offer that
  // key for explicit comparison. No automatic clearance of an alert.
  void recordDirectoryKey(String name, int deviceId, Uint8List key) {
    pin(name, deviceId, key);
    _db.execute(
        'UPDATE contact_trust SET candidate=? WHERE name=? AND device_id=? AND candidate IS NOT NULL',
        [key, name, deviceId]);
  }

  /// Atomic first use across foreground and background engines.
  bool pin(String name, int deviceId, Uint8List key) {
    _db.execute(
        'INSERT OR IGNORE INTO trusted_identity(name,device_id,key_bytes) '
        'VALUES(?,?,?)',
        [name, deviceId, key]);
    return allows(name, deviceId, key, sending: false);
  }

  /// Reject a stale confirmation if a new candidate arrived while the user
  /// was comparing the screen or scanning a QR code.
  bool confirm(ContactTrustSnapshot shown, Uint8List local) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final current = read(shown.name, shown.deviceId);
      if (current == null ||
          !listEquals(current.pinned, shown.pinned) ||
          !listEquals(current.candidate, shown.candidate)) {
        _db.execute('ROLLBACK');
        return false;
      }
      final address = [shown.name, shown.deviceId];
      if (!listEquals(shown.pinned, shown.displayed)) {
        _db.execute(
            'DELETE FROM session WHERE name=? AND device_id=?', address);
        _db.execute(
            'UPDATE trusted_identity SET key_bytes=? WHERE name=? AND device_id=?',
            [shown.displayed, ...address]);
      }
      _db.execute('''INSERT OR REPLACE INTO contact_trust
        (name,device_id,verified_local,verified_peer,candidate) VALUES(?,?,?,?,NULL)''',
          [...address, local, shown.displayed]);
      _db.execute('COMMIT');
      return true;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }
}
