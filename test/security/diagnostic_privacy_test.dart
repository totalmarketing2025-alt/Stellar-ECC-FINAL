import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _android = 'android/app/src/main/kotlin/ecc/stellar/app';

void main() {
  test('Dart diagnostics use constant event codes only in debug builds', () {
    final sink = File('lib/core/security/debug_event.dart');
    expect(sink.readAsStringSync(), contains('if (kDebugMode) debugPrint('));
    _checkDiagnostics(
      root: Directory('lib'),
      extension: '.dart',
      sink: sink,
      forbidden: RegExp(
        r'\b(?:print|debugPrint|debugPrintSynchronously|debugPrintThrottled|developer\.log)\s*\(|dart:developer|\b(?:stdout|stderr)\.',
      ),
      literal: RegExp(r"debugEvent\('[A-Z][A-Z_0-9]*'\)"),
    );
  });

  test('Android diagnostics keep details and errors out of Logcat', () {
    final sink = File('$_android/DebugEvent.kt');
    expect(sink.readAsStringSync(), contains('if (BuildConfig.DEBUG) Log.d('));
    _checkDiagnostics(
      root: Directory(_android),
      extension: '.kt',
      sink: sink,
      forbidden: RegExp(r'\bLog\.\w+\s*\(|\b(?:println|printStackTrace)\s*\('),
      literal: RegExp(r'debugEvent\("[A-Z][A-Z_0-9]*"\)'),
    );
  });

  test('public call cards and locked incoming UI omit the caller name', () {
    String read(String name) =>
        File('$_android/calls/$name.kt').readAsStringSync();
    final incoming = read('StellarIncomingCallNotification');
    final active = read('StellarCallForegroundService');
    for (final source in [incoming, active]) {
      expect(source, contains('VISIBILITY_PRIVATE'));
      expect(source, contains('.setPublicVersion(publicCard)'));
    }
    expect(
        incoming, contains('val publicCard = callCard(genericName).build()'));
    expect(incoming,
        contains('val genericName = context.getString(R.string.app_name)'));
    final card =
        incoming.split('fun callCard(').last.split('return builder').first;
    expect(card, isNot(contains('remoteNickname')));
    expect(card, contains('answerPending'));
    expect(card, contains('rejectPending'));
    final ongoing =
        active.split('val publicCard =').last.split('.build()').first;
    expect(ongoing, isNot(contains('remoteNickname')));
    final screen = read('StellarIncomingCallActivity');
    expect(screen, contains('keyguard?.isKeyguardLocked == false'));
    expect(screen, contains('title.text = label'));
    expect(screen, contains('avatar.text = label.trim()'));
    expect(screen, contains('FLAG_SECURE'));
  });
}

void _checkDiagnostics({
  required Directory root,
  required String extension,
  required File sink,
  required RegExp forbidden,
  required RegExp literal,
}) {
  final event = RegExp(r'\bdebugEvent\s*\(');
  var checked = 0;
  for (final file in root.listSync(recursive: true).whereType<File>()) {
    if (!file.path.endsWith(extension) || file.uri == sink.uri) continue;
    final source = file.readAsStringSync();
    expect(source, isNot(matches(forbidden)), reason: file.path);
    for (final use in event.allMatches(source)) {
      expect(literal.matchAsPrefix(source, use.start), isNotNull,
          reason: 'Expected a fixed diagnostic code in ${file.path}');
      checked++;
    }
  }
  expect(checked, greaterThan(0));
}
