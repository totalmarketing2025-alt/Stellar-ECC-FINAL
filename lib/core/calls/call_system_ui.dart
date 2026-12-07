import 'dart:io';

import 'package:flutter/services.dart';

/// Keeps call routes immersive without leaking hidden system bars to other screens.
abstract final class CallSystemUi {
  static int _activeCallScreens = 0;
  static Future<void> _pendingChange = Future<void>.value();

  static void enter() {
    if (!Platform.isAndroid) return;
    _activeCallScreens++;
    _enqueue(() => SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.immersiveSticky,
        ));
  }

  static void leave() {
    if (!Platform.isAndroid || _activeCallScreens == 0) return;
    _activeCallScreens--;
    if (_activeCallScreens == 0) {
      _enqueue(() => SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.manual,
            overlays: SystemUiOverlay.values,
          ));
    }
  }

  static void _enqueue(Future<void> Function() change) {
    _pendingChange = _pendingChange.then((_) async {
      try {
        await change();
      } catch (_) {
        // A missing platform channel must not interrupt call teardown.
      }
    });
  }
}
