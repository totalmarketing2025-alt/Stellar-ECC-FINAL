// Disposable Android integration harness. Only synthetic local fixtures.
// Does not run login, registration, push, directory or a live relay.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:stellar_ecc/core/crypto/group_crypto.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/media/media_attachment_service.dart';
import 'package:stellar_ecc/core/moderation/moderation_client.dart';
import 'package:stellar_ecc/core/network/directory_client.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/database.dart';
import 'package:stellar_ecc/core/storage/expiry_sweeper.dart';
import 'package:stellar_ecc/data/repositories/chat_repository.dart';
import '../probes/messages_lifecycle.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:stellar_ecc/presentation/state/app_providers.dart';
import 'package:stellar_ecc/presentation/screens/chat/chat_screen.dart';
import 'package:stellar_ecc/presentation/widgets/message_bubble.dart';
import 'package:stellar_ecc/core/theme/stellar_theme.dart';
import 'package:stellar_ecc/l10n/app_localizations.dart';
import 'dart:async';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:stellar_ecc/core/stories/stories_service.dart';
import 'package:stellar_ecc/presentation/screens/stories/stories_bar.dart';
import 'package:stellar_ecc/domain/models/message.dart';
import 'package:stellar_ecc/core/storage/providers.dart';
part 'search.dart';
part 'followup.dart';

abstract class _Fixture {
  @override
  dynamic noSuchMethod(Invocation call) {
    if (call.isSetter) return null;
    throw UnsupportedError('Unexpected external service request');
  }
}
class _Sessions extends _Fixture implements SessionManager {}
class _Group extends _Fixture implements GroupCrypto {}
class _Relay extends _Fixture implements RelayClient {
  @override
  bool get isConnected => false;
  @override
  Stream<bool> get connectionStateChanges => const Stream<bool>.empty();
}
class _Directory extends _Fixture implements DirectoryClient {}
class _Moderation extends _Fixture implements ModerationClient {}

String stage = 'startup';
void check(String id, Object expected, Object actual) {
  debugPrintSynchronously('STELLAR_LOCAL ${jsonEncode({
    'id':id, 'expected':expected, 'actual':actual, 'ok':expected == actual,
  })}');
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
  // A real burst of two, with IDs deliberately sorting opposite to arrival.
  while (DateTime.now().millisecond > 650) {
    await Future<void>.delayed(const Duration(milliseconds:20));
  }
  await add('order','z_first');
  await add('order','a_second');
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
  // Leave DB open. adb force-stop will terminate this exact process.
  debugPrintSynchronously('STELLAR_DEVICE SEEDED');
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
  stage='message_probes';
  for(final item in await runMessageProbes()) {
    debugPrintSynchronously('STELLAR_LOCAL ${jsonEncode(item)}');
  }
  await probeFollowup();
  stage='chat_ui';
  await probeChatUi();
  await chat.dispose();
  db.close();
  debugPrintSynchronously('STELLAR_DEVICE FINISHED');
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home:Scaffold(body:Center(child:Text('Stellar • offline QA')))));
  try {
    stage='open';
    marker=File('${(await getApplicationSupportDirectory()).path}/qa_state.json');
    db=await StellarDatabase.open();
    files=MediaAttachmentService(db:db,keyStore:PlatformKeyStore());
    chat=ChatRepository(db:db,sessionManager:_Sessions(),groupCrypto:_Group(),
        relayClient:_Relay(),directoryClient:_Directory(),localNickname:'alice',
        moderationClient:_Moderation(),mediaService:files);
    if (await marker.exists()) {
      await afterForceStop();
    } else {
      await firstLaunch();
    }
  } catch (e,stack) {
    final where=RegExp(r'[a-zA-Z_]+[.]dart:[0-9]+').allMatches(stack.toString())
        .take(5).map((m)=>m.group(0)).join(' ');
    debugPrintSynchronously('STELLAR_DEVICE ERROR $stage ${e.runtimeType} $where');
  }
}
