import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';

Future<void> _show(WidgetTester t, Future<Uint8List> Function(String) load,
    {String lang = 'en', double scale = 1, String blob = 'pdf'}) async {
  final now = DateTime.now();
  await t.pumpWidget(MaterialApp(
    locale: Locale(lang),
    supportedLocales: const [Locale('en'), Locale('mk'), Locale('sq')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(
          size: const Size(360, 740),
          textScaler: TextScaler.linear(scale),
        ),
        child: MessageBubble(
          message: Message(
            messageId: 'document-1',
            chatId: 'chat',
            senderId: 'alice',
            bodyPlaintext: '',
            sentAt: now,
            expiresAt: now.add(const Duration(hours: 1)),
            mediaBlobId: blob,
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
      ),
    ),
  ));
  await t.pump();
  await t.pump(const Duration(milliseconds: 100));
}

Future<Uint8List> _document(String _) async => Uint8List.fromList([37,80,68,70]);

void main() {
  testWidgets('AT01 PDF preview becomes available for a replacement attachment', (t) async {
    await _show(t, (_) async => throw StateError('Synthetic read failure'));
    expect(find.text('Attachment unavailable'), findsOneWidget);
    await _show(t, _document, blob: 'replacement');
    expect(find.byIcon(Icons.download), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('AT02 same attachment can recover after a transient read failure', (t) async {
    final attempts = <String>[];
    await _show(t, (blob) async {
      attempts.add(blob);
      throw StateError('Synthetic read failure');
    });
    expect(find.text('Attachment unavailable'), findsOneWidget);
    await _show(t, (blob) async {
      attempts.add(blob);
      return _document(blob);
    });
    final available = find.byIcon(Icons.download).evaluate().isNotEmpty;
    await t.pumpWidget(const SizedBox.shrink());
    expect(available, isTrue, reason: 'Actual reads after rebuild: $attempts');
  });

  for (final locale in {'mk':'Зачувај прилог','sq':'Ruaj bashkëngjitjen'}.entries) {
    testWidgets('AT03 PDF label follows active locale ${locale.key}', (t) async {
      await _show(t, _document, lang:locale.key);
      expect(find.byTooltip(locale.value), findsOneWidget,
          reason:'The localized Save button is the locale control.');
      final englishLabel = find.text('PDF attachment').evaluate().isNotEmpty;
      await t.pumpWidget(const SizedBox.shrink());
      expect(englishLabel, isFalse, reason:'English caption beside localized Save.');
    });
  }

  testWidgets('AT04 PDF bubble fits 360 dp screen at 2x text scale', (t) async {
    await _show(t, _document, scale:2);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
