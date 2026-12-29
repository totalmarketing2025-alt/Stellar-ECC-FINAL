import 'package:flutter/material.dart';

import '../../../core/calls/call_compatibility.dart';

String callSetupMessage(BuildContext context, CallSetupIssue issue) {
  final language = Localizations.localeOf(context).languageCode;
  return switch (issue) {
    CallSetupIssue.update => switch (language) {
        'mk' =>
          'За шифриран повик сите учесници треба да го ажурираат и отворат Stellar 0.2.0 или понова верзија. Пораките остануваат достапни.',
        'sq' =>
          'Për thirrje të enkriptuar, të gjithë duhet të përditësojnë dhe hapin Stellar 0.2.0 ose më të ri. Mesazhet janë ende në dispozicion.',
        'ru' =>
          'Для зашифрованного звонка всем участникам нужно обновить и открыть Stellar 0.2.0 или новее. Сообщения доступны.',
        _ =>
          'For encrypted calls, everyone needs to update and open Stellar 0.2.0 or later. Messaging is still available.',
      },
    CallSetupIssue.verify => switch (language) {
        'mk' =>
          'Се промени клучот на контакт. Споредете го безбедносниот број пред да се јавите.',
        'sq' =>
          'Çelësi i një kontakti ka ndryshuar. Krahasoni numrin e sigurisë para thirrjes.',
        'ru' =>
          'Ключ контакта изменился. Сравните номер безопасности перед звонком.',
        _ => 'A contact’s key changed. Compare safety numbers before calling.',
      },
    CallSetupIssue.retry => switch (language) {
        'mk' =>
          'Не успеа проверката за шифриран повик. Проверете ја врската, отворете го Stellar на сите уреди и обидете се повторно.',
        'sq' =>
          'Verifikimi i thirrjes së enkriptuar dështoi. Kontrolloni lidhjen, hapni Stellar në të gjitha pajisjet dhe provoni përsëri.',
        'ru' =>
          'Не удалось проверить поддержку защищённого звонка. Проверьте соединение, откройте Stellar на всех устройствах и повторите попытку.',
        _ =>
          'Could not check encrypted calling. Check your connection, open Stellar on all devices and try again.',
      },
    CallSetupIssue.blocked => switch (language) {
        'mk' => 'Во повикот има блокиран контакт.',
        'sq' => 'Thirrja përfshin një kontakt të bllokuar.',
        'ru' => 'В звонке есть заблокированный контакт.',
        _ => 'This call includes a blocked contact.',
      },
  };
}

/// Kept on screen until dismissed, even if a directory request was slow.
class CallSetupNotice extends StatelessWidget {
  const CallSetupNotice(
      {super.key, required this.issue, required this.onClose});
  final CallSetupIssue issue;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xff101220),
        body: SafeArea(
            child: Center(
                child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.phone_disabled_outlined,
                  color: Colors.white70, size: 42),
              const SizedBox(height: 20),
              Text(callSetupMessage(context, issue),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 17, height: 1.4)),
              const SizedBox(height: 24),
              FilledButton(
                  onPressed: onClose,
                  child: Text(MaterialLocalizations.of(context).okButtonLabel)),
            ]),
          ),
        ))),
      );
}
