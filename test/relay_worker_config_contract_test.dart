import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('root Wrangler config matches the active relay deployment config', () {
    final rootConfig = jsonDecode(
      File('wrangler.jsonc').readAsStringSync(),
    ) as Map<String, dynamic>;
    final relayConfig = jsonDecode(
      File('backend/cloudflare-relay/wrangler.jsonc').readAsStringSync(),
    ) as Map<String, dynamic>;

    relayConfig['main'] =
        'backend/cloudflare-relay/${relayConfig['main']}';

    expect(rootConfig, equals(relayConfig));
  });
}
