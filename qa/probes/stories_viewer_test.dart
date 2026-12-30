// Behavioral checks for Stellar 0.2.2+59. Only the real widgets and state
// management run here. Requests, contacts and storage are isolated doubles.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/stories/stories_service.dart';
import 'package:stellar_ecc/domain/models/chat.dart';
import 'package:stellar_ecc/presentation/screens/stories/stories_bar.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';

class _Keys extends Fake implements PlatformKeyStore {}
class _Relay extends Fake implements RelayClient {}

class _Stories extends Fake implements StoriesService {
  final pending = <Completer<List<StellarStory>>>[];
  final opened = <String>[];
  final removals = <String>[];
  final deleting = Completer<void>();

  @override
  Future<List<StellarStory>> load({required String nickname}) {
    final response = Completer<List<StellarStory>>();
    pending.add(response);
    return response.future;
  }

  @override
  Future<Uint8List> openMedia({
    required String nickname,
    required StellarStory story,
  }) async {
    opened.add(story.id);
    // Reproduce offline navigation without decoding images or contacting a server.
    throw StateError('Offline test fixture');
  }

  @override
  Future<void> delete({required String nickname, required String storyId}) {
    removals.add(storyId);
    return deleting.future;
  }
}

StellarStory _entry(String id, int order, {String owner = 'alice', bool expired = false}) {
  final now = DateTime.now().millisecondsSinceEpoch;
  return StellarStory(
    id: id,
    owner: owner,
    mediaType: 'image',
    durationMs: 0,
    createdAt: order,
    expiresAt: expired ? now - 1000 : now + 3600000,
    mediaSize: 1,
    reactionCounts: const <String, int>{},
    videoExtension: '',
  );
}

Future<void> _mount(WidgetTester t, _Stories service, {double scale = 1}) async {
  await t.pumpWidget(ProviderScope(
    overrides: [
      localNicknameProvider.overrideWith((_) =>
          LocalNicknameController(_Keys(), _Relay())..restoreBackgroundIdentity('alice')),
      chatListProvider.overrideWith((_) async => const <Chat>[]),
      blockedUsersProvider.overrideWith((_) async => <String>{'blocked'}),
      storiesServiceProvider.overrideWithValue(service),
    ],
    child: MaterialApp(
      home: Scaffold(body: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: const StoriesBar(),
      )),
    ),
  ));
  await t.pump();
  expect(service.pending.length, 1);
}

Future<void> _arrive(WidgetTester t, Completer<List<StellarStory>> request,
    List<StellarStory> entries) async {
  request.complete(entries);
  await t.pump();
  await t.pump();
}

Future<void> _tap(WidgetTester t, Finder button) async {
  await t.tap(button);
  await t.pump();
  await t.pump(const Duration(milliseconds: 450));
  await t.pump();
}

Future<void> _unmount(WidgetTester t) async {
  await t.pumpWidget(const SizedBox.shrink());
  await t.pump();
}

void main() {
  testWidgets('ST01 visible story list excludes expired and blocked items', (t) async {
    final s = _Stories();
    await _mount(t, s);
    await _arrive(t, s.pending.first, [
      _entry('blocked-story', 1, owner: 'blocked'),
      _entry('old', 2, owner: 'expired', expired: true),
      _entry('current', 3, owner: 'bob'),
    ]);
    expect(find.text('bob'), findsOneWidget);
    expect(find.text('blocked'), findsNothing);
    expect(find.text('expired'), findsNothing);
    await _unmount(t);
  });

  testWidgets('ST02 owner can move forward and back after offline media failure', (t) async {
    final s = _Stories();
    await _mount(t, s);
    await _arrive(t, s.pending.first, [_entry('last', 30), _entry('first', 10),
        _entry('old', 20, expired: true)]);
    await _tap(t, find.text('Your story'));
    expect(s.opened, ['first']);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
    await _tap(t, find.byIcon(Icons.chevron_right));
    await _tap(t, find.byIcon(Icons.chevron_left));
    expect(s.opened, ['first', 'last', 'first']);
    await _unmount(t);
  });

  testWidgets('ST03 late list refresh must not replace a newer successful refresh', (t) async {
    final s = _Stories();
    await _mount(t, s);
    // Simulate a slow request overtaken by the normal 30 second refresh.
    await t.pump(const Duration(seconds: 30));
    expect(s.pending.length, 2);
    await _arrive(t, s.pending.last, [_entry('new', 2, owner: 'carol')]);
    expect(find.text('carol'), findsOneWidget);
    await _arrive(t, s.pending.first, [_entry('old', 1, owner: 'bob')]);
    final keptNew = find.text('carol').evaluate().isNotEmpty;
    final staleReturned = find.text('bob').evaluate().isNotEmpty;
    await _unmount(t);
    expect([keptNew, staleReturned], [true, false],
        reason: 'Refresh #2 showed carol. A delayed refresh #1 should not restore bob.');
  });

  testWidgets('ST04 late delete must not close a different story', (t) async {
    final s = _Stories();
    await _mount(t, s);
    await _arrive(t, s.pending.first, [_entry('first', 10), _entry('last', 20)]);
    await _tap(t, find.text('Your story'));
    await _tap(t, find.byIcon(Icons.delete_outline));
    expect(s.removals, ['first']);
    await _tap(t, find.byIcon(Icons.chevron_right));
    expect(s.opened, ['first', 'last']);
    s.deleting.complete();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
    final stayed = find.byType(StoryViewerScreen).evaluate().isNotEmpty;
    await _unmount(t);
    expect(stayed, isTrue, reason: 'Deleting first completed while viewing last.');
  });

  testWidgets('ST05 repeated taps on Delete must send one pending request', (t) async {
    final s = _Stories();
    await _mount(t, s);
    await _arrive(t, s.pending.first, [_entry('first', 10)]);
    await _tap(t, find.text('Your story'));
    await _tap(t, find.byIcon(Icons.delete_outline));
    await _tap(t, find.byIcon(Icons.delete_outline));
    final count = s.removals.length;
    await _unmount(t);
    s.deleting.complete();
    await t.pump();
    expect(count, 1, reason: 'Duplicate pending deletes for the same story.');
  });

  testWidgets('ST06 story bar fits when Android text scaling is 2x', (t) async {
    final s = _Stories();
    await _mount(t, s, scale: 2);
    await _arrive(t, s.pending.first, [_entry('active', 1, owner: 'bob')]);
    await _unmount(t);
    // The Flutter test binding treats real layout overflows as errors.
  });
}
