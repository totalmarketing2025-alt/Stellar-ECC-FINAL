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
def snap(step,attempts=2):
    nodes=[]
    for _ in range(attempts):
        nodes=read()
        if any(label(n) for n in nodes) or not fg():break
        time.sleep(1)
    # On these anonymous pages retain only static onboarding labels and rectangles.
    # Never export the XML, input values or any other app's accessibility nodes.
    visible=[]
    for n in nodes:
        if n.get('password')=='true' or n in fields(nodes):continue
        txt=label(n)
        if not txt or len(txt)>184:continue
        if any(t in txt.lower() for t in ('private','ephemeral','fast','phone number','restore','recovery','ник','обнов','започ','почни','приват','llogari','rikuper','nickname','започни','fillo','characters','continue','vazhdo','продолжи','enter a','select a','something went wrong','could not')):
            visible.append([txt,at(n)])
    state='welcome' if find(nodes,start) else 'restore' if find(nodes,pick) else 'nickname' if any('choose your @nickname' in label(n).lower() for n in nodes) else 'other'
    record(step,foreground=fg(),alive=bool(sh('pidof',app)),state=state,fields=len(fields(nodes)),nodes=len(nodes),labels=visible[:13])
    return nodes
def tap(n):
    if n is None:return False
    xy=at(n)
    if len(xy)!=4 or not fg():return False
    l,t,r,b=xy
    sh('input','tap',(l+r)//2,(t+b)//2)
    time.sleep(.8)
    return True
def checks():
    record('offline',airplane=sh('settings','get','global','airplane_mode_on'),wifi=sh('settings','get','global','wifi_on'),mobile=sh('settings','get','global','mobile_data'))
    launch('cold',True)
    nodes=snap('welcome',4)
    if not find(nodes,start):
        time.sleep(7)
        nodes=snap('welcome_retry',3)
    key('KEYCODE_HOME')
    launch('resume')
    nodes=snap('welcome_after_home')
    if tap(find(nodes,restore)):
        controls=snap('restore_screen')
        if tap(find(controls,submit)):
            controls=snap('restore_without_file',1)
        key('KEYCODE_BACK')
        snap('restore_back')
        launch('restart_restore',True)
        nodes=snap('after_restore_restart',3)
    if tap(find(nodes,start)):
        time.sleep(4)
        nick=snap('nickname_offline',3)
        if fields(nick):
            tap(fields(nick)[0])
            sh('input','text','ab')
            key('KEYCODE_ENTER')
            nick=snap('two_letter_validation')
            key('KEYCODE_HOME')
            launch('resume_nick')
            nick=snap('resume_nickname')
            record('draft_retained',two_chars=any(n.get('text','').endswith('ab') for n in fields(nick)))
            key('KEYCODE_BACK')
            snap('nickname_back')
    launch('restart',True)
    snap('restart_offline',3)
    sh('settings','put','system','accelerometer_rotation','0')
    sh('settings','put','system','user_rotation','1')
    time.sleep(2)
    snap('landscape')
    sh('settings','put','system','user_rotation','0')
    sh('wm','size','720x1280')
    sh('wm','density','360')
    sh('settings','put','system','font_scale','1.6')
    time.sleep(2)
    launch('small_large_font',True)
    snap('small_large_font_welcome',3)
    sh('wm','size','reset')
    sh('wm','density','reset')
    sh('settings','put','system','font_scale','1.0')
    if api>=33:
        for lang in ['mk','sq']:
            sh('cmd','locale','set-app-locales',app,'--user','0','--locales',lang)
            launch('locale_'+lang,True)
            nodes=snap('locale_'+lang+'_welcome',3)
            if tap(find(nodes,start)):
                time.sleep(4)
                snap('locale_'+lang+'_nickname')
    info=sh('dumpsys','package',app)
    record('permissions',**{key:bool(re.search('android.permission.'+key+': granted=true',info)) for key in ['CAMERA','RECORD_AUDIO','POST_NOTIFICATIONS']})
try:
    checks()
finally:
    raw=adb('logcat','-d','-b','crash')
    errors=adb('logcat','-d','-s','flutter:E')
    record('diagnostics',crash_entries=raw.count('Process: '+app),unhandled=errors.count('Unhandled Exception'),overflows=errors.count('overflowed by'),anrs=sh('dumpsys','activity','lastanr').count(app))
