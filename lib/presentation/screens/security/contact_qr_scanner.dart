import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../l10n/stellar_translations.dart';

/// Returns untrusted QR text to the contact screen. Only that screen can
/// compare it with the selected contact's keys and confirm a verification.
class ContactQrScanner extends StatefulWidget {
  const ContactQrScanner({super.key});

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  State<ContactQrScanner> createState() => _ContactQrScannerState();
}

class _ContactQrScannerState extends State<ContactQrScanner> {
  bool _finished = false;

  void _onDetect(BarcodeCapture capture) {
    if (!mounted ||
        _finished ||
        ModalRoute.of(context)?.isCurrent != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        capture.barcodes.length != 1) {
      return;
    }
    final barcode = capture.barcodes.single;
    final text = barcode.rawValue;
    if (barcode.format != BarcodeFormat.qrCode ||
        text == null ||
        text.isEmpty) {
      return;
    }
    _finished = true;
    Navigator.of(context).pop<String>(text);
  }

  Widget _fallback(BuildContext context) {
    final message = stellarText(context,
        'Camera unavailable. Go back and compare the safety number with your contact.');
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Text(message, textAlign: TextAlign.center),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final current = ModalRoute.of(context)?.isCurrent == true;
    return Scaffold(
      appBar: AppBar(title: Text(stellarText(context, 'Scan Code'))),
      body: SafeArea(
        child: !ContactQrScanner.supported
            ? _fallback(context)
            : !current || _finished
                ? const SizedBox.shrink()
                // The plugin owns the controller and pauses it when inactive.
                // Its default scan mode does not return camera images to Dart.
                : MobileScanner(
                    onDetect: _onDetect,
                    errorBuilder: (context, error, child) => _fallback(context),
                  ),
      ),
    );
  }
}
