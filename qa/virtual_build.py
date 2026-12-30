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
p.write_text(code, encoding="utf8")
