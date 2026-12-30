import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:stellar_ecc/core/calls/call_coordinator.dart';
import 'package:stellar_ecc/core/calls/call_media_state.dart';
import 'package:stellar_ecc/core/calls/call_platform_bridge.dart';
import 'package:stellar_ecc/core/calls/call_privacy.dart';
import 'package:stellar_ecc/core/calls/call_service.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';
import 'group.dart' show QaTransport, runGroup, probeHandoff;

final display = ValueNotifier<String>('Stellar • QA');
final remote = RTCVideoRenderer();
final mountedVideo = ValueNotifier<bool>(false);

class Lab {
  late final String name, peer;
  late final Map<String, dynamic> ice;
  late final Socket socket;
  String stage = 'startup';
  Future<void> Function(Map<String, dynamic>)? rx;
  final _start = Completer<void>();
  final _barriers = <String, Completer<void>>{};
  bool _ended = false;

  void show(String label) {
    stage = label;
    display.value = '$name  /  $label';
    debugPrint('STELLAR_QA $name $label');
  }

  Future<void> begin() async {
    socket = await Socket.connect('127.0.0.1', 18782, timeout: const Duration(seconds: 8));
    socket.setOption(SocketOption.tcpNoDelay, true);
    socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter())
        .asyncMap(_onMessage).listen((_) {}, onError: fail);
    await _start.future.timeout(const Duration(seconds: 60));
  }

  Future<void> _onMessage(String line) async {
    final m = jsonDecode(line) as Map<String, dynamic>;
    switch (m['op']) {
      case 'start':
        name = m['name'] as String;
        peer = m['peer'] as String;
        ice = m['ice'] as Map<String, dynamic>;
        _start.complete();
        break;
      case 'signal':
        final cb = rx;
        if (cb == null) throw StateError('Signal outside session');
        await cb(m['payload'] as Map<String, dynamic>);
        break;
      case 'barrier':
        _barriers.remove(m['stage'])!.complete();
        break;
      default:
        throw FormatException('Unknown QA operation');
    }
  }

  void _tx(Map<String, dynamic> m) => socket.writeln(jsonEncode(m));
  Future<void> sendSignal(Map<String, dynamic> payload) async {
    _tx({'op':'signal', 'payload':payload});
  }

  Future<void> sync(String label) async {
    show(label);
    final c = Completer<void>();
    _barriers[label] = c;
    _tx({'op':'barrier','stage':label});
    await c.future.timeout(const Duration(seconds: 40));
  }

  Future<void> waitFor(String label, bool Function() test) async {
    show(label);
    final watch = Stopwatch()..start();
    while (!test()) {
      if (watch.elapsed.inSeconds >= 20) throw TimeoutException(label);
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
  }

  void metric(String label, bool ok, [Map<String, num> values = const {}]) {
    show(label);
    _tx({'op':'metric','stage':label,'ok':ok,'values':values});
    debugPrint('STELLAR_QA $name $label ok=$ok $values');
  }

  Future<Map<String, int>> stats(RTCPeerConnection pc) async {
    int audio = 0, video = 0, decoded = 0, sent = 0, source = 0, tx = 0;
    for (final r in await pc.getStats()) {
      final v = r.values;
      int count(String key) => num.tryParse('${v[key]}')?.toInt() ?? 0;
      final kind = v['kind'] ?? v['mediaType'];
      if (r.type == 'inbound-rtp') {
        if (kind == 'audio') audio += count('packetsReceived');
        if (kind == 'video') {
          video += count('packetsReceived');
          decoded += count('framesDecoded');
        }
      }
      if (r.type == 'media-source' && kind == 'video') source += count('frames');
      if (r.type == 'outbound-rtp' && kind == 'video') {
        sent += count('framesEncoded');
        tx += count('packetsSent');
      }
    }
    return {'audioPackets':audio,'videoPackets':video,'videoFrames':decoded,'videoSent':sent,'source':source,'tx':tx};
  }

  // Query fresh native transceivers after negotiation, not the original
  // Dart snapshot. Never print the sender ID, session data or SDP.
  Future<Map<String, num>> binding(RTCPeerConnection pc, RTCRtpSender? selected) async {
    try {
      final list = await pc.getTransceivers();
      final video = list.where((t) => t.receiver.track?.kind == 'video' ||
          t.sender.track?.kind == 'video' || t.sender.senderId == selected?.senderId).toList();
      final using = video.where((t)=>t.sender.senderId == selected?.senderId).toList();
      return {
        'videoSections':video.length,
        'boundVideo':video.where((t)=>t.mid.isNotEmpty).length,
        'selectedFound':using.length,
        'selectedBound':using.where((t)=>t.mid.isNotEmpty).length,
        'selectedWithTrack':using.where((t)=>t.sender.track?.kind == 'video').length,
        'boundWithTrack':video.where((t)=>t.mid.isNotEmpty && t.sender.track?.kind == 'video').length,
      };
    } catch (e,trace) {
      recordError('binding',e,trace);
      return {'bindingError':1};
    }
  }

  void recordError(String label, Object error, StackTrace trace) {
    final code = error is PlatformException &&
      RegExp(r'^[a-zA-Z_]{1,44}$').hasMatch(error.code) ? error.code : 'unclassified';
    final sites = RegExp(r'[a-zA-Z_]+[.]dart:[0-9]+')
        .allMatches(trace.toString()).map((s)=>s.group(0)).take(8).join(' ');
    debugPrint('STELLAR_QA $label ${error.runtimeType} $code $sites');
  }

  Future<void> checkTransition(String label, Future<void> Function() change) async {
    show(label);
    try {
      await change();
      metric(label,true);
    } catch (e, trace) {
      recordError(label,e,trace);
      // Keep the failure and measure what the peer actually sees afterwards.
      metric(label,false);
    }
  }

  Future<void> fail(Object e, [StackTrace? trace]) async {
    if (_ended) return;
    if (trace != null) recordError(stage,e,trace);
    _ended = true;
    final site = trace?.toString().split('\n').firstWhere(
        (s) => s.contains('.dart:'), orElse: () => '') ?? '';
    final loc = RegExp(r'[a-zA-Z_]+\.dart:\d+').firstMatch(site)?.group(0) ?? '';
    debugPrint('STELLAR_QA FAIL $stage ${e.runtimeType} $loc');
    try {
      _tx({'op':'error','stage':stage,'reason':e.runtimeType.toString()});
      await socket.flush();
    } catch (_) {}
  }
  Future<void> done() async {
    await sync('final_check');
    _tx({'op':'done'});
    await socket.flush();
    _ended = true;
    show('done');
  }
}

// The test accepts an offer programmatically in the foreground. Avoid a
// competing lock-screen activity. All other platform calls use Android.
class _Foreground extends CallPlatformBridge {
  bool denyOnce = false;
  Completer<bool>? holdCamera;

  @override
  Future<bool> requestCallPermissions({required bool video}) {
    if (video && holdCamera != null) return holdCamera!.future;
    if (denyOnce) {
      denyOnce = false;
      return Future.value(false);
    }
    return super.requestCallPermissions(video:video);
  }

  @override
  Future<int?> presentVerifiedCall({required String callId,
    required String remoteNickname, required String kind,
    required String chatId, required int sentAt}) async => null;
}

Future<void> direct(Lab lab) async {
  final wire = QaTransport(lab);
  await wire.start('direct');
  final bridge = _Foreground();
  Future<void>? oldEnable;
  final service = CallService(relayClient:wire.relay,sessionManager:wire.sessions,
    platformBridge:bridge,directoryClient:wire.directory,
    localNickname:lab.name,remoteRenderer:remote);
  final calls = CallCoordinator(checkCallPeers: (_) async {},
    signalRouter:wire.router,callService:service,platformBridge:bridge,
    resolveDirectChat:(other) async => 'direct_$other')..start();

  Future<void> idle(String id) async {
    await lab.waitFor('${id}_idle', () => calls.activeSession == null && service.qaPc == null);
    final releasedOnUiClose = service.callId == null;
    final took = Stopwatch()..start();
    while (service.callId != null && took.elapsedMilliseconds < 3500) {
      await Future<void>.delayed(const Duration(milliseconds:20));
    }
    lab.metric('${id}_cleanup', service.qaMic == null && !service.qaCamera && service.callId == null,
      {'releasedOnUiClose':releasedOnUiClose?1:0,'waitMs':took.elapsedMilliseconds});
    await lab.sync('${id}_ended');
    await Future<void>.delayed(const Duration(milliseconds: 650));
  }

  Future<void> cycle(String id, String initiator, {bool video = false, bool decline = false, bool deny = false}) async {
    final outgoing = lab.name == initiator;
    final muted = CallMicrophone();
    await lab.sync('${id}_start');
    final watch = Stopwatch()..start();
    if (outgoing) {
      final dialing = calls.startOutgoing(remoteNickname:lab.peer,
        chatId:'direct_${lab.peer}', video:video,microphone:muted);
      muted.setMuted(true); // tap before permissions finish and capture attaches
      await dialing;
    }
    await lab.waitFor('${id}_ring', () => calls.activeSession?.state == CallState.ringing);
    lab.metric('${id}_offer', outgoing ? (service.qaMic == false && service.qaCamera == video)
      : (service.qaMic == null && !service.qaCamera), {'elapsedMs': watch.elapsedMilliseconds});
    await lab.sync('${id}_ringing');
    if (decline) {
      if (!outgoing) await calls.rejectIncomingCall();
      return idle(id);
    }
    if (deny) {
      // Synthetic OS refusal, real signed rejection and teardown on both peers.
      if (!outgoing) {
        bridge.denyOnce = true;
        await calls.answerIncomingCall();
        lab.metric('permission_denied', !bridge.denyOnce && service.qaMic == null && !service.qaCamera);
      }
      return idle(id);
    }
    if (!outgoing) await calls.answerIncomingCall();
    await lab.waitFor('${id}_connect', () => calls.activeSession?.state == CallState.connected);
    final pc = service.qaPc!;
    lab.metric('${id}_connected', service.qaMic == !outgoing && service.qaCamera == video,
      {'elapsedMs': watch.elapsedMilliseconds});
    await lab.sync('${id}_both');
    if (outgoing) muted.setMuted(false);
    await lab.sync('${id}_audio');
    if (id == 'old') {
      if (outgoing) {
        await probeHandoff(lab, wire, calls, service, bridge);
        bridge.holdCamera = Completer<bool>();
        oldEnable = calls.setVideoEnabled(true);
        lab.metric('camera_pending', !service.qaCamera && service.qaMic == true);
      }
      await lab.sync('camera_request_held');
      if (!outgoing) await calls.endActiveCall();
      return idle(id);
    }
    if (id == 'voice' && outgoing) {
      final newId = service.callId;
      bridge.holdCamera!.complete(true);
      await oldEnable!;
      bridge.holdCamera = null;
      lab.metric('stale_grant', !service.qaCamera && service.callId == newId &&
          calls.activeSession?.localVideoEnabled == false);
    }
    Future<void> measure(String suffix, bool incomingVideo, bool localVideo) async {
      await Future<void>.delayed(const Duration(milliseconds: 1600));
      final a = await lab.stats(pc);
      await Future<void>.delayed(const Duration(milliseconds: 2400));
      final b = await lab.stats(pc);
      final frames = b['videoFrames']! - a['videoFrames']!;
      final sent = b['videoSent']! - a['videoSent']!;
      final audio = b['audioPackets']! - a['audioPackets']!;
      final session = calls.activeSession;
      final binding = await lab.binding(pc,service.qaSender);
      final correct = binding['selectedBound'] == 1 && binding['boundVideo'] == 1 &&
        binding['videoSections'] == 1 && session?.localVideoEnabled == localVideo &&
        session?.remoteVideoEnabled == incomingVideo &&
        service.qaCamera == localVideo && service.qaMic == true;
      lab.metric('${id}_${suffix}', correct && audio > 0 &&
        (incomingVideo ? frames > 0 : frames == 0) && (localVideo ? sent > 0 : sent == 0),
        {...binding,'rxAudio':audio,'rxFrames':frames,
          'rxTotal':b['videoFrames']!,'txTotal':b['videoSent']!,
          'source':b['source']!,'txPackets':b['tx']! - a['tx']!,'txFrames':sent,
          'rxVideo':b['videoPackets']! - a['videoPackets']!,
          'uiLocal':session?.localVideoEnabled == true ? 1 : 0,
          'uiRemote':session?.remoteVideoEnabled == true ? 1 : 0,
          'capture':service.qaCamera ? 1 : 0});
      await lab.sync('${id}_${suffix}_measured');
    }
    await measure('initial',video,video);
    if (!video) {
      if (!outgoing) await lab.checkTransition('voice_b_on',()=>calls.setVideoEnabled(true));
      await lab.sync('voice_receive_upgrade');
      await measure('upgrade',outgoing,!outgoing);
      await measure('upgrade_late',outgoing,!outgoing);
      if (!outgoing) await lab.checkTransition('voice_b_off',()=>calls.setVideoEnabled(false));
      await lab.sync('voice_b_stopped');
      await measure('b_stopped',false,false);
      if (outgoing) await lab.checkTransition('voice_a_on',()=>calls.setVideoEnabled(true));
      await lab.sync('voice_sender_upgrade');
      await measure('caller_upgrade',!outgoing,outgoing);
      await measure('caller_upgrade_late',!outgoing,outgoing);
      if (outgoing) await lab.checkTransition('voice_a_off',()=>calls.setVideoEnabled(false));
    } else {
      if (outgoing) await lab.checkTransition('video_b_off',()=>calls.setVideoEnabled(false));
    }
    await lab.sync('${id}_camera_off');
    await measure('off',video && outgoing,video && !outgoing);
    if (outgoing) {
      muted.setMuted(true);
      lab.metric('${id}_mute_again', service.qaMic == false);
    }
    await lab.sync('${id}_hangup');
    if (!outgoing) await calls.endActiveCall();
    await idle(id);
  }

  await cycle('decline','alice',decline:true);
  await cycle('denied','alice',deny:true);
  await cycle('old','alice');
  await cycle('voice','alice');
  await cycle('video','bob',video:true);
  await calls.dispose();
  await wire.dispose();
  await bridge.dispose();
}

Future<void> main() async {
  final lab = Lab();
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    runApp(MaterialApp(debugShowCheckedModeBanner:false,
      home:Scaffold(backgroundColor:const Color(0xff191433),
        body:SafeArea(child:Column(children:[
          const SizedBox(height:36),
          const Text('STELLAR   /   CALL LAB 59',style:TextStyle(color:Color(0xffb8a1ff))),
          Padding(padding:const EdgeInsets.all(16),child:ValueListenableBuilder<String>(
            valueListenable:display,builder:(_,value,__)=>Text(value,
            style:const TextStyle(color:Colors.white,fontSize:19)))),
          Expanded(child:ValueListenableBuilder<bool>(valueListenable:mountedVideo,
            builder:(_,ready,__) => ready ? RTCVideoView(remote) : const SizedBox.shrink())),
        ])))));
    await lab.begin();
    lab.show('setup');
    await remote.initialize();
    mountedVideo.value = true;
    await CallPrivacy().setEnabled(true);
    await direct(lab);
    await runGroup(lab);
    await lab.done();
  },lab.fail);
}
