part of 'main.dart';

// Drive the actual Flutter callbacks in Android, with the same local repository.
// Check both the mounted message widget and laid-out text inside the viewport.
Iterable<Element> mountedElements() {
  final out=<Element>[];
  void visit(Element e) {
    out.add(e);
    e.visitChildElements(visit);
  }
  visit(WidgetsBinding.instance.rootElement!);
  return out;
}

Iterable<T> widgetsOf<T extends Widget>() =>
    mountedElements().map((e)=>e.widget).whereType<T>();

bool painted(String body) {
  for (final e in mountedElements()) {
    final w=e.widget;
    if (w is! RichText || !w.text.toPlainText().contains(body)) continue;
    final box=e.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) continue;
    final view=View.of(e);
    final area=Offset.zero & (view.physicalSize / view.devicePixelRatio);
    final bounds=box.localToGlobal(Offset.zero) & box.size;
    if (area.overlaps(bounds)) return true;
  }
  return false;
}

MessageBubble bubble(String id)=>widgetsOf<MessageBubble>().firstWhere((b)=>b.message.messageId==id);
bool present(String id)=>widgetsOf<MessageBubble>().any((b)=>b.message.messageId==id);
IconButton searchToggle()=>widgetsOf<IconButton>().firstWhere((b)=>b.tooltip=='Search messages');
Future<void> settle([int ms=900]) async {
  await Future<void>.delayed(Duration(milliseconds:ms));
  await WidgetsBinding.instance.endOfFrame;
}
Future<void> searchFor(String q) async {
  final input=widgetsOf<TextField>().firstWhere((f)=>f.decoration?.hintText=='Search messages');
  input.controller!.text=q;
  input.onChanged!(q);
  FocusManager.instance.primaryFocus?.unfocus();
  await settle(1150);
}

Future<void> probeChatUi() async {
  await db.chatDao.insert(chatId:'screen',chatType:'direct',displayName:'QA',
    defaultTtlSec:0,peerName:'bobui',peerDeviceId:1);
  await add('screen','keep',body:'stable control',sender:'alice');
  await add('screen','uidelete',body:'sample remove',sender:'alice');
  await add('screen','uittl',body:'sample timer',sender:'alice',ttl:18);
  final offline=_Relay();
  runApp(ProviderScope(overrides:[
    databaseProvider.overrideWithValue(db),
    relayClientProvider.overrideWithValue(offline),
    chatRepositoryProvider.overrideWithValue(chat),
    localNicknameProvider.overrideWith((_)=>LocalNicknameController(PlatformKeyStore(),offline)..restoreBackgroundIdentity('alice')),
    blockedUsersProvider.overrideWith((_)async=><String>{}),
    profilePhotoBytesProvider.overrideWith((_,name)async=>null),
  ],child:MaterialApp(theme:StellarTheme.dark(),locale:const Locale('en'),
        localizationsDelegates:const [AppLocalizations.delegate],
        home:const ChatScreen(chatId:'screen'))));
  await settle(1950);
  stage='initial_chat';
  check('ui_stable_control',true,painted('stable control'));
  check('ui_initial_rows',3,widgetsOf<MessageBubble>().length);
  searchToggle().onPressed!();
  await settle();
  stage='ui_filter';
  await searchFor('sample');
  check('ui_non_match_hidden',false,present('keep'));
  check('ui_search_rows',2,widgetsOf<MessageBubble>().length);
  check('ui_timer_painted',true,painted('sample timer'));
  check('ui_delete_painted',true,painted('sample remove'));
  final expiry=bubble('uittl').message.expiresAt;
  check('ui_timer_not_expired',true,expiry.isAfter(DateTime.now()));
  stage='ui_delete';
  bubble('uidelete').onDelete();
  await settle(1300);
  Future<int> matches() async => (await chat.searchChatMessages(chatId:'screen',query:'sample')).length;
  check('ui_delete_db',true,await db.messageDao.byId('uidelete')==null);
  check('ui_search_after_delete_db',1,await matches());
  check('ui_search_after_delete_widget',false,present('uidelete'));
  check('ui_search_after_delete_text',false,painted('sample remove'));
  stage='ui_expiry';
  await settle(expiry.difference(DateTime.now()).inMilliseconds.clamp(0,18000).toInt()+1700);
  await ExpirySweeper(db,mediaService:files).sweepOnce();
  await settle(1000);
  check('ui_ttl_db',true,await db.messageDao.byId('uittl')==null);
  check('ui_search_after_ttl_db',0,await matches());
  check('ui_search_after_ttl_widget',false,present('uittl'));
  check('ui_search_after_ttl_text',false,painted('sample timer'));
  await searchFor('sample ');
  check('ui_requery_clears',true,!painted('sample remove')&&!painted('sample timer'));
  searchToggle().onPressed!();
  await settle();
  check('ui_closed_control',true,painted('stable control'));
  // A new message, a new draft, and no search open during this control.
  stage='ui_reply';
  await add('screen','quoted',body:'quoted text',sender:'alice',ttl:8);
  final container=ProviderScope.containerOf(mountedElements().firstWhere((e)=>e.widget is ChatScreen),listen:false);
  container.invalidate(chatMessagesProvider('screen'));
  await settle(1000);
  final quoted=bubble('quoted').message.expiresAt;
  bubble('quoted').onReply();
  await settle(600);
  check('ui_quote_before',true,painted('quoted text')&&present('quoted'));
  await settle(quoted.difference(DateTime.now()).inMilliseconds.clamp(0,8000).toInt()+1600);
  await ExpirySweeper(db,mediaService:files).sweepOnce();
  await settle(1100);
  check('ui_quote_db',true,await db.messageDao.byId('quoted')==null);
  check('ui_quote_bubble_after',false,present('quoted'));
  check('ui_quote_text_after',false,painted('quoted text'));
  runApp(const SizedBox.shrink());
  await settle(500);
}
