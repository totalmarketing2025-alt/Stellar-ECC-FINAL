import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'messages_lifecycle.dart';

void main() {
  test('measure synthetic message lifecycle and validate controls', () async {
    final observations = await runMessageProbes();
    for (final check in observations) {
      // ignore: avoid_print
      print('STELLAR_MESSAGES ${jsonEncode(check)}');
    }
    // Findings are recorded separately. A control failure invalidates the run.
    const controls = {
      'msg_d_existing_reply', 'msg_g_existing_reply', 'msg_ordered_history',
      'msg_group_expired_history', 'msg_group_history_duplicate',
      'msg_group_history_cursor', 'msg_d_offline_queue', 'msg_g_offline_queue',
      'msg_media_matched_deadline', 'msg_media_failure_retry',
      'msg_foreign_key_integrity',
    };
    expect(observations.length, 16);
    final passed = observations.where((row) => row['ok'] == true)
        .map((row) => row['id']).toSet();
    expect(passed, containsAll(controls));
    expect(passed.length, observations.length);
  });
}
