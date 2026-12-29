import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:stellar_ecc/presentation/screens/security/contact_qr_scanner.dart';

void main() {
  testWidgets(
      'unsupported devices keep the camera off and offer manual comparison',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: ContactQrScanner()));
    expect(find.byType(MobileScanner), findsNothing);
    expect(find.textContaining('compare the safety number'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  for (final granted in [false, true]) {
    testWidgets('contact QR scanner with camera permission granted = $granted',
        (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = 'dev.steenbakker.mobile_scanner/scanner';
      final methods = <String>[];
      messenger.setMockMethodCallHandler(
          const MethodChannel('$channel/event'), (call) async => null);
      messenger.setMockMethodCallHandler(const MethodChannel('$channel/method'),
          (call) async {
        methods.add(call.method);
        switch (call.method) {
          case 'state':
            return 2;
          case 'request':
            return granted;
          case 'start':
            expect((call.arguments as Map)['returnImage'], isFalse);
            return {
              'textureId': 1,
              'size': {'width': 640.0, 'height': 480.0},
            };
          default:
            return null;
        }
      });
      final results = <String?>[];
      await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => TextButton(
                  onPressed: () async {
                    results.add(await Navigator.of(context).push<String>(
                        MaterialPageRoute(
                            builder: (_) => const ContactQrScanner())));
                  },
                  child: const Text('Open'),
                )),
      ));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      if (!granted) {
        expect(methods, isNot(contains('start')));
        expect(
            find.textContaining('compare the safety number'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(results, [null]);
        return;
      }
      final detect =
          tester.widget<MobileScanner>(find.byType(MobileScanner)).onDetect!;
      const qr = Barcode(format: BarcodeFormat.qrCode, rawValue: 'untrusted');
      detect(const BarcodeCapture(barcodes: [Barcode(rawValue: 'other')]));
      detect(const BarcodeCapture(barcodes: [qr, qr]));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      detect(const BarcodeCapture(barcodes: [qr]));
      await tester.pump();
      expect(results, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      detect(const BarcodeCapture(barcodes: [qr]));
      detect(const BarcodeCapture(barcodes: [qr]));
      await tester.pumpAndSettle();
      expect(results, ['untrusted']);
      expect(methods, contains('stop'));
      expect(find.text('Open'), findsOneWidget);
    }, variant: const TargetPlatformVariant({TargetPlatform.android}));
  }
}
