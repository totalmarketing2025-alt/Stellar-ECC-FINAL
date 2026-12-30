part of 'main.dart';

class _LocalStories extends _Fixture implements StoriesService {
  final opened=<String>[];
  final removals=<String>[];
  final pending=Completer<void>();
  final image=base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGOQMwiAIwbiOAD91Anhy7JahQAAAABJRU5ErkJggg==');
  @override
  Future<Uint8List> openMedia({required String nickname,required StellarStory story}) async {
    opened.add(story.id);
    return image;
  }
  @override
  Future<void> delete({required String nickname,required String storyId}) {
    removals.add(storyId);
    return pending.future;
  }
}

Future<void> probeFollowup() async {
  stage='delayed_storage';
  await add('files','delay',ttl:8);
  await add('group','g_old',ttl:5);
  final deadline=(await db.messageDao.byId('delay'))!['expires_at'] as int;
  await settle(3500);
  final id=await files.storeAttachment(rawBytes:Uint8List.fromList([3,4,5,6]),
    messageId:'delay',mimeType:'application/octet-stream',ttlSeconds:8);
  final blob=(await db.mediaBlobDao.byId(id))!;
  final file=File(blob['file_path'] as String);
  check('delay_initial',true,await file.exists());
  check('delay_shared_deadline',0,(blob['expires_at'] as int)-deadline);
  await settle((deadline*1000-DateTime.now().millisecondsSinceEpoch).clamp(0,8000).toInt()+400);
  final sw=ExpirySweeper(db,mediaService:files);
  await sw.sweepOnce();
  check('delay_message_gone',true,await db.messageDao.byId('delay')==null);
  check('delay_blob_gone',true,await db.mediaBlobDao.byId(id)==null);
  await settle(5200);
  await sw.sweepOnce();
  check('delay_after_both_deadlines_file',false,await file.exists());
  stage='draft_save';
  for(final entry in {'receipts':'expired','group':'g_old'}.entries){
    String outcome='no_error';
    try {
      await chat.sendDirectMessage(chatId:entry.key,plaintext:'local draft',ttlSeconds:60,replyToId:entry.value)
        .timeout(const Duration(seconds:3));
    } on SqliteException catch(e) {
      outcome='sqlite_${e.extendedResultCode}';
    } catch(e) {outcome=e.runtimeType.toString();}
    final persisted=(await chat.searchChatMessages(chatId:entry.key,query:'local draft')).isNotEmpty;
    check('reply_send_${entry.key}_stored','local_row',persisted?'local_row':outcome);
  }
  stage='viewer';
  final service=_LocalStories();
  final nav=GlobalKey<NavigatorState>();
  final now=DateTime.now().millisecondsSinceEpoch;
  final items=[for(final i in [1,2]) StellarStory(id:'s$i',owner:'alice',mediaType:'image',
    durationMs:0,createdAt:now-100+i,expiresAt:now+3600000,mediaSize:service.image.length,
    reactionCounts:const <String,int>{},videoExtension:'')];
  runApp(ProviderScope(overrides:[
    localNicknameProvider.overrideWith((_)=>LocalNicknameController(PlatformKeyStore(),_Relay())..restoreBackgroundIdentity('alice')),
    storiesServiceProvider.overrideWithValue(service),
  ],child:MaterialApp(theme:StellarTheme.dark(),locale:const Locale('en'),
     localizationsDelegates:const [AppLocalizations.delegate],
     navigatorKey:nav,home:const Scaffold(body:Text('home control')))));
  await settle(600);
  void openViewer()=>nav.currentState!.push(MaterialPageRoute<void>(builder:(_)=>StoryViewerScreen(stories:items)));
  void press(IconData i)=>widgetsOf<IconButton>().firstWhere((b)=>b.icon is Icon && (b.icon as Icon).icon==i).onPressed?.call();
  bool frame()=>widgetsOf<RawImage>().any((w)=>w.image?.width==4);
  openViewer();
  await settle(1150);
  check('image_loaded',true,frame());
  press(Icons.delete_outline);
  await settle(180);
  press(Icons.delete_outline);
  check('image_delete_single_request',1,service.removals.length);
  press(Icons.chevron_right);
  await settle(1100);
  check('image_next',true,frame()&&service.opened.join(',')=='s1,s2');
  check('image_only_first_deleted',true,service.removals.toSet().join(',')=='s1');
  service.pending.complete();
  await settle(1300);
  check('image_second_stays_open',true,frame()&&widgetsOf<StoryViewerScreen>().isNotEmpty);
  runApp(const SizedBox.shrink());
  await settle(500);
  stage='pdf_recovery';
  final previous=FlutterError.onError;
  final overflow=<int>[];
  FlutterError.onError=(d){
    final m=RegExp(r'overflowed by ([0-9]+)').firstMatch(d.exceptionAsString());
    if(m!=null){overflow.add(int.parse(m[1]!));}else{previous?.call(d);}
  };
  try{
    var reads=0;
    Future<void> pdf(String blob,double scale) async {
      final time=DateTime.now();
      runApp(MaterialApp(theme:StellarTheme.dark(),locale:const Locale('en'),
       localizationsDelegates:const [AppLocalizations.delegate],
       home:Scaffold(body:Builder(builder:(c)=>MediaQuery(data:MediaQuery.of(c).copyWith(textScaler:TextScaler.linear(scale)),
        child:MessageBubble(message:Message(messageId:'doc1',chatId:'files',senderId:'bob',bodyPlaintext:'',
         sentAt:time,expiresAt:time.add(const Duration(hours:1)),mediaBlobId:blob,mediaMimeType:'application/pdf'),
         isOutgoing:false,onReply:(){},onReact:(_){},onDelete:(){},onForward:(){},
         onLoadAttachment:(_)async{
           if(++reads==1)throw StateError('synthetic error');
           return Uint8List.fromList([37,80,68,70]);
         },
         onBeginEphemeralView:(_)async=>null,onFinishEphemeralView:(_)async{}))))));
      await settle(700);
    }
    await pdf('one',1);
    check('pdf_initial_error',true,painted('Attachment unavailable'));
    await pdf('one',1);
    check('pdf_reads_after_rebuild',2,reads);
    check('pdf_retry',true,widgetsOf<Icon>().any((i)=>i.icon==Icons.download));
    await pdf('two',1);
    check('pdf_replacement',true,widgetsOf<Icon>().any((i)=>i.icon==Icons.download));
    check('pdf_overflow_1x',0,overflow.isEmpty?0:overflow.first);
    overflow.clear();
    await pdf('two',2);
    check('pdf_overflow_2x',0,overflow.isEmpty?0:overflow.first);
    runApp(const SizedBox.shrink());
    await settle(400);
  }finally{FlutterError.onError=previous;}
}
