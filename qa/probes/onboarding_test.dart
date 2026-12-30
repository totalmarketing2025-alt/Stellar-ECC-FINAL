import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/theme/stellar_theme.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/welcome_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/choose_nickname_screen.dart';
import 'package:stellar_ecc/presentation/screens/onboarding/recovery_restore_screen.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';

class _Keys extends Fake implements PlatformKeyStore {}
class _Relay extends Fake implements RelayClient {}

Future<void> mount(WidgetTester t, Widget w, String lang,
  {Size size=const Size(390,844), double factor=1}) async {
  t.view.devicePixelRatio=1;
  t.view.physicalSize=size;
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  await t.pumpWidget(ProviderScope(
    overrides:[localNicknameProvider.overrideWith((_)=>LocalNicknameController(_Keys(),_Relay()))],
    child: MaterialApp(
      theme:StellarTheme.dark(),
      locale:Locale(lang),
      supportedLocales:AppLocalizations.supportedLocales,
      localizationsDelegates: const [AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate, GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate],
      builder:(c, child)=>MediaQuery(data:MediaQuery.of(c).copyWith(
        textScaler:TextScaler.linear(factor)),child:child!),
      home:w)));
  await t.pump();
  await t.pump(const Duration(milliseconds:350));
}
void main() {
  for (final lang in ['en','mk','sq']) {
    testWidgets('UI01 welcome standard phone $lang',(t)async{
      await mount(t,const WelcomeScreen(),lang);
      expect(find.text({'en':'Get Started','mk':'Започни','sq':'Fillo'}[lang]!),findsOneWidget);
      await t.drag(find.byType(PageView),const Offset(-340,0));
      await t.pumpAndSettle();
      expect(find.byType(ElevatedButton).hitTestable(),findsOneWidget);
    });
    testWidgets('UI02 restore with no file $lang',(t)async{
      await mount(t,const RecoveryRestoreScreen(),lang);
      await t.tap(find.text({'en':'Restore','mk':'Обнови','sq':'Rikupero'}[lang]!));
      await t.pump();
      await t.pump(const Duration(milliseconds:350));
      expect(find.text({'en':'Select a recovery file first.',
         'mk':'Прво избери датотека за обновување.','sq':'Zgjidh fillimisht një skedar rikuperimi.'}[lang]!),findsOneWidget);
    });
    testWidgets('UI03 minimum nickname length and localization $lang',(t)async{
      await mount(t,const ChooseNicknameScreen(),lang);
      final button=find.text({'en':'Continue','mk':'Продолжи','sq':'Vazhdo'}[lang]!);
      expect(button,findsOneWidget);
      await t.enterText(find.byType(TextField),'ab');
      await t.tap(button);
      await t.pumpAndSettle();
      final title=find.text('Choose your @nickname').evaluate().length;
      final err=find.text('Nickname must contain at least 3 characters.').evaluate().length;
      final hasError=t.widget<TextField>(find.byType(TextField)).decoration!.errorText!=null;
      expect(hasError,isTrue);
      expect([title,err],lang=='en' ? [1,1] : [0,0],
        reason:'English heading and English validation count after a localized submit');
    });
    for(final screen in [const Size(320,568),const Size(780,360)]){
      testWidgets('UI04 welcome ${screen.width}x${screen.height} $lang',(t)async{
        await mount(t,const WelcomeScreen(),lang,size:screen);
        expect(find.byType(ElevatedButton).hitTestable(),findsOneWidget);
      });
    }
    testWidgets('UI05 welcome narrow phone with large text $lang',(t)async{
      await mount(t,const WelcomeScreen(),lang,size:const Size(320,568),factor:1.6);
      expect(find.byType(ElevatedButton).hitTestable(),findsOneWidget);
    });
  }
}
