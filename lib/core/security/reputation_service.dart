import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'reputation_feed.dart';
import 'reputation_transport.dart';

enum LinkVerdict { disabled, unlisted, unavailable, review, blocked }

class BlockedAttachment implements Exception {
  const BlockedAttachment();
}

Future<ReputationSnapshot> _verify(
        ReputationFeed feed, Uint8List data, int now, bool cache) =>
    Isolate.run(
        () => ReputationSnapshot.verify(feed, data, now, fromCache: cache));

String _digest(Uint8List bytes) => sha256.convert(bytes).toString();

class ReputationService extends ChangeNotifier {
  ReputationService({
    Future<Directory> Function()? supportDirectory,
    Future<Uint8List> Function(ReputationFeed)? download,
    int Function()? clock,
  })  : _support = supportDirectory ?? getApplicationSupportDirectory,
        _fetch = download ?? downloadReputationFeed,
        _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final instance = ReputationService();
  final Future<Directory> Function() _support;
  final Future<Uint8List> Function(ReputationFeed) _fetch;
  final int Function() _clock;
  final _snapshots = <ReputationFeed, ReputationSnapshot>{};
  final _failed = <ReputationFeed>{};
  Directory? _cache;
  int? _lastAttempt;
  Future<void> _digestQueue = Future.value();
  int _generation = 0;
  bool _enabled = false;
  bool _refreshing = false;
  bool _changing = false;
  bool _initialized = false;
  bool _resetting = false;
  bool get enabled => _enabled;
  bool get refreshing => _refreshing;
  bool get ready => _initialized && _cache != null;
  bool get changing => _changing || _resetting;
  bool failed(ReputationFeed feed) => _failed.contains(feed);
  bool expired(ReputationFeed feed) =>
      _snapshots.containsKey(feed) && active(feed) == null;
  ReputationSnapshot? active(ReputationFeed feed) {
    final current = _snapshots[feed];
    return _enabled && current != null && current.active(_clock())
        ? current
        : null;
  }

  File get _optIn => File('${_cache!.path}/enabled');
  File _file(ReputationFeed feed) => File('${_cache!.path}/${feed.file}');

  // Restore verified public lists locally before displaying conversations.
  // The first request is scheduled by the foreground app, never a message.
  Future<void> initialize() async {
    if (_initialized) return;
    final generation = _generation;
    try {
      _cache = Directory('${(await _support()).path}/reputation-v1');
      final optedIn = await _optIn.exists();
      if (generation != _generation) return;
      _enabled = optedIn;
      if (_enabled) await _restore();
    } catch (_) {
      _enabled = false;
      _cache = null;
    } finally {
      _initialized = true;
      notifyListeners();
    }
  }

  Future<void> _restore() async {
    final generation = _generation;
    await Future.wait(ReputationFeed.values.map((feed) async {
      try {
        final file = _file(feed);
        if (!await file.exists()) return;
        if (await file.length() > maxEnvelopeBytes) {
          throw const FormatException('Oversized cache');
        }
        final snapshot =
            await _verify(feed, await file.readAsBytes(), _clock(), true);
        if (generation == _generation &&
            _enabled &&
            snapshot.mayReplace(_snapshots[feed])) {
          _snapshots[feed] = snapshot;
        }
      } catch (_) {
        if (generation == _generation) _failed.add(feed);
      }
    }));
  }

  Future<void> setEnabled(bool value) async {
    if (!ready || changing || _enabled == value) return;
    final generation = _generation;
    _changing = true;
    notifyListeners();
    try {
      if (value) {
        await _cache!.create(recursive: true);
        if (generation != _generation) return;
        await _optIn.writeAsString('1', flush: true);
        if (generation != _generation) {
          if (await _optIn.exists()) await _optIn.delete();
          return;
        }
        _enabled = true;
        await _restore();
      } else {
        if (await _optIn.exists()) await _optIn.delete();
        stop();
      }
    } finally {
      _changing = false;
      notifyListeners();
    }
    if (_enabled) await refresh();
  }

  // A reset must also remove consent on disk, even if initialization failed.
  Future<void> clearForIdentityReset() async {
    _resetting = true;
    stop();
    try {
      final cache =
          _cache ?? Directory('${(await _support()).path}/reputation-v1');
      if (await cache.exists()) await cache.delete(recursive: true);
    } finally {
      _resetting = false;
      notifyListeners();
    }
  }

  void stop() {
    _generation++;
    _enabled = false;
    _refreshing = false;
    _lastAttempt = null;
    _failed.clear();
    _snapshots.clear();
    notifyListeners();
  }

  Future<void> refresh({bool scheduled = false}) async {
    if (!_enabled || _refreshing || _changing) return;
    final now = _clock();
    final last = _lastAttempt;
    if (scheduled && last != null && now >= last && now - last < 900000) return;
    _lastAttempt = now;
    final generation = _generation;
    _refreshing = true;
    notifyListeners();
    try {
      await Future.wait(ReputationFeed.values.map((feed) async {
        final file = _file(feed);
        final temp = File('${file.path}.$generation.tmp');
        try {
          final data = await _fetch(feed);
          if (generation != _generation) return;
          final snapshot = await _verify(feed, data, _clock(), false);
          if (generation != _generation) return;
          final previous = _snapshots[feed];
          if (!snapshot.mayReplace(previous)) {
            throw const FormatException('Outdated feed');
          }
          if (previous?.digest != snapshot.digest) {
            await temp.writeAsBytes(data, flush: true);
            if (generation != _generation) return;
            await temp.rename(file.path);
          }
          if (generation != _generation) return;
          _snapshots[feed] = snapshot;
          _failed.remove(feed);
        } catch (_) {
          // One unavailable feed must not evict either verified snapshot.
          if (generation == _generation) _failed.add(feed);
        } finally {
          try {
            if (await temp.exists()) await temp.delete();
          } on FileSystemException {
            // A local wipe can remove the directory concurrently.
          }
        }
      }));
    } finally {
      if (generation == _generation) {
        _refreshing = false;
        notifyListeners();
      }
    }
  }

  LinkVerdict checkLink(Uri uri) {
    if (!enabled) return LinkVerdict.disabled;
    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    final baseline = active(ReputationFeed.vulcan);
    if (baseline?.domains.contains(host) == true) return LinkVerdict.blocked;
    if (active(ReputationFeed.advisory)?.domains.contains(host) == true) {
      return LinkVerdict.review;
    }
    if (baseline == null ||
        !validReputationHost(host) ||
        uri.userInfo.isNotEmpty) {
      return LinkVerdict.unavailable;
    }
    return LinkVerdict.unlisted;
  }

  Future<void> checkAttachment(Uint8List bytes) async {
    final current = active(ReputationFeed.vulcan);
    if (current == null || current.hashes.isEmpty) return;
    final generation = _generation;
    final String hash;
    if (bytes.length < 65536) {
      hash = _digest(bytes);
    } else {
      // A screen full of large previews should not spawn an isolate per file at once.
      final previous = _digestQueue;
      final done = Completer<void>();
      _digestQueue = done.future;
      try {
        await previous;
        if (generation != _generation) return;
        hash = await compute(_digest, bytes);
      } finally {
        done.complete();
      }
    }
    if (generation == _generation &&
        active(ReputationFeed.vulcan)?.hashes.contains(hash) == true) {
      throw const BlockedAttachment();
    }
  }
}
