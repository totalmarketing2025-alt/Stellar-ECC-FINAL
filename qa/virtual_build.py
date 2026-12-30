"""Prepare the branch's real native media stack for disposable QA guests."""
from pathlib import Path
import prepare_media
from custom_audio import customize_capture, instrument, replace

# The test source supplies a moving picture only. For sound both clients must
# capture from their default input and play to their default output driver.
src = Path("lib/core/calls/qa_source.dart")
source = customize_capture(src.read_text(encoding="utf8"))
source = source.replace('Custom audio source missing', 'No microphone audio track')
src.write_text(source, encoding="utf8")
p = Path("qa/pair.dart")
code = instrument(p.read_text(encoding="utf8"))
code = replace(code, '  final lab = Lab();', """  if (!const bool.fromEnvironment('STELLAR_DISPOSABLE_QA')) return;
  if (Platform.isWindows) {
    if (Platform.environment['RUNNER_ENVIRONMENT'] != 'github-hosted') return;
  } else if (Platform.isAndroid) {
    final qemu = await Process.run('/system/bin/getprop', ['ro.kernel.qemu']);
    if (qemu.exitCode != 0 || qemu.stdout.toString().trim() != '1') return;
  } else {
    return;
  }
  final lab = Lab();""")
code = replace(code, '    await remote.initialize();', """    await remote.initialize();
    final devices = await navigator.mediaDevices.enumerateDevices();
    final inputs = devices.where((d) => d.kind == 'audioinput').length;
    final outputs = devices.where((d) => d.kind == 'audiooutput').length;
    lab.metric('device_info',true,{'inputs':inputs,'outputs':outputs});""")
# Allow time for an emulated webcam to warm up in software rendering mode.
code = replace(code, 'milliseconds: 1600','milliseconds: 2500')
code = replace(code, '    await _start.future.timeout(const Duration(seconds: 60));',
                     '    await _start.future.timeout(const Duration(seconds: 100));')
code = replace(code, "      final a = await lab.stats(pc);", """      await lab.sync('${id}_${suffix}_sample');
      final a = await lab.stats(pc);""")
# Measure the remote decoder, not only the local track.enabled bit. Keep
# the reverse direction live so that disconnecting cannot pass as a mute.
code = replace(code, """    await lab.sync('${id}_hangup');""", """    Future<void> listen(bool silenced) async {
      final stage = silenced ? '${id}_muted' : '${id}_restored';
      await lab.sync('${stage}_settle');
      await Future<void>.delayed(const Duration(milliseconds:1500));
      await lab.sync('${stage}_listen');
      final first = await lab.stats(pc);
      await Future<void>.delayed(const Duration(milliseconds:2100));
      final last = await lab.stats(pc);
      int delta(String key) => first[key]! < 0 || last[key]! < 0
          ? -1 : last[key]! - first[key]!;
      final energy = delta('energy');
      final samples = delta('samples');
      final concealed = delta('concealed');
      final duration = delta('duration');
      final silent = silenced && !outgoing;
      final received = delta('audioPackets');
      final good = service.qaMic == !(silenced && outgoing) &&
          calls.activeSession?.state == CallState.connected &&
          energy >= 0 && samples > 0 && duration > 0 &&
          (silent ? energy <= 1 :
              (energy > 0 && received > 0 && concealed >= 0 && samples > concealed));
      lab.metric(stage, good, {'silence':silent ? 1:0, 'rxAudio':received,
        'energyMicro':energy, 'rxSamples':samples, 'concealed':concealed,
        'durationMs':duration});
      await lab.sync('${stage}_checked');
    }
    await listen(true);
    if (outgoing) muted.setMuted(false);
    await listen(false);
    await lab.sync('${id}_hangup');""")

# For stopped cameras, separately prove that the remote UI state changes and
# that the decoder/transport drains within a bounded period. Do not count
# stale buffered frames as continuing video, or ignore frames in the actual
# measurement window.
code = replace(code, "      await Future<void>.delayed(const Duration(milliseconds: 2500));", """      await Future<void>.delayed(const Duration(milliseconds: 2500));
      if (!incomingVideo) {
        final deadline = Stopwatch()..start();
        var last = await lab.stats(pc);
        var quietWindows = 0;
        while (deadline.elapsedMilliseconds < 6500 && quietWindows < 2) {
          await Future<void>.delayed(const Duration(milliseconds:500));
          final next = await lab.stats(pc);
          final stopped = next['videoFrames'] == last['videoFrames'] &&
              next['videoPackets'] == last['videoPackets'] &&
              calls.activeSession?.remoteVideoEnabled == false;
          quietWindows = stopped ? quietWindows + 1 : 0;
          last = next;
        }
        lab.metric('${id}_${suffix}_drain',quietWindows >= 2,
          {'quietWindows':quietWindows,'elapsedMs':deadline.elapsedMilliseconds});
      }""")
# Only the Linux loopback TURN test broker can request a real, bounded
# outage. Native Windows and no-TURN desktop runs retain their original matrix.
code = replace(code, '  bool _ended = false;', '  bool _ended = false;\n  bool networkOutage = false;')
code = replace(code, "        ice = m['ice'] as Map<String, dynamic>;",
                     "        ice = m['ice'] as Map<String, dynamic>;\n        networkOutage = m['networkOutage'] == true;")
code = replace(code, "    await measure('initial',video,video);", """    await measure('initial',video,video);
    if (lab.networkOutage && (id == 'voice' || id == 'video')) {
      final originalCall = service.callId;
      await lab.sync('${id}_network_down');
      await Future<void>.delayed(const Duration(seconds:3));
      final before = await lab.stats(pc);
      var reconnecting = calls.activeSession?.state == CallState.reconnecting;
      for (var i = 0; i < 7; i++) {
        await Future<void>.delayed(const Duration(seconds:1));
        reconnecting = reconnecting ||
            calls.activeSession?.state == CallState.reconnecting;
      }
      final after = await lab.stats(pc);
      final rx = after['audioPackets']! - before['audioPackets']!;
      final vrx = after['videoPackets']! - before['videoPackets']!;
      final sameCall = originalCall != null && service.callId == originalCall &&
          calls.activeSession != null;
      lab.metric('${id}_network_blocked',sameCall && rx == 0 && vrx == 0,
        {'rxAudio':rx,'rxVideo':vrx,'sameCall':sameCall ? 1 : 0,
         'reconnecting':reconnecting ? 1 : 0});
      await lab.sync('${id}_network_up');
      await lab.waitFor('${id}_network_connected',() =>
          service.callId == originalCall &&
          calls.activeSession?.state == CallState.connected);
      lab.metric('${id}_network_resumed',service.callId == originalCall &&
          calls.activeSession?.state == CallState.connected,{'sameCall':1});
      await measure('recovered',video,video);
    }""")
p.write_text(code, encoding="utf8")
