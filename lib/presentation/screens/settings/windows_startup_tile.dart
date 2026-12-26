import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme/stellar_theme.dart';

/// HKCU is the single source of truth; opening Settings never changes it.
class WindowsStartupTile extends StatefulWidget {
  const WindowsStartupTile({super.key});

  @override
  State<WindowsStartupTile> createState() => _WindowsStartupTileState();
}

class _WindowsStartupTileState extends State<WindowsStartupTile>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('ecc.stellar.app/windows_window');
  bool? _enabled;
  bool _busy = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _update();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _update();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _update([bool? requested]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final value = await _channel.invokeMethod<bool>(
        requested == null ? 'getStartAtLogin' : 'setStartAtLogin',
        requested,
      );
      if (!mounted) return;
      if (value != null) _enabled = value;
      _error = value == null || (requested != null && requested != value);
    } on PlatformException {
      _error = true;
    } on MissingPluginException {
      _error = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final language = Localizations.localeOf(context).languageCode;
    final (title, detail, failure) = switch (language) {
      'mk' => (
          'Стартувај со Windows',
          'По најавување, Stellar ќе работи во системската лента. За целосно исклучување избери „Излез“.',
          'Не успеа пристапот до поставките за стартување.',
        ),
      'sq' => (
          'Nis me Windows',
          'Pas hyrjes, Stellar qëndron në zonën e njoftimeve. Zgjidh “Dil” për ta mbyllur.',
          'Nuk mund të hapen cilësimet e nisjes.',
        ),
      'ru' => (
          'Запускать вместе с Windows',
          'После входа Stellar работает в области уведомлений. Для закрытия выберите «Выход».',
          'Не удалось получить доступ к настройкам запуска.',
        ),
      _ => (
          'Start with Windows',
          'Start in the system tray when you sign in. Choose Exit from the tray to quit Stellar.',
          'Could not access Windows startup settings.',
        ),
    };
    return SwitchListTile(
      secondary: const Icon(Icons.desktop_windows, color: StellarColors.accentBlue),
      activeColor: StellarColors.accentBlue,
      title: Text(title),
      subtitle: Text(_error ? failure : detail),
      value: _enabled ?? false,
      onChanged: _busy || _enabled == null ? null : _update,
    );
  }
}
