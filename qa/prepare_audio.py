"""Use the upstream Windows lifetime fix in a disposable checkout only."""
import json
import os
from pathlib import Path
from shutil import copytree, copyfile
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname

if os.getenv('RUNNER_ENVIRONMENT') != 'github-hosted' or os.name != 'nt':
    raise SystemExit('Only for the hosted Windows QA experiment')
packages = Path('.dart_tool/package_config.json').resolve()
plugin, = [p for p in json.loads(packages.read_text(encoding='utf-8'))['packages']
           if p['name'] == 'audioplayers_windows']
cached = Path(url2pathname(urlparse(urljoin(packages.as_uri(), plugin['rootUri'])).path))
if cached.name != 'audioplayers_windows-4.3.0':
    raise SystemExit('Re-evaluate the backport for this plugin version')
dest = Path('qa-audio-copy')
src = Path('windows/audioplayers_windows_plugin.cpp')
fixed = Path('upstream/packages/audioplayers_windows') / src
if 'globalEvents.get()' not in (cached / src).read_text(encoding='utf-8'):
    raise SystemExit('Missing original event handler code')
if 'globalEvents.get()' in fixed.read_text(encoding='utf-8'):
    raise SystemExit('Expected the upstream single-owner fix')
copytree(cached, dest)
copyfile(fixed, dest / src)
with Path('pubspec_overrides.yaml').open('x', encoding='utf-8') as out:
    out.write('dependency_overrides:\n  audioplayers_windows:\n    path: qa-audio-copy\n')
