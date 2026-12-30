// Disposable Windows process-restart test adapted from the Android lifecycle
// fixture at 3f5e3083. No production entry point, authentication or transport.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart' as signal;
import 'package:path_provider/path_provider.dart';
import 'package:stellar_ecc/core/crypto/group_crypto.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/media/media_attachment_service.dart';
import 'package:stellar_ecc/core/moderation/moderation_client.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/expiry_sweeper.dart';
import 'package:stellar_ecc/core/stories/stories_service.dart';
import 'package:stellar_ecc/data/repositories/chat_repository.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/state/app_lock_controller.dart';

final checks = <String,bool>{};
late final Directory scratch;
late final SessionManager sessions;
late final StoriesService stories;
final keys = PlatformKeyStore();
final providers = ProviderContainer();
final lock = providers.read(appLockControllerProvider);
const bob = signal.SignalProtocolAddress('bob',1);
final picture = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');

abstract class _Fixture {
  @override
  dynamic noSuchMethod(Invocation call) {
    if (call.isSetter) return null;
    throw UnsupportedError('Unexpected external service request');
  }
}

class _Group extends _Fixture implements GroupCrypto {}
class _Relay extends _Fixture implements RelayClient {
  @override
  bool get isConnected => false;
  @override
  Stream<bool> get connectionStateChanges => const Stream<bool>.empty();
}
class _Directory extends _Fixture implements DirectoryClient {}


String stage = 'startup';
void check(String id, Object expected, Object actual) {
  if (checks.containsKey(id)) throw StateError('Duplicate test');
  checks[id] = expected == actual;
}

late final StellarDatabase db;
late final MediaAttachmentService files;
late final ChatRepository chat;
late final File marker;
final paths = <String,String>{};

Future<void> add(String room, String id, {
  String? body, String mode='normal', int ttl=0, int? token,
  String? reply, String sender='bob',
}) async {
  await db.messageDao.insert(
    messageId:id, chatId:room, senderId:sender, plaintext:body ?? id,
    ttlSeconds:ttl, attachmentViewMode:mode, replyToId:reply,
    attachmentViewSeconds:mode=='timed' ? 10 : 0,
    deliveryToken:token == null ? null : Uint8List.fromList(List.filled(16,token)),
  );
}

Future<void> attach(String id, String mode) async {
  await add('files',id,mode:mode);
  final blob = await files.storeAttachment(
    rawBytes:Uint8List.fromList([5,4,3,2,1]), messageId:id,
    mimeType:'application/octet-stream',ttlSeconds:0);
  final path = (await db.mediaBlobDao.byId(blob))!['file_path'] as String;
  paths[id]=path;
  check('stored_$id', true, await File(path).exists());
}

Future<bool> pin(String id) async {
  try {
    await db.messageDao.setMessagePinned(
      chatId:'pins',messageId:id,pinnedBy:'alice',pinned:true);
    return true;
  } on StateError {
    return false;
  }
}

Future<void> firstLaunch() async {
  await seedPrivateState();
  stage='seed';
  for (final room in ['files','receipts','pins','search','order','group']) {
    await db.chatDao.insert(chatId:room,chatType:room=='group'?'group':'direct',
      displayName:'QA $room',defaultTtlSec:0,
      peerName:room=='group'?null:'bob$room',peerDeviceId:room=='group'?null:1);
  }
  await db.chatDao.addGroupMember('group','alice');
  await db.chatDao.addGroupMember('group','bob');
  await add('group','kept');
  await db.reactionDao.add('kept','alice','👍');
  await seedHistory();
  stage='attachments';
  await attach('local','normal');
  await attach('once','view_once');
  await attach('closed','view_once');
  await attach('timed','timed');
  await attach('lasting','normal');
  await chat.deleteMessage('local');
  check('delete_local_message_row',true,await db.messageDao.byId('local')==null);
  check('delete_local_media_row',true,await db.mediaBlobDao.byMessageId('local')==null);
  check('delete_local_removes_file',false,await File(paths['local']!).exists());
  check('begin_closed',true,await chat.beginAttachmentView('closed') != null);
  await chat.finishAttachmentView('closed');
  check('closed_file_removed',false,await File(paths['closed']!).exists());
  check('view_once_initial',true,await chat.beginAttachmentView('once') != null);
  check('view_once_repeated',false,await chat.beginAttachmentView('once') != null);
  check('timed_opened',true,await chat.beginAttachmentView('timed') != null);
  final t = (await db.messageDao.byId('timed'))!;
  check('timed_deadline',10,(t['expires_at'] as int)-(t['attachment_view_opened_at'] as int));
  check('timed_deadlines_match',true,(await db.mediaBlobDao.byMessageId('timed'))!['expires_at']==t['expires_at']);
  stage='search';
  await add('search','mk',body:'СКОПЈЕ');
  await add('search','sq',body:'ËNDËRR');
  await add('search','en',body:'LONDON');
  for(final entry in {'mk':'СКОПЈЕ','sq':'ËNDËRR','en':'LONDON'}.entries) {
    check('search_exact_${entry.key}',1,
        (await chat.searchChatMessages(chatId:'search',query:entry.value)).length);
    check('search_fold_${entry.key}',1,
        (await chat.searchChatMessages(chatId:'search',query:entry.value.toLowerCase())).length);
  }
  stage='ordering';
  // Both messages share a second and their IDs sort opposite to arrival.
  final stamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (final id in ['z_first', 'a_second']) {
    await db.messageDao.insertHistoryMessage(
      messageId:id, chatId:'order', senderId:'bob', plaintext:id,
      sentAt:stamp, expiresAt:MessageDao.neverExpiresAt);
  }
  final recent = await chat.loadRecentMessages('order');
  check('same_second',true,recent.first.sentAt==recent.last.sentAt);
  check('newest_burst_at_end','a_second',recent.last.messageId);
  final summary = (await db.chatDao.all()).singleWhere((c)=>c['chat_id']=='order');
  check('newest_burst_preview','a_second',summary['last_message_preview'] as String);
  check('preview_matches_last_row',true,summary['last_message_preview']==recent.last.messageId);
  stage='receipts';
  await add('receipts','visible',token:1);
  await add('receipts','deleted',token:2);
  await db.messageDao.markDeletedForEveryone('deleted');
  await add('receipts','own',token:3,sender:'alice');
  await add('receipts','expired',token:4,ttl:5);
  await add('receipts','ttlreply',reply:'expired',sender:'alice');
  await add('pins','candidate');
  for (int n=0;n<5;n++) {
    await add('pins','pin$n',ttl:n==4?5:0);
    check('pin_initial_$n',true,await pin('pin$n'));
  }
  check('pin_sixth_rejected',false,await pin('candidate'));
  await marker.writeAsString(jsonEncode(paths),flush:true);
  // The Windows host kills this process without closing the database.
}

Future<void> afterForceStop() async {
  stage='reopen';
  final saved = jsonDecode(await marker.readAsString()) as Map<String,dynamic>;
  paths.addAll(saved.cast<String,String>());
  check('persisted_group_members',2,(await db.chatDao.groupMembers('group')).length);
  check('persisted_reactions',1,(await db.reactionDao.forMessage('kept')).length);
  final blob = (await db.mediaBlobDao.byMessageId('lasting'))!;
  final bytes = await files.loadAttachment(blob['blob_id'] as String,paths['lasting']!);
  check('file_roundtrip_after_restart',true,bytes.join(',')=='5,4,3,2,1');
  stage='before_sweep';
  // Observe the DAO between TTL and cleanup, then run the normal startup sweep.
  final inbox = (await db.chatDao.all(localNickname:'alice')).singleWhere((row)=>row['chat_id']=='receipts');
  check('unread_count',1,inbox['unread_count'] as int);
  check('expired_invisible',true,await db.messageDao.displayRow('receipts','expired')==null);
  final receipts = await db.messageDao.markChatRead(chatId:'receipts',localNickname:'alice');
  for (final id in ['visible','deleted','expired','own']) {
    check('receipt_$id',id=='visible',receipts.any((m)=>m['message_id']==id));
  }
  check('expired_pin_invisible',4,(await chat.loadRecentMessages('pins')).where((m)=>m.isPinned).length);
  check('pin_free_slot_immediate',true,await pin('candidate'));
  check('timed_cannot_reopen',true,await chat.beginAttachmentView('timed')==null);
  stage='startup_sweep';
  final sweeper=ExpirySweeper(db,mediaService:files);
  await db.messageDao.expireInterruptedViewOnce();
  await sweeper.sweepOnce();
  check('reply_survived',true,(await db.messageDao.byId('ttlreply'))?['body_plaintext']=='ttlreply');
  check('reply_unlinked',true,(await db.messageDao.byId('ttlreply'))?['reply_to_id']==null);
  check('expired_row_removed',true,await db.messageDao.byId('expired')==null);
  check('pin_free_slot_after_sweep',true,await pin('candidate'));
  for (final id in ['once','timed','closed','local']) {
    check('removed_file_after_restart_$id',false,await File(paths[id]!).exists());
    check('removed_row_after_restart_$id',true,await db.messageDao.byId(id)==null);
  }
  check('lasting_file_survived',true,await File(paths['lasting']!).exists());
  check('no_expired_rows',0,(await db.messageDao.expired()).length);
  await verifyHistory();
  await verifyPrivateState();
  await chat.dispose();
  db.close();
}

// Persist only the server's synthetic ciphertext and public metadata inside
// RUNNER_TEMP. Story keys stay in the native application key store.
class _LocalStore extends _Fixture implements ModerationClient {
  File get metadataFile => File('${scratch.path}/metadata.json');
  File get blob => File('${scratch.path}/story.enc');
  @override
  Future<void> createStory({required String nickname,required Map<String,dynamic> metadata,
    required Uint8List encryptedMedia}) async {
    final now=DateTime.now().millisecondsSinceEpoch;
    await blob.writeAsBytes(encryptedMedia,flush:true);
    await metadataFile.writeAsString(jsonEncode({
      'story_id':metadata['storyId'],'owner':nickname,'media_type':metadata['mediaType'],
      'duration_ms':metadata['durationMs'],'video_extension':metadata['videoExtension'],
      'media_size':metadata['mediaSize'],'created_at':now,'expires_at':now+86400000,
    }),flush:true);
  }
  @override
  Future<List<Map<String,dynamic>>> fetchStories({required String nickname}) async => [
    if(await metadataFile.exists()) jsonDecode(await metadataFile.readAsString()) as Map<String,dynamic>,
  ];
  @override
  Future<Uint8List> fetchStoryMedia({required String nickname,required String storyId}) =>
      blob.readAsBytes();
  @override
  Future<void> deleteStory({required String nickname,required String storyId}) async {
    await metadataFile.delete();
    await blob.delete();
  }
}

Future<void> seedPrivateState() async {
  stage='new_pin';
  check('lock_required_default',true,await lock.isPinRequiredOnOpen());
  await keys.setPin('304851');
  await lock.setPinRequiredOnOpen(false);
  check('lock_preference_off',false,await lock.isPinRequiredOnOpen());
  await lock.setPinRequiredOnOpen(true);
  check('failure_counter_first',1,await keys.incrementPinFailedAttempts());
  stage='local_session';
  final identity=signal.generateIdentityKeyPair();
  final signed=signal.generateSignedPreKey(identity,1);
  final pre=signal.generatePreKeys(1,1).first;
  await sessions.establishSession(bob,signal.PreKeyBundle(
    signal.generateRegistrationId(false),1,pre.id,pre.getKeyPair().publicKey,
    signed.id,signed.getKeyPair().publicKey,signed.signature,identity.getPublicKey()));
  check('session_seed',true,await sessions.hasSession(bob));
  stage='story_publish';
  await stories.publish(nickname:'alice',audience:['bob'],media:picture,mediaType:'image',durationMs:0);
  final item=(await stories.load(nickname:'alice')).single;
  check('story_size',picture.length+28,item.mediaSize);
  check('story_first_open',true,listEquals(picture,await stories.openMedia(nickname:'alice',story:item)));
  bool rejected=false;
  try {
    await stories.publish(nickname:'alice',audience:['bob'],media:picture,mediaType:'video',durationMs:15001);
  } on ArgumentError { rejected=true; }
  check('story_over_15_seconds_rejected',true,rejected);
}

Future<void> verifyPrivateState() async {
  stage='pin_after_restart';
  check('pin_retained',true,await keys.hasPin());
  check('pin_required',true,await lock.isPinRequiredOnOpen());
  check('wrong_pin_rejected',false,await keys.verifyPin('304850'));
  check('correct_pin_accepted',true,await keys.verifyPin('304851'));
  check('failure_counter_retained',1,await keys.getPinFailedAttempts());
  await keys.resetPinFailedAttempts();
  check('failure_counter_reset',0,await keys.getPinFailedAttempts());
  providers.read(isUnlockedProvider.notifier).state=true;
  lock.lock();
  check('relock',false,providers.read(isUnlockedProvider));
  stage='story_after_restart';
  check('session_retained',true,await sessions.hasSession(bob));
  final item=(await stories.load(nickname:'alice')).single;
  check('story_reopen',true,listEquals(picture,await stories.openMedia(nickname:'alice',story:item)));
  await stories.delete(nickname:'alice',storyId:item.id);
  check('story_removed',true,(await stories.load(nickname:'alice')).isEmpty);
  check('story_key_removed',true,await keys.readSecret('stellar_story_key_${item.id}')==null);
  providers.dispose();
}

Future<void> seedHistory() async {
  stage='history';
  await db.chatDao.setPinned('group',true);
  final messages=db.messageDao;
  final now=DateTime.now().millisecondsSinceEpoch~/1000;
  Future<bool> history(String id,{String? reply})=>messages.insertHistoryMessage(
      messageId:id,chatId:'group',senderId:'bob',plaintext:'history',sentAt:now-10,
      expiresAt:now+3600,replyToId:reply);
  await history('response',reply:'original');
  await history('original');
  check('history_duplicate_rejected',false,await history('original'));
  await messages.updateEditedMessage(messageId:'original',plaintext:'revised',revision:2);
  await messages.updateEditedMessage(messageId:'original',plaintext:'stale',revision:1);
  for(final id in ['queued','outdated']){
    await add('group',id,sender:'alice',ttl:id=='queued'?3600:5);
    await db.transportOutboxDao.enqueue(messageId:id,deliveryToken:Uint8List(16),
      recipientRoute:'bob',envelopeBytes:Uint8List(10),createdAt:now);
    check('pending_$id',true,db.transportOutboxDao.stillPending(id,message:true));
  }
}

Future<void> verifyHistory() async {
  stage='history_after_restart';
  check('chat_pinned',true,(await db.chatDao.byId('group'))!['pinned_at']!=null);
  check('history_reply_relinked',true,(await db.messageDao.byId('response'))!['reply_to_id']=='original');
  check('history_latest_revision',true,(await db.messageDao.byId('original'))!['body_plaintext']=='revised');
  check('search_after_restart',1,(await chat.searchChatMessages(chatId:'search',query:'скопје')).length);
  check('search_deleted_hidden',0,(await chat.searchChatMessages(chatId:'receipts',query:'deleted')).length);
  check('offline_queue_retained',true,db.transportOutboxDao.stillPending('queued',message:true));
  check('expired_queue_ineligible',false,db.transportOutboxDao.stillPending('outdated',message:true));
  check('expired_queue_discarded',true,(await db.transportOutboxDao.forMessageId('outdated')).isEmpty);
}

Future<void> main() async {
  final env=Platform.environment;
  if(!Platform.isWindows || env['GITHUB_ACTIONS']!='true' || env['RUNNER_ENVIRONMENT']!='github-hosted' ||
      !const ['seed','verify'].contains(env['QA_PHASE']) || env['QA_LOCAL_ROOT']==null) {
    exit(2);
  }
  final phase=env['QA_PHASE']!;
  scratch=Directory(env['QA_LOCAL_ROOT']!);
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home:Scaffold(body:Center(child:Text('Stellar offline storage test')))));
  String? error;
  try {
    stage='fresh_profile';
    marker=File('${scratch.path}/paths.json');
    final support=await getApplicationSupportDirectory();
    final database=File('${support.path}/stellar_ephemeral.sqlite');
    final restore=phase=='verify';
    if(await database.exists()!=restore || await marker.exists()!=restore || await keys.hasPin()!=restore){
      throw StateError('Unexpected Windows profile');
    }
    stage='open';
    db=await StellarDatabase.open();
    final identity=StellarIdentityKeyStore(db,keys);
    await identity.initializeIfAbsent();
    sessions=SessionManager(identityStore:identity,preKeyStore:StellarPreKeyStore(db),
      signedPreKeyStore:StellarSignedPreKeyStore(db),sessionStore:StellarSessionStore(db));
    final store=_LocalStore();
    stories=StoriesService(moderationClient:store,sessionManager:sessions,
      directoryClient:_Directory(),keyStore:keys);
    files=MediaAttachmentService(db:db,keyStore:keys);
    chat=ChatRepository(db:db,sessionManager:sessions,groupCrypto:_Group(),
      relayClient:_Relay(),directoryClient:_Directory(),localNickname:'alice',
      moderationClient:store,mediaService:files);
    if(restore){await afterForceStop();}else{await firstLaunch();}
  } catch(e,stack){
    final location=RegExp(r'[a-zA-Z_]+[.]dart:[0-9]+').allMatches(stack.toString())
        .take(4).map((m)=>m.group(0)).join(' ');
    error='$stage ${e.runtimeType} $location';
  }
  final temp=File('${scratch.path}/$phase.tmp');
  await temp.writeAsString(jsonEncode({'phase':phase,'checks':checks,'error':error}),flush:true);
  await temp.rename('${scratch.path}/$phase.json');
}

