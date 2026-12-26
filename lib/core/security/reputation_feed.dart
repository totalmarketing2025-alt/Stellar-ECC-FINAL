import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart' as pc;

enum ReputationFeed {
  vulcan('reputation.json'),
  advisory('core-advisory.json');

  const ReputationFeed(this.file);
  final String file;
  Uri get endpoint => Uri.https(
      'vulcan-reputation.totalmarketing2025.workers.dev', '/v1/$file');
}

// Public key from Vulcan-Antivirus-Android/infra/reputation/src/worker.mjs.
// No key, certificate or trust settings are accepted from the network.
final _publisher = pc.RSAPublicKey(
  BigInt.parse(
    'b3785492578813b1e7fb6fddc34f0158c503dcde96564f930261d8647a87b6b6'
    '39bd8d2448ee373d5e7643c12950b5cd719bed1e36c5e587278462fe4486b42f'
    'c60c396ee3e9ff956a55c229c167ace9bc83c09b75ddbc2dc95870ebe939b57f'
    'ee5ee6cb13121df7a0bd21b4386b2113b2a2c2b9c1841463f48bf711d700747a'
    'cc0475296c0957cea8eaa15222791fdf78468958ff1020ad1651d29e1ebcc95b'
    'bd7da03db9b43db8ab8bb876703aaad097cb94a5619b38b9399fdb45a5d4e5fc'
    '46e4e5cbd2c3b3f72e466f9a0268c3e63ff4a510adde525535279718e04c5aec'
    'eeab09a4da0d509a57b42aba2b8c5199c44fb5d72476a556fd0de68c1dde80e9'
    '0ee2fe048947b127aa66f82b6a61c62a5fb536e9a4911e8d5c50d4138b7e17ba'
    'fe56be652de339b89f54eee4cd3e43b40220fe2d0718d36d45c0986d94ac20cc'
    'dd9e318a9a66ae8832ecaa3dbc55a9459252485c638d7d63a8d7c561b4a434f7'
    '04132b670cbef0516372a15dfc30555a6250199847815428e187fe88f847ee77',
    radix: 16,
  ),
  BigInt.from(65537),
);

const maxEnvelopeBytes = 1500000;
final _label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _numeric = RegExp(r'^[0-9.]+$');
final _sha = RegExp(r'^[0-9a-f]{64}$');

bool validReputationHost(String host) =>
    host.length <= 253 &&
    host.contains('.') &&
    !_numeric.hasMatch(host) &&
    host.split('.').every(_label.hasMatch);

void _require(bool valid) {
  if (!valid) throw const FormatException('Invalid reputation feed');
}

Uint8List _decode(Object? value, int limit) {
  if (value is! String ||
      value.isEmpty ||
      value.length > 4 * ((limit + 2) ~/ 3)) {
    throw const FormatException('Invalid feed field');
  }
  final decoded = base64Decode(value);
  _require(decoded.length <= limit && base64Encode(decoded) == value);
  return decoded;
}

int _timestamp(String line, String name) {
  _require(line.startsWith('$name\t'));
  final value = line.substring(name.length + 1);
  _require(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z$')
      .hasMatch(value));
  final parsed = DateTime.parse(value);
  _require(parsed.toIso8601String().substring(0, 19) == value.substring(0, 19));
  return parsed.millisecondsSinceEpoch;
}

class ReputationSnapshot {
  ReputationSnapshot._(this.feed, this.issued, this.expires, this.digest,
      Set<String> domains, Set<String> hashes)
      : domains = Set.unmodifiable(domains),
        hashes = Set.unmodifiable(hashes);

  final ReputationFeed feed;
  final int issued;
  final int expires;
  final String digest;
  final Set<String> domains;
  final Set<String> hashes;

  bool active(int now) => issued <= now + 300000 && expires > now;

  bool mayReplace(ReputationSnapshot? previous) =>
      previous == null ||
      (previous.feed == feed &&
          (issued > previous.issued ||
              (issued == previous.issued && digest == previous.digest)));

  // Verify the original bytes before interpreting either signed payload.
  // Expired entries are retained only as rollback checkpoints on disk.
  static ReputationSnapshot verify(
      ReputationFeed feed, Uint8List bytes, int now,
      {bool fromCache = false}) {
    _require(bytes.length <= maxEnvelopeBytes);
    final envelope = jsonDecode(utf8.decode(bytes));
    _require(envelope is Map && envelope.length == 2);
    final advisory = feed == ReputationFeed.advisory;
    final payload = _decode(envelope['payload'], advisory ? 150000 : 1048576);
    final signature = _decode(envelope['signature'], 384);
    _require(signature.length == 384);
    final verifier = pc.Signer('SHA-256/RSA')
      ..init(false, pc.PublicKeyParameter<pc.RSAPublicKey>(_publisher));
    _require(verifier.verifySignature(payload, pc.RSASignature(signature)));
    final snapshot = parsePayload(feed, payload);
    _require(
        snapshot.issued <= now + 300000 && (fromCache || snapshot.active(now)));
    return snapshot;
  }

  // Wire format shared with Vulcan. Only verify() admits a downloaded snapshot.
  static ReputationSnapshot parsePayload(
      ReputationFeed feed, Uint8List payload) {
    final hosts = <String>{};
    final hashes = <String>{};
    final int issued;
    final int expires;
    if (feed == ReputationFeed.advisory) {
      final data = jsonDecode(utf8.decode(payload));
      _require(data is Map &&
          data.length == 4 &&
          data['schema'] == 'VULCAN-CORE-ADVISORY-1' &&
          data['issued'] is int &&
          data['expires'] is int &&
          data['hosts'] is List &&
          data['hosts'].length <= 500);
      issued = data['issued'] as int;
      expires = data['expires'] as int;
      String last = '';
      for (final host in data['hosts'] as List) {
        _require(host is String &&
            validReputationHost(host) &&
            host.compareTo(last) > 0);
        hosts.add(host as String);
        last = host;
      }
    } else {
      final lines = utf8.decode(payload).split('\n');
      if (lines.last.isEmpty) lines.removeLast();
      _require(lines.length >= 4 &&
          lines.length <= 10003 &&
          lines.first == 'VULCAN-REPUTATION-1');
      issued = _timestamp(lines[1], 'issued');
      expires = _timestamp(lines[2], 'expires');
      for (final line in lines.skip(3)) {
        final fields = line.split('\t');
        _require(fields.length == 2);
        final value = fields[1];
        if (fields.first == 'host') {
          _require(validReputationHost(value) && hosts.add(value));
        } else {
          _require(fields.first == 'sha256' &&
              _sha.hasMatch(value) &&
              hashes.add(value));
        }
      }
    }
    _require(issued > 0 &&
        issued < expires &&
        expires <= 9007199254740991 &&
        expires - issued <=
            (feed == ReputationFeed.advisory ? 1800000 : 604800000));
    return ReputationSnapshot._(feed, issued, expires,
        sha256.convert(payload).toString(), hosts, hashes);
  }
}
