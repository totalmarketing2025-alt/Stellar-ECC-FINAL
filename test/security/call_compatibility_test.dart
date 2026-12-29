import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_compatibility.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/calls/group_call_coordinator.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/presentation/screens/calls/call_setup_notice.dart';

class _Database extends Fake implements StellarDatabase {
  @override
  final _Roster chatDao = _Roster();
}

class _Roster extends Fake implements ChatDao {
  var members = ['alice', 'bob', 'carol'];
  @override
  Future<Map<String, Object?>?> byId(String id) async => {'chat_type': 'group'};
  @override
  Future<List<Map<String, Object?>>> groupMembers(String groupId) async => [
        for (final member in members) {'nickname': member}
      ];
}

class _Directory extends Fake implements DirectoryClient {}

class _Relay extends Fake implements RelayClient {}

class _Sessions extends Fake implements SessionManager {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final video in [true, false]) {
    for (final upgrade in [true, false]) {
      test(
          'one incompatible peer prevents all group invitations (video=$video, upgrade=$upgrade)',
          () async {
        final router = CallSignalRouter();
        addTearDown(router.dispose);
        final requests = <String>[];
        var permissions = 0;
        var handovers = 0;
        var events = 0;
        final db = _Database();
        var reject = true;
        final coordinator = GroupCallCoordinator(
            db: db,
            readBlocked: () async => <String>{},
            relay: _Relay(),
            directory: _Directory(),
            sessionManager: _Sessions(),
            signalRouter: router,
            localNickname: 'alice',
            hasDirectCall: () => upgrade,
            activeDirectPeer: () => upgrade ? 'bob' : null,
            prepareDirectMedia: ({required video}) async {
              handovers++;
              return null;
            },
            onDirectUpgradeComplete: (room) async {
              handovers++;
              return false;
            },
            onGroupCallHistoryEvent: (event) async {
              events++;
            },
            requestCallPermissions: ({required video}) async {
              permissions++;
              return true;
            },
            checkCallPeers: (peers) async {
              requests.addAll(peers);
              if (reject) throw CallSetupIssue.update;
              db.chatDao.members.add('dana');
            });
        addTearDown(coordinator.dispose);
        await expectLater(
            coordinator.startOutgoing(chatId: 'group', video: video),
            throwsA(CallSetupIssue.update));
        expect(requests, ['bob', 'carol']);
        expect(permissions, 0);
        expect(coordinator.activeRoom, isNull);
        expect(coordinator.isDirectUpgradeInProgress, isFalse);
        reject = false;
        // A fourth user added while the original roster was checked has no
        // confirmation. Do not send a single invitation to the changed roster.
        await expectLater(
            coordinator.startOutgoing(chatId: 'group', video: video),
            throwsA(CallSetupIssue.retry));
        expect(coordinator.activeRoom, isNull);
        expect(handovers, 0);
        expect(events, 0);
        expect(permissions, 1);
      });
    }
  }
  for (final language in ['mk', 'sq', 'en', 'ru']) {
    testWidgets(
        'localized compatibility notice fits small displays in $language',
        (tester) async {
      tester.view.physicalSize = const Size(320, 440);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var dismissed = false;
      await tester.pumpWidget(MaterialApp(
          locale: Locale(language),
          supportedLocales: [Locale(language)],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: CallSetupNotice(
              issue: CallSetupIssue.update, onClose: () => dismissed = true)));
      await tester.pumpAndSettle();
      expect(find.textContaining('0.2.0'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byType(FilledButton));
      await tester.tap(find.byType(FilledButton));
      expect(dismissed, isTrue);
    });
  }
}
