import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/reputation_service.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';
import 'package:stellar_ecc/presentation/widgets/reputation_prompt.dart';
import 'package:stellar_ecc/presentation/widgets/reputation_settings.dart';

class _Checks extends ReputationService {
  _Checks(this.verdict);
  LinkVerdict verdict;
  @override
  bool get enabled => true;
  @override
  bool get ready => true;
  @override
  LinkVerdict checkLink(Uri uri) => verdict;
}

void main() {
  for (final verdict in LinkVerdict.values) {
    testWidgets('link choice for ${verdict.name}', (tester) async {
      bool? result;
      final checks = _Checks(verdict);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            result = await confirmReputationLink(context,
                Uri.parse('https://example.test/private?token=sensitive'),
                service: checks);
          },
          child: const Text('visit'),
        ),
      ))));
      await tester.tap(find.text('visit'));
      await tester.pumpAndSettle();
      if (verdict == LinkVerdict.disabled || verdict == LinkVerdict.unlisted) {
        expect(result, isTrue);
        expect(find.byType(AlertDialog), findsNothing);
        return;
      }
      expect(find.text('example.test'), findsOneWidget);
      expect(find.textContaining('sensitive'), findsNothing);
      if (verdict == LinkVerdict.blocked) {
        expect(find.text('Open anyway'), findsNothing);
        await tester.tap(find.text('CLOSE'));
      } else {
        expect(find.text('Open anyway'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
      }
      await tester.pumpAndSettle();
      expect(result, isFalse);
      if (verdict == LinkVerdict.review) {
        await tester.tap(find.text('visit'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open anyway'));
        await tester.pumpAndSettle();
        expect(result, isTrue);
        await tester.tap(find.text('visit'));
        await tester.pumpAndSettle();
        checks.verdict = LinkVerdict.blocked;
        await tester.tap(find.text('Open anyway'));
        await tester.pumpAndSettle();
        expect(result, isFalse);
      }
    });
  }

  testWidgets('no active list is shown separately from a verified list',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ListView(children: [
      ReputationSettings(service: _Checks(LinkVerdict.unavailable)),
    ]))));
    expect(find.text('No current list'), findsNWidgets(2));
    expect(find.text('Refresh'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final mime in [
    'image/jpeg',
    'application/pdf',
    'audio/mp4',
    'video/mp4',
    'view_once'
  ]) {
    testWidgets('blocked $mime is neither rendered nor saved', (tester) async {
      final once = mime == 'view_once';
      var opens = 0;
      var finishes = 0;
      final now = DateTime.now();
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: MessageBubble(
        message: Message(
            messageId: 'm',
            chatId: 'c',
            senderId: 'sender',
            bodyPlaintext: '',
            sentAt: now,
            expiresAt: now.add(const Duration(hours: 1)),
            mediaBlobId: 'b',
            mediaMimeType: once ? 'image/jpeg' : mime,
            attachmentViewMode: once ? 'view_once' : 'normal'),
        isOutgoing: false,
        onReply: () {},
        onReact: (_) {},
        onDelete: () {},
        onForward: () {},
        onLoadAttachment: (_) async {
          opens++;
          throw const BlockedAttachment();
        },
        onBeginEphemeralView: (_) async => now,
        onFinishEphemeralView: (_) async {
          finishes++;
        },
      ))));
      await tester.pump();
      if (once) {
        expect(opens, 0);
        await tester.tap(find.text('Tap to view once'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(opens, 1);
      expect(finishes, once ? 1 : 0);
      expect(find.text('Vulcan blocked this attachment'), findsWidgets);
      expect(find.byIcon(Icons.download), findsNothing);
      expect(find.byType(Image), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
