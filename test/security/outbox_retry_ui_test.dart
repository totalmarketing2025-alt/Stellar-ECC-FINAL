import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';

void main() {
  const labels = <String, String>{
    'mk': 'Нов клуч. Испрати повторно до потврдениот контакт',
    'sq': 'Çelësi ndryshoi. Ridërgo te kontakti i verifikuar',
    'en': 'Key changed. Send again to verified contact',
    'ru': 'Ключ изменён. Отправить снова проверенному контакту'
  };
  for (final target in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final l in labels.entries) {
      testWidgets(
          'explicit retry localized in ${l.key}, disallowed for blocked, expired, deleted, incoming or sent on $target',
          (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = target == TargetPlatform.android
            ? const Size(320, 704)
            : const Size(1280, 768);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final t = DateTime.now();
        int taps = 0;
        Future<void> render(
            {bool blocked = false,
            bool expired = false,
            bool isOutgoing = true,
            bool deleted = false,
            MessageStatus status = MessageStatus.keyChanged}) async {
          await tester.pumpWidget(MaterialApp(
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              locale: Locale(l.key),
              theme: ThemeData(platform: target),
              home: Scaffold(
                  body: SingleChildScrollView(
                      child: MessageBubble(
                message: Message(
                    messageId: 'test',
                    chatId: 'c',
                    senderId: 'alice',
                    bodyPlaintext: 'test',
                    sentAt: t.subtract(const Duration(minutes: 1)),
                    expiresAt: t.add(Duration(seconds: expired ? -50 : 500)),
                    status: status,
                    isDeleted: deleted),
                onDelete: () {},
                onReply: () {},
                onLoadAttachment: (_) async => Uint8List(0),
                onBeginEphemeralView: (_) async => null,
                onFinishEphemeralView: (_) async {},
                onForward: () {},
                onReact: (_) {},
                isOutgoing: isOutgoing,
                onRetryAfterKeyChange: blocked ? null : () => taps++,
              )))));
          await tester.pump(const Duration(milliseconds: 100));
          expect(tester.takeException(), isNull);
        }

        await render();
        expect(find.text(l.value), findsOneWidget);
        expect(taps, 0);
        await tester.tap(find.text(l.value));
        await tester.pump();
        expect(taps, 1);
        await render(blocked: true);
        await tester.tap(find.text(l.value), warnIfMissed: false);
        await tester.pump();
        expect(taps, 1);
        await render(expired: true);
        expect(find.text(l.value), findsNothing);
        await render(deleted: true);
        expect(find.text(l.value), findsNothing);
        await render(isOutgoing: false);
        expect(find.text(l.value), findsNothing);
        await render(status: MessageStatus.sent);
        expect(find.text(l.value), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
