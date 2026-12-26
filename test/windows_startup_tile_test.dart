import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/presentation/screens/settings/windows_startup_tile.dart';

void main() {
  const channel = MethodChannel('ecc.stellar.app/windows_window');
  testWidgets('login is opt-in, reversible and reflects failed updates', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final requests = <bool>[];
    var fail = false;
    messenger.setMockMethodCallHandler(channel, (request) async {
      if (request.method == 'getStartAtLogin') return false;
      expect(request.method, 'setStartAtLogin');
      requests.add(request.arguments as bool);
      if (fail) throw PlatformException(code: 'STARTUP_FAILED');
      return request.arguments;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: WindowsStartupTile())));
    await tester.pumpAndSettle();
    final tile = find.byType(SwitchListTile);
    bool enabled() => tester.widget<SwitchListTile>(tile).value;
    expect(enabled(), isFalse);
    expect(requests, isEmpty);
    for (final value in [true, false]) {
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(enabled(), value);
    }
    fail = true;
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(enabled(), isFalse);
    expect(find.text('Could not access Windows startup settings.'), findsOneWidget);
    expect(requests, [true, false, true]);
  });
}
