import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/reputation_feed.dart';
import 'package:stellar_ecc/core/security/reputation_transport.dart';

// Only the operations required for a public, bodyless GET are implemented.
// Fake throws if code tries to add headers, cookies, credentials or a body,
// changes certificate handling, or uses another HTTP method.
class _Client extends Fake implements HttpClient {
  _Client(this.response, {this.failure});

  final _Response response;
  final Exception? failure;
  final requests = <Uri>[];
  final closures = <bool>[];
  late final request = _Request(response);

  @override
  String? userAgent = 'default';
  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url);
    final error = failure;
    if (error != null) throw error;
    return request;
  }

  @override
  void close({bool force = false}) => closures.add(force);

  Future<Uint8List> download(ReputationFeed feed) => HttpOverrides.runZoned(
        () => downloadReputationFeed(feed),
        createHttpClient: (context) {
          expect(context, isNull);
          return this;
        },
      );
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.response);
  final _Response response;
  bool? followedRedirects;

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async {
    followedRedirects = followRedirects;
    return response;
  }
}

class _Response extends Fake implements HttpClientResponse {
  _Response({
    this.statusCode = HttpStatus.ok,
    this.contentLength = -1,
    this.body = const Stream<List<int>>.empty(),
  });

  @override
  final int statusCode;
  @override
  final int contentLength;
  final Stream<List<int>> body;
  bool read = false;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    read = true;
    return body.listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }
}

void main() {
  const origin = 'https://vulcan-reputation.totalmarketing2025.workers.dev';
  const paths = {
    ReputationFeed.vulcan: '/v1/reputation.json',
    ReputationFeed.advisory: '/v1/core-advisory.json',
  };

  for (final entry in paths.entries) {
    test('${entry.key.name} makes one anonymous fixed HTTPS GET and closes',
        () async {
      final client = _Client(_Response(
        body: Stream<List<int>>.fromIterable([
          [0, 1],
          [255, 128, 13],
        ]),
      ));
      final bytes = await client.download(entry.key);
      expect(bytes, orderedEquals([0, 1, 255, 128, 13]));
      expect(client.requests.map((uri) => uri.toString()), [
        '$origin${entry.value}',
      ]);
      expect(client.userAgent, isNull);
      expect(client.connectionTimeout, const Duration(seconds: 8));
      expect(client.request.followedRedirects, isFalse);
      expect(client.closures, [true]);
    });
  }

  for (final status in [301, 302, 307, 308, 503]) {
    test('rejects HTTP $status without following or consuming a body',
        () async {
      final client = _Client(_Response(statusCode: status));
      await expectLater(
          client.download(ReputationFeed.vulcan), throwsFormatException);
      expect(client.requests, [ReputationFeed.vulcan.endpoint]);
      expect(client.request.followedRedirects, isFalse);
      expect(client.response.read, isFalse);
      expect(client.closures, [true]);
    });
  }

  test('rejects excessive Content-Length before subscribing to the body',
      () async {
    final client = _Client(_Response(contentLength: maxEnvelopeBytes + 1));
    await expectLater(
        client.download(ReputationFeed.advisory), throwsFormatException);
    expect(client.response.read, isFalse);
    expect(client.closures, [true]);
  });

  for (final length in [-1, 1]) {
    test('enforces cumulative stream limit with Content-Length $length',
        () async {
      var readPastLimit = false;
      Stream<List<int>> chunks() async* {
        yield Uint8List(maxEnvelopeBytes - 1);
        yield [1, 2];
        readPastLimit = true;
        yield [3];
      }

      final client = _Client(_Response(contentLength: length, body: chunks()));
      await expectLater(
          client.download(ReputationFeed.vulcan), throwsFormatException);
      expect(client.response.read, isTrue);
      expect(readPastLimit, isFalse);
      expect(client.closures, [true]);
    });
  }

  test('accepts the exact byte limit across multiple chunks', () async {
    final client = _Client(_Response(
      contentLength: maxEnvelopeBytes,
      body: Stream<List<int>>.fromIterable([
        Uint8List(maxEnvelopeBytes - 1),
        [42],
      ]),
    ));
    final bytes = await client.download(ReputationFeed.vulcan);
    expect(bytes, hasLength(maxEnvelopeBytes));
    expect(bytes.last, 42);
    expect(client.closures, [true]);
  });

  test('TLS failure closes the client without a fallback request', () async {
    final error = HandshakeException('test handshake failure');
    final client = _Client(_Response(), failure: error);
    await expectLater(
        client.download(ReputationFeed.advisory), throwsA(same(error)));
    expect(client.requests, [ReputationFeed.advisory.endpoint]);
    expect(client.closures, [true]);
  });

  test('an interrupted response never returns a partial envelope', () async {
    const error = SocketException('test disconnect');
    Stream<List<int>> chunks() async* {
      yield [1, 2];
      throw error;
    }

    final client = _Client(_Response(body: chunks()));
    await expectLater(
        client.download(ReputationFeed.vulcan), throwsA(same(error)));
    expect(client.closures, [true]);
  });
}
