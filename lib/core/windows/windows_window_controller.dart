import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Controls the native Windows application window without changing mobile UI.
class WindowsWindowController {
  WindowsWindowController._();

  static final WindowsWindowController instance = WindowsWindowController._();

  static const MethodChannel _channel =
      MethodChannel('ecc.stellar.app/windows_window');

  final ValueNotifier<bool> isFullScreen = ValueNotifier<bool>(false);

  Future<bool> isInTray() async {
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>('isInTray') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> refresh() async {
    if (!Platform.isWindows) return;
    try {
      isFullScreen.value =
          await _channel.invokeMethod<bool>('isFullScreen') ?? false;
    } on MissingPluginException {
      // The method channel is only registered in the Windows runner.
    } on PlatformException {
      // Keep the current UI state if the native window is not ready yet.
    }
  }

  Future<void> toggleFullScreen() async {
    if (!Platform.isWindows) return;
    try {
      final nextState = await _channel.invokeMethod<bool>('toggleFullScreen');
      if (nextState != null) isFullScreen.value = nextState;
    } on MissingPluginException {
      // Keep the app usable if a custom runner omitted the window channel.
    } on PlatformException {
      // Failed window changes leave the state at the last confirmed value.
    }
  }
}
