import 'package:flutter/material.dart';

import '../../core/calls/call_privacy.dart';

class CallPrivacySettings extends StatefulWidget {
  const CallPrivacySettings({super.key, this.privacy});

  final CallPrivacy? privacy;

  @override
  State<CallPrivacySettings> createState() => _CallPrivacySettingsState();
}

class _CallPrivacySettingsState extends State<CallPrivacySettings> {
  late final _privacy = widget.privacy ?? CallPrivacy();
  bool? _enabled;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    bool? enabled;
    try {
      enabled = await _privacy.readEnabled();
    } catch (_) {
      // Do not present an unreadable preference as disabled.
    }
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _busy = false;
    });
  }

  Future<void> _toggle(bool enabled) async {
    setState(() => _busy = true);
    try {
      await _privacy.setEnabled(enabled);
      if (!mounted) return;
      setState(() {
        _enabled = enabled;
        _busy = false;
      });
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_labels.error)),
      );
      await _load();
    }
  }

  ({String title, String detail, String error}) get _labels =>
      switch (Localizations.localeOf(context).languageCode) {
        'mk' => (
            title: 'Сокриј ја мојата IP-адреса при повици',
            detail:
                'За идните лични и групни повици е потребен посреднички сервер. Тој ја гледа твојата IP-адреса, а другите учесници не ја гледаат. Квалитетот може да се намали.',
            error:
                'Поставката за приватност на повиците е недостапна. Обиди се повторно.',
          ),
        'sq' => (
            title: 'Fshih adresën time IP gjatë thirrjeve',
            detail:
                'Thirrjet e ardhshme individuale dhe në grup kërkojnë një server ndërmjetës. Serveri e sheh adresën tënde IP, ndërsa pjesëmarrësit e tjerë nuk e shohin. Cilësia mund të ulet.',
            error:
                'Cilësimi i privatësisë së thirrjeve nuk është i disponueshëm. Provo përsëri.',
          ),
        'ru' => (
            title: 'Скрывать мой IP-адрес при звонках',
            detail:
                'Следующие личные и групповые звонки будут проходить только через сервер. Он видит ваш IP-адрес, а другие участники его не видят. Без сервера соединения не будет. Качество может снизиться.',
            error:
                'Настройка конфиденциальности звонков недоступна. Повторите попытку.',
          ),
        _ => (
            title: 'Hide my IP address in calls',
            detail:
                'Future one-to-one and group calls use a relay. The relay can see your IP address, but other participants cannot. Calls fail without a relay and quality may be lower.',
            error: 'Call privacy setting unavailable. Try again.',
          ),
      };

  @override
  Widget build(BuildContext context) {
    final labels = _labels;
    final enabled = _enabled;
    if (enabled == null) {
      return ListTile(
        title: Text(labels.title),
        subtitle: _busy ? const LinearProgressIndicator() : Text(labels.error),
        trailing: _busy ? null : const Icon(Icons.refresh),
        onTap: _busy
            ? null
            : () {
                setState(() => _busy = true);
                _load();
              },
      );
    }
    return SwitchListTile(
      title: Text(labels.title),
      subtitle: Text(labels.detail),
      value: enabled,
      onChanged: _busy ? null : _toggle,
    );
  }
}
