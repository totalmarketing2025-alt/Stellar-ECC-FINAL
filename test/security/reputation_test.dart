import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/reputation_feed.dart';
import 'package:stellar_ecc/core/moderation/moderation_client.dart';
import 'package:stellar_ecc/core/security/reputation_service.dart';

const vulcan = ReputationFeed.vulcan;
const lab = ReputationFeed.advisory;
final now = DateTime.utc(2026, 12, 26, 16).millisecondsSinceEpoch;
final content = Uint8List.fromList(utf8.encode('ordinary test document'));
final hash = sha256.convert(content).toString();
final signed = Uint8List.fromList(utf8.encode(
    '{"payload":"eyJzY2hlbWEiOiJWVUxDQU4tQ09SRS1BRFZJU09SWS0xIiwiaXNzdWVkIjoxNzk4Mjk5OTIzMjYzLCJleHBpcmVzIjoxNzk4MzAxNzAyOTIxLCJob3N0cyI6W119","signature":"VA02/tSA4Bu0wR4eEHHfg+WgFMYHqq0PJwfJQC9EJSPIBamwtvo+NEy6V9S/uLgE7E1f3teOB7QTzYequuSgHBnsAJsH2oPC4n6H1vzBSna7YivuAig5zcYZMJwWWdUOJ/U0y/dXDa+prN5/8MpckXNWqV8sU7aI2Wb5tHyxkJvt0B5trUv/25a8/P3F88HpjIqR9oiF0zR6y1fHqcU++RfmCcUNW1QbJ01rj2Y0uXHLUL3or7QMLaJ/PtLirk4ZUWmBMPooyAsiMH/Rzlao7oBMGMqyYLGkfQYxT+krhnPwhgOH31TCszPinKm4WbgDNSbmkJoNWyMuAWT2C8dcS3pZPb912QSkixYxKFbmyBD2Sn+2dDeQthHK2SbMMaKzBxNPq9iGJ+sO8pC0tDZ8/pzGLg89JyVK9GBlMS54xLh2U68kt7zv1dkH+51rTLHfMSknZxUlRL5ku+PjQedRkW/7IjjMeZlmuHK0RajvsKpexyf3AbHp+wtiwnW5xEKx"}'));

ReputationSnapshot baseline(String records, {int offset = 0}) {
  String iso(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();
  return ReputationSnapshot.parsePayload(
      vulcan,
      utf8.encode(
          'VULCAN-REPUTATION-1\nissued\t${iso(now + offset)}\nexpires\t${iso(now + offset + 86400000)}\n$records\n'));
}

ReputationSnapshot advisory(List<String> hosts, {int ttl = 1200000}) =>
    ReputationSnapshot.parsePayload(
        lab,
        utf8.encode(jsonEncode({
          'schema': 'VULCAN-CORE-ADVISORY-1',
          'hosts': hosts,
          'issued': now,
          'expires': now + ttl,
        })));

// A synthetic local index for exercising policy without signing test data
// with the production key or making a request to the publisher.
class LocalIndex extends ReputationService {
  LocalIndex({this.primary, this.secondary});
  ReputationSnapshot? primary;
  ReputationSnapshot? secondary;
  @override
  bool get enabled => true;
  @override
  ReputationSnapshot? active(ReputationFeed feed) =>
      feed == vulcan ? primary : secondary;
}

void main() {
  test('broadcast inbox and announcement share the same byte guard', () async {
    final checks = LocalIndex(primary: baseline('sha256\t$hash'));
    Stream<List<int>> chunks() =>
        Stream.fromIterable([content.sublist(0, 2), content.sublist(2)]);
    await expectLater(
        ModerationClient.readBroadcastAttachment(chunks(), checks),
        throwsA(isA<BlockedAttachment>()));
    checks.primary = null;
    expect(await ModerationClient.readBroadcastAttachment(chunks(), checks),
        orderedEquals(content));
    await expectLater(
        ModerationClient.readBroadcastAttachment(
            Stream.fromIterable([
              Uint8List(8 * 1024 * 1024),
              [0]
            ]),
            checks),
        throwsFormatException);
  });

  test('identity reset clears both signed cache and opt-in across restart',
      () async {
    final dir = await Directory.systemTemp.createTemp('stellar-account-reset-');
    addTearDown(() => dir.delete(recursive: true));
    var calls = 0;
    ReputationService create() => ReputationService(
          supportDirectory: () async => dir,
          clock: () => now,
          download: (feed) async {
            calls++;
            return signed;
          },
        );
    final original = create();
    await original.initialize();
    await original.setEnabled(true);
    expect(original.active(lab), isNotNull);
    await original.clearForIdentityReset();
    expect(original.enabled, isFalse);
    expect(dir.listSync(), isEmpty);
    final next = create();
    await next.initialize();
    await next.refresh(scheduled: true);
    expect(next.enabled, isFalse);
    expect(calls, 2);
  });

  test('both distribution URLs are fixed HTTPS resources without queries', () {
    expect(ReputationFeed.values.map((feed) => feed.endpoint.toString()), [
      'https://vulcan-reputation.totalmarketing2025.workers.dev/v1/reputation.json',
      'https://vulcan-reputation.totalmarketing2025.workers.dev/v1/core-advisory.json',
    ]);
  });

  test('production key validates the empty signed advisory from 26 Dec 2026',
      () {
    final snapshot = ReputationSnapshot.verify(lab, signed, now);
    expect(snapshot.domains, isEmpty);
    expect(snapshot.hashes, isEmpty);
    expect(snapshot.active(snapshot.expires - 1), isTrue);
    expect(snapshot.active(snapshot.expires), isFalse);
    expect(() => ReputationSnapshot.verify(lab, signed, snapshot.expires),
        throwsFormatException);
    expect(
        () => ReputationSnapshot.verify(lab, signed, snapshot.issued - 300001),
        throwsFormatException);
    expect(
        ReputationSnapshot.verify(lab, signed, snapshot.expires,
                fromCache: true)
            .active(snapshot.expires),
        isFalse);
  });

  test(
      'tampered payloads and signatures, swapped feeds, oversized envelopes fail',
      () {
    for (final key in ['signature', 'payload']) {
      final envelope = jsonDecode(utf8.decode(signed)) as Map;
      final bytes = base64Decode(envelope[key] as String);
      bytes[bytes.length ~/ 2] ^= 1;
      envelope[key] = base64Encode(bytes);
      expect(
          () => ReputationSnapshot.verify(
              lab, utf8.encode(jsonEncode(envelope)), now),
          throwsA(anything));
    }
    expect(() => ReputationSnapshot.verify(vulcan, signed, now),
        throwsFormatException);
    expect(
        () => ReputationSnapshot.verify(
            lab, Uint8List(maxEnvelopeBytes + 1), now),
        throwsFormatException);
  });

  test('reject malformed, duplicate and noncanonical records', () {
    for (final text in [
      '',
      'url\thttps://example.test',
      'host\t127.0.0.1',
      'host\t.invalid',
      'host\tBad.test',
      'host\t*.example.test',
      'host\ta.test\nhost\ta.test',
      'sha256\t123',
      'sha256\t$hash\nsha256\t$hash'
    ]) {
      expect(() => baseline(text), throwsFormatException);
    }
    expect(() => advisory(['b.test', 'a.test']), throwsFormatException);
    expect(() => advisory(['a.test', 'a.test']), throwsFormatException);
    expect(() => advisory(['a.test'], ttl: 1800001), throwsFormatException);
    expect(() => advisory(['a.test'], ttl: 0), throwsFormatException);
    expect(
        () => advisory(
            List.generate(501, (i) => '${i.toString().padLeft(3, '0')}.test')),
        throwsFormatException);
  });

  test('older or conflicting snapshots cannot replace accepted data', () {
    final current = baseline('host\ta.test');
    expect(baseline('host\ta.test').mayReplace(current), isTrue);
    expect(baseline('host\tb.test').mayReplace(current), isFalse);
    expect(baseline('host\ta.test', offset: -1).mayReplace(current), isFalse);
    expect(baseline('host\tb.test', offset: 1).mayReplace(current), isTrue);
    expect(advisory([]).mayReplace(current), isFalse);
  });

  test('exact host, case and trailing dot, no suffix/path matches, Vulcan wins',
      () {
    final service = LocalIndex(
        primary: baseline('host\tbad.test\nsha256\t$hash'),
        secondary: advisory(['bad.test', 'review.test']));
    LinkVerdict check(String url) => service.checkLink(Uri.parse(url));
    expect(check('https://BAD.test.:443/hello'), LinkVerdict.blocked);
    expect(check('http://bad.test/?x=1'), LinkVerdict.blocked);
    expect(check('https://ok.bad.test'), LinkVerdict.unlisted);
    expect(check('https://other.test/bad.test'), LinkVerdict.unlisted);
    expect(check('https://review.test/'), LinkVerdict.review);
    expect(check('https://user@other.test/'), LinkVerdict.unavailable);
    expect(check('https://127.0.0.1'), LinkVerdict.unavailable);
    service.primary = null;
    expect(check('https://review.test/'), LinkVerdict.review);
    expect(check('https://other.test/'), LinkVerdict.unavailable);
  });

  test('only exact local SHA-256 matches throw a content-free error', () async {
    final large = Uint8List(128 * 1024);
    final service = LocalIndex(
        primary: baseline('sha256\t$hash\nsha256\t${sha256.convert(large)}'));
    for (final bytes in [content, large]) {
      await expectLater(
          service.checkAttachment(bytes), throwsA(isA<BlockedAttachment>()));
    }
    await service.checkAttachment(Uint8List.fromList([...content, 0]));
    service.primary = null;
    await service.checkAttachment(content);
  });

  test(
      'no lookup on click or file open, independent cache survives outage and restart',
      () async {
    final dir = await Directory.systemTemp.createTemp('stellar-checks-');
    addTearDown(() => dir.delete(recursive: true));
    var calls = 0;
    var time = now;
    var online = true;
    ReputationService create() => ReputationService(
          supportDirectory: () async => dir,
          clock: () => time,
          download: (feed) async {
            calls++;
            if (feed == vulcan || !online) {
              throw const SocketException('offline');
            }
            return signed;
          },
        );
    var service = create();
    await service.initialize();
    await service.refresh();
    expect(calls, 0);
    expect(service.checkLink(Uri.parse('https://private.test')),
        LinkVerdict.disabled);
    await service.setEnabled(true);
    expect(calls, 2);
    expect(service.failed(vulcan), isTrue);
    expect(service.active(lab)?.domains, isEmpty);
    await service.refresh(scheduled: true);
    service.checkLink(Uri.parse('https://private.test/secret'));
    await service.checkAttachment(content);
    expect(calls, 2);
    online = false;
    await service.refresh();
    expect(service.failed(lab), isTrue);
    expect(service.active(lab), isNotNull);
    service = create();
    await service.initialize();
    expect(service.active(lab), isNotNull);
    expect(calls, 4);
    time += 1800000;
    expect(service.active(lab), isNull);
    expect(service.expired(lab), isTrue);
    await service.setEnabled(false);
    service = create();
    await service.initialize();
    await service.refresh(scheduled: true);
    expect(service.enabled, isFalse);
    expect(calls, 4);
  });

  test(
      'turning checks off while a response is in flight discards that response',
      () async {
    final dir = await Directory.systemTemp.createTemp('stellar-stop-');
    addTearDown(() => dir.delete(recursive: true));
    final pending = Completer<Uint8List>();
    final started = Completer<void>();
    final service = ReputationService(
        supportDirectory: () async => dir,
        clock: () => now,
        download: (feed) {
          if (!started.isCompleted) started.complete();
          return pending.future;
        });
    await service.initialize();
    final activation = service.setEnabled(true);
    await started.future;
    await service.setEnabled(false);
    pending.complete(signed);
    await activation;
    expect(service.active(lab), isNull);
    expect(service.enabled, isFalse);
    expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
  });
}
