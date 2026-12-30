// Disposable native client. No production registration, push or live relay.
// The VM owns its private keys. Only public bundles and sealed frames leave it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:stellar_ecc/core/calls/call_compatibility.dart';
import 'package:stellar_ecc/core/calls/call_privacy.dart';
import 'package:stellar_ecc/core/calls/call_signal_authenticator.dart';
import 'package:stellar_ecc/core/calls/call_signal_cipher.dart';
import 'package:stellar_ecc/core/calls/group_call_protocol.dart';
import 'package:stellar_ecc/core/crypto/session_manager.dart';
import 'package:stellar_ecc/core/crypto/signal_stores.dart';
import 'package:stellar_ecc/core/media/attachment_payload.dart';
import 'package:stellar_ecc/core/network/delivery_scheduler.dart';
import 'package:stellar_ecc/core/network/directory_user_bundle.dart';
import 'package:stellar_ecc/core/network/envelope.dart';
import 'package:stellar_ecc/core/network/relay_client.dart';
import 'package:stellar_ecc/core/security/platform_key_store.dart';
import 'package:stellar_ecc/core/storage/database.dart';

typedef Json = Map<String, dynamic>;
const roles = ['wina', 'winb', 'android'];
const room = '0123456789abcdef0123456789abcdef';
const prefix = DeliveryScheduler.prefix;
String stage = 'start';

void check(bool ok) {
  if (!ok) throw StateError(stage);
}

class Capture extends RelayClient {
  Capture(SessionManager manager, CallSignalCipher cipher)
      : super(relayUrl: 'wss://fixture.invalid',
              identityStore: manager.identityStore, callCipher: cipher);
  late Uint8List frame;
  @override
  Future<void> sendWithReceipt({
    required String receiptId, required Uint8List envelopeBytes,
    void Function(int, int)? onUploadProgress,
    FutureOr<bool> Function()? canContinue, String wakeKind = 'message',
  }) async {
    check(receiptId.startsWith('sig_') && wakeKind == 'receipt');
    frame = envelopeBytes;
  }
}

class Peer {
  Peer(this.socket, this.input, this.name);
  final Socket socket;
  final StreamIterator<String> input;
  final String name;
  late final next = roles[(roles.indexOf(name) + 1) % 3];
  late final prev = roles[(roles.indexOf(name) + 2) % 3];
  late final peers = [next, prev];
  final bundle = <String, DirectoryUserBundle>{};
  late StellarDatabase db;
  late SessionManager sessions;
  late CallSignalCipher cipher;
  late Capture outgoing;
  final rng = Random.secure();
  int round = 0;

  void pass(String test) {
    socket.writeln(jsonEncode({'ok':test}));
  }

  Future<Json> exchange(Json out) async {
    socket.writeln(jsonEncode({'round':round, 'out':out}));
    await socket.flush();
    check(await input.moveNext());
    final result = jsonDecode(input.current) as Json;
    check(result.length == 3 && roles.every(result.containsKey));
    round++;
    return result;
  }

  Future<void> open() async {
    db = await StellarDatabase.open();
    final identity = StellarIdentityKeyStore(db, PlatformKeyStore());
    await identity.initializeIfAbsent();
    sessions = SessionManager(identityStore:identity,
        preKeyStore:StellarPreKeyStore(db),
        signedPreKeyStore:StellarSignedPreKeyStore(db),
        sessionStore:StellarSessionStore(db));
    cipher = CallSignalCipher(sessions, (p) async => bundle[p]!);
    outgoing = Capture(sessions, cipher);
  }

  Future<void> bootstrap() async {
    stage = 'sqlcipher';
    await open();
    final mine = await sessions.buildLocalDirectoryBundle(nickname:name);
    pass('secure_storage_sqlcipher');
    stage = 'directory';
    final directory = await exchange({'nickname':name, 'bundle':mine});
    for (final p in peers) {
      final raw = directory[p] as Json;
      bundle[p] = DirectoryUserBundle.fromJson(raw);
      check(bundle[p]!.nickname == p && bundle[p]!.identityKey != mine['identityKey']);
    }
    stage = 'compatibility';
    CallCompatibility policy(Future<DirectoryUserBundle> Function(String) lookup) =>
        CallCompatibility(lookup:lookup, trust:db.contactTrust, blocked:() async => <String>{});
    await policy((p) async => bundle[p]!).requireAll(peers);
    final oldBundle = Json.of(directory[next]['bundle'] as Json)..remove('callCapability');
    var update = false;
    try {
      await policy((p) async => DirectoryUserBundle.fromJson(
          {'nickname':p,'bundle':oldBundle})).requireAll([next]);
    } on CallSetupIssue catch (issue) {
      update = issue == CallSetupIssue.update;
    }
    check(update);
    pass('current_compatible_legacy_update_required');
  }

  SignalProtocolAddress address(String p) => SignalProtocolAddress(p,1);

  Future<String> wrap(String p, Uint8List bytes, {bool first = false}) async {
    final msg = await sessions.encryptForSend(address(p), bytes);
    check(msg.getType() == (first ? CiphertextMessage.prekeyType : CiphertextMessage.whisperType));
    final envelope = Envelope(
      envelopeVersion:2, recipientRoute:p,
      deliveryToken:Uint8List.fromList(List.generate(16, (_) => rng.nextInt(256))),
      ciphertextType:msg.getType(), ciphertext:msg.serialize());
    return base64Encode(envelope.encode());
  }

  Future<Uint8List> unwrap(String p, String raw, {bool first = false}) async {
    final e = Envelope.decode(base64Decode(raw));
    check(e.envelopeVersion == 2 && e.recipientRoute == name && e.deliveryToken.length == 16);
    check(e.ciphertextType == (first ? CiphertextMessage.prekeyType : CiphertextMessage.whisperType));
    final CiphertextMessage msg = first ? PreKeySignalMessage(e.ciphertext)
        : SignalMessage.fromSerialized(e.ciphertext);
    return sessions.decryptReceived(address(p),msg);
  }

  Future<void> messages() async {
    stage = 'prekey';
    await sessions.establishSessionFromDirectory(
        remoteAddress:address(next), remoteBundle:bundle[next]!);
    final sent = await exchange({next:await wrap(next,
        utf8.encode('Здраво $name → $next 👋'), first:true)});
    final received = await unwrap(prev,sent[prev][name] as String,first:true);
    check(utf8.decode(received) == 'Здраво $prev → $name 👋');
    stage = 'reply';
    final reply = await exchange({prev:await wrap(prev,utf8.encode('Përshëndetje $name → $prev'))});
    check(utf8.decode(await unwrap(next,reply[next][name] as String)) ==
        'Përshëndetje $next → $name');
    pass('signal_text_reply_both_peers');
    stage = 'reopen';
    final pub = (await sessions.identityStore.getIdentityKeyPair()).getPublicKey().serialize();
    db.close();
    await open();
    check(listEquals(pub,(await sessions.identityStore.getIdentityKeyPair()).getPublicKey().serialize()));
    for (final p in peers) {
      check(await sessions.hasSession(address(p)));
    }
    pass('identity_and_sessions_after_database_reopen');
    stage = 'attachments';
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    final payload = AttachmentPayload.encode(mimeType:'image/png', bytes:png,viewMode:'view_once');
    final packet = <String,dynamic>{};
    for (final p in peers) {
      packet[p] = [await wrap(p,utf8.encode('After reopen $name/$p')),await wrap(p,payload)];
    }
    final sentFiles = await exchange(packet);
    for (final p in peers) {
      final frames = sentFiles[p][name] as List;
      // Deliberately deliver the later packet first.
      final image = AttachmentPayload.decode(await unwrap(p,frames[1] as String))!;
      check(image.mimeType == 'image/png' && image.viewMode == 'view_once' && listEquals(image.bytes,png));
      check(utf8.decode(await unwrap(p,frames[0] as String)) == 'After reopen $p/$name');
    }
    pass('reordered_text_and_view_once_png');
  }

  Future<String> seal(String p, String type, String kind, [RTCSessionDescription? desc]) async {
    final fields = <String,dynamic>{
      'recipient':p, 'type':type, 'sentAt':DateTime.now().millisecondsSinceEpoch,
      'kind':kind, 'chatId':'qa', 'callId':room,
      if (type.startsWith('group-')) ...{
        'roomId':room,'membersDigest':GroupCallProtocol.membershipDigest(roles)},
      if (desc != null) ...{'sdp':desc.sdp,'sdpType':desc.type}
    };
    final safe = CallPrivacy.protectOutgoing(fields)!;
    final sig = CallSignalAuthenticator.sign(
      identityKeyPair:await sessions.identityStore.getIdentityKeyPair(),recipient:p,payload:safe);
    final signed = utf8.encode(prefix + jsonEncode({...safe,'signature':base64Encode(sig)}));
    await outgoing.sendCallSignal(recipient:p,plaintext:signed);
    check(DeliveryScheduler.isCall(outgoing.frame));
    return base64Encode(outgoing.frame);
  }

  Future<Json> unseal(String p, String raw, String type, String kind) async {
    final bytes = base64Decode(raw);
    check(DeliveryScheduler.isCall(bytes));
    final e = Envelope.decode(bytes);
    check(e.recipientRoute == name && e.relayTtlSeconds == 120 &&
        CallSignalCipher.isEncrypted(e.ciphertext) &&
        CallSignalCipher.backgroundInvite(e.ciphertext) == (type == 'group-invite'));
    final signed = await cipher.open(p,e.ciphertext);
    check(signed.startsWith(prefix));
    final fields = jsonDecode(signed.substring(prefix.length)) as Json;
    final sig = base64Decode(fields.remove('signature') as String);
    final key = IdentityKey.fromBytes(base64Decode(bundle[p]!.identityKey),0);
    check(CallSignalAuthenticator.verifyAndPreserveSignature(
      identityKey:key,recipient:name,payload:fields,signature:sig) != null);
    check(fields['kind'] == kind && fields['type'] == type && fields['callId'] == room);
    if (type.startsWith('group-')) {
      check(GroupCallProtocol.isValidGroupSignal(fields) &&
          fields['membersDigest'] == GroupCallProtocol.membershipDigest(roles));
    }
    return fields;
  }

  Future<void> controls() async {
    stage = 'controls';
    const events = ['reject','end','group-invite','group-join','group-leave'];
    final out = <String,dynamic>{};
    for (final p in peers) {
      out[p] = [for (final type in events) await seal(p,type,'voice')];
    }
    final inbox = await exchange(out);
    for (final p in peers) {
      for (var i=0; i<events.length; i++) {
        await unseal(p,inbox[p][name][i] as String,events[i],'voice');
      }
    }
    pass('signed_reject_end_group_invite_join_leave');
  }

  RTCSessionDescription checked(Json fields, String type) {
    final sdp = fields['sdp'] as String;
    check(fields['sdpType']==type && sdp.contains('m=audio ') &&
          sdp.contains('m=video ') && sdp.contains('a=fingerprint:') &&
          !sdp.contains('a=candidate:'));
    return RTCSessionDescription(sdp,type);
  }

  // Native offer/answer negotiation. A closed local TURN fixture guarantees
  // that this phase cannot leak host candidates or count as a connected call.
  Future<void> negotiate(String kind, String dst, String src) async {
    stage = 'webrtc_$kind';
    final sink = await ServerSocket.bind(InternetAddress.loopbackIPv4,0);
    sink.listen((s)=>s.destroy());
    final config = CallPrivacy.iceConfiguration([{
      'urls':'turn:127.0.0.1:' + sink.port.toString() + '?transport=tcp',
      'username':'qa','credential':'qa'}],relayOnly:true);
    final caller = await createPeerConnection(config);
    final answerer = await createPeerConnection(config);
    var leak = false;
    for (final pc in [caller,answerer]) {
      pc.onIceCandidate = (ice) { if (ice.candidate?.isNotEmpty == true) leak = true; };
    }
    try {
      for (final media in [RTCRtpMediaType.RTCRtpMediaTypeAudio,RTCRtpMediaType.RTCRtpMediaTypeVideo]) {
        await caller.addTransceiver(kind:media,init:RTCRtpTransceiverInit(
          direction:media == RTCRtpMediaType.RTCRtpMediaTypeVideo && kind == 'voice'
              ? TransceiverDirection.RecvOnly : TransceiverDirection.SendRecv));
      }
      final offer = await caller.createOffer();
      await caller.setLocalDescription(offer);
      stage = 'offer_$kind';
      final offers = await exchange({dst:await seal(dst,'offer',kind,offer)});
      final remote = await unseal(src,offers[src][name] as String,'offer',kind);
      stage = 'answer_$kind';
      await answerer.setRemoteDescription(checked(remote,'offer'));
      final answer = await answerer.createAnswer();
      await answerer.setLocalDescription(answer);
      final answers = await exchange({src:await seal(src,'answer',kind,answer)});
      final incoming = await unseal(dst,answers[dst][name] as String,'answer',kind);
      await caller.setRemoteDescription(checked(incoming,'answer'));
      check(!leak);
      pass('native_' + kind + '_offer_to_' + dst + '_answer_to_' + src);
    } finally {
      await sink.close();
      for (final pc in [caller,answerer]) { await pc.close(); await pc.dispose(); }
    }
  }

  Future<void> run() async {
    await bootstrap();
    await messages();
    await controls();
    for (final kind in ['voice','video']) {
      await negotiate(kind,next,prev);
      await negotiate(kind,prev,next);
    }
    db.close();
    socket.writeln(jsonEncode({'done':round}));
    await socket.flush();
  }
}

Future<void> main() async {
  if (!const bool.fromEnvironment('STELLAR_DISPOSABLE_QA')) return;
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  final socket = await Socket.connect('127.0.0.1',18782,timeout:const Duration(seconds:12));
  try {
    final input = StreamIterator(socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()));
    check(await input.moveNext());
    final name = input.current;
    check(roles.contains(name) && (name == 'android' ? Platform.isAndroid : Platform.isWindows));
    await Peer(socket,input,name).run();
  } catch (e, trace) {
    final location = RegExp(r'\w+\.dart:\d+').allMatches(trace.toString()).take(5).map((m)=>m[0]).join(' ');
    socket.writeln(jsonEncode({'fail':stage,'error':e.runtimeType.toString(),'at':location}));
    await socket.flush();
  }
}
