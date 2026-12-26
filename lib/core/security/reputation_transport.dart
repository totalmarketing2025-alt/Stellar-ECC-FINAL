import 'dart:io';
import 'dart:typed_data';

import 'reputation_feed.dart';

// Only these two public resources can be requested. No chat-specific input,
// device identifier, cookies, redirection or conditional lookup is supported.
Future<Uint8List> downloadReputationFeed(ReputationFeed feed) async {
  final client = HttpClient()
    ..userAgent = null
    ..connectionTimeout = const Duration(seconds: 8);
  Future<Uint8List> read() async {
    final request = await client.getUrl(feed.endpoint);
    request.followRedirects = false;
    final response = await request.close();
    if (response.statusCode != 200 ||
        response.contentLength > maxEnvelopeBytes) {
      throw const FormatException('Feed unavailable');
    }
    final output = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (output.length + chunk.length > maxEnvelopeBytes) {
        throw const FormatException('Oversized feed');
      }
      output.add(chunk);
    }
    return output.takeBytes();
  }

  try {
    return await read().timeout(const Duration(seconds: 15));
  } finally {
    client.close(force: true);
  }
}
