"""Synthetic onboarding only, no real credentials, submitted accounts or external recipients."""
import json, subprocess, time, re, os, xml.etree.ElementTree as ET
from pathlib import Path

app='ecc.stellar.app'
api=int(os.environ['API'])
result=Path('qa-release-results')
result.mkdir(exist_ok=True)
events=[]
def adb(*args,tm=18):
    p=subprocess.run(['adb','-s','emulator-5554',*map(str,args)],capture_output=True,timeout=tm)
    return p.stdout.decode(errors='replace').strip()
def sh(*args):
    return adb('shell',*args)
def record(name,**data):
    entry=dict(step=name,**data)
    events.append(entry)
    print('STELLAR_SIGNED', json.dumps(entry,ensure_ascii=False))
    (result/'observations.json').write_text(json.dumps(dict(api=api,events=events),indent=2,ensure_ascii=False))
def fg():
    s=sh('dumpsys','activity','activities')
    return any(app in l and ('mResumedActivity' in l or 'topResumedActivity' in l or 'ResumedActivity:' in l or 'mFocusedActivity' in l) for l in s.splitlines())
def key(k):
    sh('input','keyevent',k)
    time.sleep(.6)
def launch(name,cold=False):
    if cold:
        sh('am','force-stop',app)
    s=sh('am','start','-W','-a','android.intent.action.MAIN','-c','android.intent.category.LAUNCHER','-n',app+'/.MainActivity')
    delay=re.search('WaitTime: (\\d+)',s)
    record(name,started='Status: ok' in s,wait_ms=int(delay[1]) if delay else None)
    time.sleep(5 if cold else 1)
def read():
    try:
        s=adb('exec-out','uiautomator','dump','/dev/tty',tm=13)
        i=s.find('<?xml')
        if i<0:i=s.find('<hierarchy')
        if i<0:return []
        xml=ET.fromstring(s[i:s.rfind('</hierarchy>')+12])
        return [n.attrib for n in xml.iter('node') if n.get('package')==app]
    except (ET.ParseError,subprocess.TimeoutExpired):
        return []
def label(n):
    return (n.get('content-desc','') or n.get('text','')).strip()
def at(n):
    return list(map(int,re.findall(r'-?\d+',n.get('bounds',''))))
def find(nodes,options):
    return next((n for n in nodes if label(n).lower() in options),None)
start={'get started','започни','fillo'}
restore={'restore account','обнови сметка','rikupero llogarinë'}
pick={'select recovery file','избери датотека за обновување','zgjidh skedarin e rikuperimit'}
submit={'restore','обнови','rikupero'}
def fields(nodes):
    return [n for n in nodes if n.get('class')=='android.widget.EditText']
def tap(n):
    if n is None:return False
    xy=at(n)
    if len(xy)!=4 or not fg():return False
    l,t,r,b=xy
    sh('input','tap',(l+r)//2,(t+b)//2)
    time.sleep(.8)
    return True
def page(target):
    for _ in range(6):
        nodes=read()
        if any(target.lower() in label(n).lower() for n in nodes) and fg():
            return nodes
        time.sleep(1)
    raise AssertionError('Expected page text not found: '+target)

assert sh('settings','get','global','airplane_mode_on')=='1'
assert sh('getprop','ro.kernel.qemu')=='1' and api==35
for lang,begin,title,validation in [
    ('en','Get Started','Choose your @nickname','Nickname must contain at least 3 characters.'),
    ('mk','Започни','Избери @прекар','Прекарот мора да има најмалку 3 знаци.'),
    ('sq','Fillo','Zgjidh @nofkën','Nofka duhet të ketë të paktën 3 karaktere.')]:
    sh('cmd','locale','set-app-locales',app,'--user','0','--locales',lang)
    launch(lang,True)
    nodes=page(begin)
    assert tap(find(nodes,start))
    time.sleep(3)
    nick=page(title)
    assert fields(nick) and tap(fields(nick)[0])
    sh('input','text','ab')
    key('KEYCODE_ENTER')
    page(validation)
    record('translation',lang=lang,title_verified=True,short_name_rejected=True)

sh('wm','size','720x1280')
sh('wm','density','360')
sh('settings','put','system','font_scale','1.6')
time.sleep(2)
launch('small_large_font',True)
page('Fillo')
record('small_large_font',visible=True)
info=sh('dumpsys','package',app)
for perm in ['CAMERA','RECORD_AUDIO','POST_NOTIFICATIONS']:
    assert not re.search('android.permission.'+perm+': granted=true',info)
errors=adb('logcat','-d','-s','flutter:E')
assert 'Unhandled Exception' not in errors
assert 'Process: '+app not in adb('logcat','-d','-b','crash')
assert app not in sh('dumpsys','activity','lastanr')
record('completed',crashes=0,anr=0,permissions_granted=0)
