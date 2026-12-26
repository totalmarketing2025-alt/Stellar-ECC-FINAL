// Manual smoke test of the same public downloads and verifier used by Stellar.
// No fixture clock, private data, device identifiers or indicator logging.
import 'dart:io';

import 'package:stellar_ecc/core/security/reputation_feed.dart';
import 'package:stellar_ecc/core/security/reputation_transport.dart';

Future<void> main() async {
  for (final feed in ReputationFeed.values) {
    try {
      final data = await downloadReputationFeed(feed);
      final current = ReputationSnapshot.verify(
          feed, data, DateTime.now().millisecondsSinceEpoch);
      final expires =
          DateTime.fromMillisecondsSinceEpoch(current.expires, isUtc: true);
      stdout.writeln('${feed.name} verified, ${current.domains.length} hosts, '
          '${current.hashes.length} hashes, expires $expires');
    } catch (error) {
      stderr.writeln(
          '${feed.name} unavailable or invalid (${error.runtimeType})');
      exitCode = 1;
    }
  }
}
