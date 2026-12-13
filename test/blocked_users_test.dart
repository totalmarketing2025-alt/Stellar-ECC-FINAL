import 'dart:typed_data';
import 'package:stellar_ecc/core/moderation/moderation_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/widgets/user_safety.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/blocked_users.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';

class _Store extends PlatformKeyStore {
  final entries = <String, Uint8List>{};
  @override
  Future<Uint8List?> readSecret(String key) async => entries[key];
  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    entries[key] = value;
  }
}

void main() {
  test('blocking survives restart, normalizes names and isolates accounts', () async {
    final store = _Store();
    final alice = BlockedUsers(store, 'Alice');
    await alice.change(' BOB ', true);
    await alice.change('bob', true);
    expect(await BlockedUsers(store, 'alice').read(), {'bob'});
    expect(await BlockedUsers(store, 'carol').read(), isEmpty);
    await alice.change('BoB', false);
    expect(await alice.read(), isEmpty);
    await expectLater(alice.change(' Alice ', true), throwsStateError);
    await expectLater(alice.change(' ', true), throwsStateError);
  });

  testWidgets('cancel, block from profile and unblock from settings', (tester) async {
    final store = BlockedUsers(_Store(), 'alice');
    await tester.pumpWidget(ProviderScope(
      overrides: [blockedStoreProvider.overrideWithValue(store)],
      child: MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
        Column(children: [
          const BlockUserTile('Bob'),
          const BlockUserTile('Alice'),
          TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const BlockedUsersScreen(),
            )),
            child: const Text('Open list'),
          ),
        ]),
      ))),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Block user'), findsOneWidget);
    await tester.tap(find.text('Block user'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await store.read(), isEmpty);
    await tester.tap(find.text('Block user'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Block user'));
    await tester.pumpAndSettle();
    expect(await store.read(), {'bob'});
    await tester.tap(find.text('Open list'));
    await tester.pumpAndSettle();
    expect(find.text('@bob'), findsOneWidget);
    await tester.tap(find.text('Unblock user'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Unblock user'));
    await tester.pumpAndSettle();
    expect(find.text('No blocked users'), findsOneWidget);
    expect(await store.read(), isEmpty);
  });

  for (final story in [false, true]) {
    testWidgets('report ${story ? "story" : "message"} only after confirmation', (tester) async {
      final reports = _Reports();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          localNicknameProvider.overrideWith((ref) =>
              LocalNicknameController(_Store(), _Relay())..restoreBackgroundIdentity('alice')),
          moderationClientProvider.overrideWithValue(reports),
        ],
        child: MaterialApp(home: Scaffold(body: Consumer(
          builder: (context, ref, _) => TextButton(
            onPressed: () => reportContent(context, ref, author: 'Bob',
                id: 'item-44', story: story),
            child: const Text('Flag'),
          ),
        ))),
      ));
      await tester.tap(find.text('Flag'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(reports.items, isEmpty);
      await tester.tap(find.text('Flag'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'test reason');
      await tester.tap(find.text('Submit report'));
      await tester.pumpAndSettle();
      expect(reports.items, [
        'alice/bob/Spam/${story ? "Story" : "Message"} ID: item-44\ntest reason'
      ]);
    });
  }
}

class _Relay extends Fake implements RelayClient {}

class _Reports extends Fake implements ModerationClient {
  final items = <String>[];
  @override
  Future<void> submitReport({required String target, required String reason,
      required String description, required String nickname}) async {
    items.add('$nickname/$target/$reason/$description');
  }
}
