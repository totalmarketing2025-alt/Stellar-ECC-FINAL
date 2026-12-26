import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';

Uint8List _pixel() => base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');

Future<void> _open(
  WidgetTester tester, {
  required Future<Uint8List> Function() load,
  required VoidCallback finish,
  Duration age = Duration.zero,
  bool once = false,
}) async {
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
          mediaMimeType: 'image/png',
          attachmentViewMode: once ? 'view_once' : 'timed',
          attachmentViewSeconds: once ? 0 : 10,
        ),
        isOutgoing: false,
        onReply: () {},
        onReact: (_) {},
        onDelete: () {},
        onForward: () {},
        onLoadAttachment: (_) => load(),
        onBeginEphemeralView: (_) async => DateTime.now().subtract(age),
        onFinishEphemeralView: (_) async {
          finish();
        },
      ),
    ),
  ));
  await tester.tap(find.textContaining('Tap to view'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

void main() {
  testWidgets('elapsed timed media never opens after a delayed check',
      (tester) async {
    var finishes = 0;
    await _open(tester,
        age: const Duration(seconds: 11),
        load: () async => _pixel(),
        finish: () => finishes++);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('This media is no longer available'), findsOneWidget);
    expect(finishes, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the final fraction of a second is displayed and closes once',
      (tester) async {
    var finishes = 0;
    await _open(tester,
        age: const Duration(milliseconds: 9100),
        load: () async => _pixel(),
        finish: () => finishes++);
    expect(find.text('1s'), findsOneWidget);
    expect(finishes, 0);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(MessageBubble), findsOneWidget);
    expect(finishes, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a view-once check finishing in the background stays hidden',
      (tester) async {
    var finishes = 0;
    final pending = Completer<Uint8List>();
    await _open(tester,
        once: true, load: () => pending.future, finish: () => finishes++);
    try {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      pending.complete(_pixel());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('This media is no longer available'), findsOneWidget);
      expect(finishes, 1);
      expect(tester.takeException(), isNull);
    } finally {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
    }
  });
}
