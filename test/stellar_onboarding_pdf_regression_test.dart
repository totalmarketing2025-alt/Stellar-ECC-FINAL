import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/security/reputation_service.dart';
import 'package:stellar_ecc/core/theme/stellar_theme.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/choose_nickname_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/recovery_restore_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/welcome_screen.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';

void _screen(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

Future<void> _show(
  WidgetTester tester,
  Widget page, {
  String language = 'en',
  double scale = 1,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: StellarTheme.dark(),
        locale: Locale(language),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: page,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Widget _pdf(Future<Uint8List> Function(String) load, {String id = 'pdf'}) {
  final now = DateTime.now();
  return Scaffold(
    body: MessageBubble(
      message: Message(
        messageId: 'document',
        chatId: 'chat',
        senderId: 'alice',
        bodyPlaintext: '',
        sentAt: now,
        expiresAt: now.add(const Duration(hours: 1)),
        mediaBlobId: id,
        mediaMimeType: 'application/pdf',
      ),
      isOutgoing: false,
      onReply: () {},
      onReact: (_) {},
      onDelete: () {},
      onForward: () {},
      onLoadAttachment: load,
      onBeginEphemeralView: (_) async => null,
      onFinishEphemeralView: (_) async {},
    ),
  );
}

void main() {
  for (final language in ['en', 'mk', 'sq']) {
    testWidgets('Welcome cards fit landscape and narrow large text in $language',
        (tester) async {
      _screen(tester, const Size(780, 360));
      await _show(tester, const WelcomeScreen(), language: language);
      expect(find.byType(ElevatedButton).hitTestable(), findsOneWidget);
      tester.view.physicalSize = const Size(320, 568);
      await _show(tester, const WelcomeScreen(), language: language, scale: 1.6);
      await tester.drag(find.byType(PageView), const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(find.byType(ElevatedButton).hitTestable(), findsOneWidget);
      expect(find.byType(TextButton).hitTestable(), findsOneWidget);
    });
  }

  for (final sample in const [
    ('mk', 'Избери @прекар', 'Прекарот мора да има најмалку 3 знаци.',
        'PDF прилог', 'Зачувај прилог', 'Оваа шифрирана датотека'),
    ('sq', 'Zgjidh @nofkën', 'Nofka duhet të ketë të paktën 3 karaktere.',
        'Bashkëngjitje PDF', 'Ruaj bashkëngjitjen', 'Ky skedar i enkriptuar'),
  ]) {
    testWidgets('Nickname, validation and recovery copy in ${sample.$1}',
        (tester) async {
      _screen(tester, const Size(390, 844));
      await _show(tester, const ChooseNicknameScreen(), language: sample.$1);
      expect(find.text(sample.$2), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'ab');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text(sample.$3), findsOneWidget);
      await _show(tester, const RecoveryRestoreScreen(), language: sample.$1);
      expect(find.textContaining(sample.$6), findsOneWidget);
    });

    testWidgets('PDF label and save control at double text size in ${sample.$1}',
        (tester) async {
      _screen(tester, const Size(360, 740));
      await _show(tester, _pdf((_) async => Uint8List(4)),
          language: sample.$1, scale: 2);
      expect(find.text(sample.$4), findsOneWidget);
      expect(find.byTooltip(sample.$5), findsOneWidget);
      expect(find.byType(IconButton).hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Refresh retries a failed PDF once, manual retry recovers it',
      (tester) async {
    var reads = 0;
    Future<Uint8List> load(String id) async {
      if (++reads <= 2) throw StateError('Temporary read error');
      return Uint8List(4);
    }

    await _show(tester, _pdf(load));
    expect(find.text('Attachment unavailable'), findsOneWidget);
    expect(reads, 1);
    await _show(tester, _pdf(load));
    await _show(tester, _pdf(load));
    expect(reads, 2);
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await tester.pump();
    expect(reads, 3);
    expect(find.byIcon(Icons.download), findsOneWidget);
    await _show(tester, _pdf(load));
    expect(reads, 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Blocked PDF cannot retry and does not block a replacement',
      (tester) async {
    final reads = <String>[];
    Future<Uint8List> load(String id) async {
      reads.add(id);
      if (id == 'pdf') throw const BlockedAttachment();
      return Uint8List(4);
    }

    await _show(tester, _pdf(load));
    await _show(tester, _pdf(load));
    expect(find.text('Vulcan blocked this attachment'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(reads, ['pdf']);
    await _show(tester, _pdf(load, id: 'replacement'));
    expect(find.byIcon(Icons.download), findsOneWidget);
    expect(reads, ['pdf', 'replacement']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
