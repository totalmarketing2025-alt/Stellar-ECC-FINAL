// Test-only Windows entry point. The workflow builds this from an isolated
// checkout and never copies its executable into the installer or artifacts.
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:sqlite3/open.dart' as loader;
import 'package:sqlite3/sqlite3.dart';
import 'package:stellar_ecc/core/calls/call_privacy.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';

void _require(bool condition) {
  if (!condition) throw StateError('Windows check failed');
}

Future<void> _testStore() async {
  final key = 'stellar.qa.${DateTime.now().microsecondsSinceEpoch}';
  final random = Random.secure();
  final sample =
      Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
  final store = PlatformKeyStore();
  try {
    await store.writeSecret(key, sample);
    final readBack = await PlatformKeyStore().readSecret(key);
    _require(readBack != null && readBack.length == sample.length);
    for (var i = 0; i < sample.length; i++) {
      _require(readBack![i] == sample[i]);
    }
  } finally {
    await store.deleteSecret(key);
  }
  _require(await store.readSecret(key) == null);
}

void _testSqlCipher(String releaseDll, File database) {
  // Select the exact DLL that ships in the normal bundle. Never allow
  // winsqlite3.dll to satisfy this test on hosts without SQLCipher.
  loader.open.overrideFor(
      loader.OperatingSystem.windows, () => DynamicLibrary.open(releaseDll));
  final random = Random.secure();
  final hexKey = List.generate(
      32, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  const query = 'SELECT value FROM sample';
  final db = sqlite3.open(database.path);
  try {
    final rows = db.select('PRAGMA cipher_version');
    _require(rows.isNotEmpty && rows.first.values.first.toString().isNotEmpty);
    db.execute("PRAGMA key = \"x'$hexKey'\";");
    db.execute('CREATE TABLE sample (value INTEGER)');
    db.execute('INSERT INTO sample VALUES (?)', [57]);
  } finally {
    db.dispose();
  }
  final unkeyed = sqlite3.open(database.path);
  try {
    var rejected = false;
    try {
      unkeyed.select(query);
    } on SqliteException {
      rejected = true;
    }
    _require(rejected);
  } finally {
    unkeyed.dispose();
  }
  final reopened = sqlite3.open(database.path);
  try {
    reopened.execute("PRAGMA key = \"x'$hexKey'\";");
    _require(reopened.select(query).single['value'] == 57);
  } finally {
    reopened.dispose();
    database.deleteSync();
  }
}

RTCSessionDescription _checked(RTCSessionDescription description) {
  final result = CallPrivacy.protectOutgoing({'sdp': description.sdp});
  final sdp = result?['sdp'] as String;
  _require(sdp.contains('m=audio ') && sdp.contains('m=video '));
  _require(sdp.contains('a=fingerprint:') && !sdp.contains('a=candidate:'));
  return RTCSessionDescription(sdp, description.type);
}

Future<void> _testWebRtc() async {
  // A local TCP sink rejects every TURN connection. No external signaling,
  // webcam, microphone, STUN or real TURN credentials are used.
  final sink = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  sink.listen((client) => client.destroy());
  final peers = <RTCPeerConnection>[];
  var candidateSeen = false;
  try {
    final config = CallPrivacy.iceConfiguration([
      {
        'urls': 'turn:127.0.0.1:${sink.port}?transport=tcp',
        'username': 'fixture',
        'credential': 'fixture',
      }
    ], relayOnly: true);
    _require(config['iceTransportPolicy'] == 'relay');
    for (var i = 0; i < 2; i++) {
      final pc = await createPeerConnection(config);
      peers.add(pc);
      pc.onIceCandidate = (candidate) {
        if (candidate.candidate?.isNotEmpty == true) candidateSeen = true;
      };
    }
    final caller = peers.first;
    final callee = peers.last;
    for (final kind in [
      RTCRtpMediaType.RTCRtpMediaTypeAudio,
      RTCRtpMediaType.RTCRtpMediaTypeVideo,
    ]) {
      await caller.addTransceiver(
          kind: kind,
          init:
              RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly));
    }
    final offer = await caller.createOffer();
    await caller.setLocalDescription(offer);
    await callee.setRemoteDescription(_checked(offer));
    final answer = await callee.createAnswer();
    await callee.setLocalDescription(answer);
    await caller.setRemoteDescription(_checked(answer));

    // Wait for the native ICE stack. An unavailable relay must never cause
    // this Windows build to advertise a local candidate.
    const done = RTCIceGatheringState.RTCIceGatheringStateComplete;
    for (final pc in peers) {
      while (await pc.getIceGatheringState() != done) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      _checked((await pc.getLocalDescription())!);
    }
    _require(!candidateSeen);
  } finally {
    await sink.close();
    for (final pc in peers) {
      await pc.close();
      await pc.dispose();
    }
  }
}

Future<void> main() async {
  final env = Platform.environment;
  if (!Platform.isWindows ||
      env['GITHUB_ACTIONS'] != 'true' ||
      env['RUNNER_ENVIRONMENT'] != 'github-hosted' ||
      env['STELLAR_QA_RESULT'] == null ||
      env['STELLAR_QA_SQLCIPHER'] == null) {
    exit(2);
  }
  final status = File(env['STELLAR_QA_RESULT']!);
  // Write only fixed stage labels. No native errors, SDP or credentials.
  try {
    WidgetsFlutterBinding.ensureInitialized();
    runApp(const SizedBox.shrink());
    status.writeAsStringSync('sqlcipher');
    _testSqlCipher(env['STELLAR_QA_SQLCIPHER']!,
        File.fromUri(status.parent.uri.resolve('fixture.db')));
    status.writeAsStringSync('secure-storage');
    await _testStore().timeout(const Duration(seconds: 15));
    status.writeAsStringSync('private-webrtc');
    await _testWebRtc().timeout(const Duration(seconds: 45));
    status.writeAsStringSync('passed', flush: true);
    exit(0);
  } catch (_) {
    exit(1);
  }
}
