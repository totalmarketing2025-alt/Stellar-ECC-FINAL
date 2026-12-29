import {test} from 'node:test';
import assert from 'node:assert/strict';
import {DatabaseSync} from 'node:sqlite';
import worker, {ModerationRoom, RelayRoom} from '../src/index.js';

function fixture() {
  const db = new DatabaseSync(':memory:');
  const sql = {exec(query,...args) {
    const rows = db.prepare(query).all(...args);
    return {toArray:()=>rows,one:()=>rows[0]};
  }};
  const storage = {sql, get:async key=>key==='moderation-admin-session:ok'
    ? {role:'admin',expiresAt:Date.now()+60000}:null};
  return new ModerationRoom({storage},{DIRECTORY_URL:'https://directory.test',RELAY_SHARED_SECRET:'test'});
}
const internal = 'https://moderation.internal/presence';
const users = 'https://relay.test/v1/moderation/admin/users';
const headers = {Authorization:'Bearer ok'};
async function snapshot(room,t) {
  t.mock.method(globalThis,'fetch',async()=>Response.json({
    users:['alice','bob','carol','dave','alice'],
    accounts:[{nickname:'alice',registeredAt:Date.now()-500000,registrationId:1},
      {nickname:'bob',platforms:['android']},{nickname:'dave',registrationId:2}]
  }));
  const result = await room.fetch(new Request(users,{headers}));
  assert.equal(result.headers.get('cache-control'),'no-store');
  return (await result.json()).presence;
}
function event(room,fields={}) {
  const now=Date.now();
  return room.fetch(new Request(internal,{method:'POST',body:JSON.stringify({
    sid:'one',nickname:'alice',registration:1,device:1,platform:'android',
    version:'0.2.0+57',started:now-5000,at:now,...fields
  })}));
}
test('admin only, no public presence injection',async()=>{
  const room=fixture();
  assert.equal((await room.fetch(new Request(users))).status,401);
  assert.equal((await worker.fetch(new Request(internal,{method:'POST'}),{})).status,404);
  assert.equal((await room.fetch(new Request(users.replace('users','dashboard'),{headers}))).status,200);
});
test('unique accounts, multi-platform, closed and missing sessions, re-registration',async t=>{
  const room=fixture();
  await event(room);
  await event(room,{closed:true});
  await event(room,{sid:'two',platform:'windows',device:2});
  await event(room,{sid:'three',nickname:'bob',closed:true});
  await event(room,{sid:'four',nickname:'dave'});
  const {profiles,totals}=await snapshot(room,t);
  assert.equal(totals.total,4);
  assert.deepEqual([totals.online,totals.offline,totals.unknown],[1,1,2]);
  assert.deepEqual([totals.windows,totals.android,totals.active1],[1,2,2]);
  assert.equal(profiles[0].devices,1);
  assert.equal(profiles[3].lastSeen,null);
  assert.equal(totals.growth[6],1);
});
test('expiry, old clients, and delayed heartbeat after a close',async t=>{
  const room=fixture();
  const now=Date.now();
  await event(room);
  await event(room,{sid:'old',nickname:'bob',platform:'unknown'});
  await event(room,{sid:'end',nickname:'carol',closed:true});
  await event(room,{sid:'end',nickname:'carol',at:now+1000});
  t.mock.method(Date,'now',()=>now+151000);
  const {profiles}=await snapshot(room,t);
  assert.deepEqual(profiles.map(p=>p.status),['unknown','unknown','offline','unknown']);
  assert.ok(profiles[2].lastSeen < now+1000);
});
test('only authenticated sockets update presence and repetitive signals are throttled',async()=>{
  const sent=[];
  const relay=Object.create(RelayRoom.prototype);
  relay.ctx={waitUntil:()=>{}};
  relay.env={MODERATION:{idFromName:x=>x,get:()=>({fetch:async(url,opts)=>{
    assert.equal(url,internal);sent.push(JSON.parse(opts.body));return new Response(null);
  }})}};
  let a={presenceId:'demo',peer:'alice'};
  const ws={deserializeAttachment:()=>a,serializeAttachment:v=>{a=v}};
  relay.recordPresence(ws);
  assert.equal(sent.length,0);
  a.authenticated=true;
  relay.recordPresence(ws);
  relay.recordPresence(ws);
  relay.recordPresence(ws,true);
  assert.deepEqual(sent.map(e=>e.closed),[false,true]);
});

test('usage totals stay aggregated and outside the public router', async()=>{
  const room=fixture();
  for (const kind of ['accepted','accepted','acknowledged','voice','video','ended'])
    await room.fetch(new Request('https://moderation.internal/metric',{method:'POST',body:kind}));
  const path=users.replace('users','dashboard');
  assert.equal((await room.fetch(new Request(path))).status,401);
  const {stats}=await (await room.fetch(new Request(path,{headers}))).json();
  assert.deepEqual(stats.usage,{accepted:2,acknowledged:1,voice:1,video:1,ended:1});
});

test('authenticated WebSocket through ModerationRoom to admin directory',async t=>{
  const room=fixture(), jobs=[], received=[];
  const relay=Object.create(RelayRoom.prototype);
  relay.ctx={storage:{get:async()=>null},waitUntil:p=>jobs.push(p)};
  relay.env={...room.env,MODERATION:{idFromName:x=>x,get:()=>({
    fetch:(url,init)=>room.fetch(new Request(url,init))
  })}};
  relay.flushQueue=async()=>{};
  let now=Date.now();
  t.mock.method(Date,'now',()=>now);
  t.mock.method(globalThis,'fetch',async url=>url.endsWith('/relay-auth')
    ? Response.json({ok:true}) : Response.json({users:['alice']}));
  let a={peer:'alice',authenticated:false,challenge:'test',authState:'challenge-sent',challengeExpiresAt:now+10000};
  const ws={deserializeAttachment:()=>a,serializeAttachment:v=>{a=v},send:v=>received.push(v),close(){}};
  await relay.webSocketMessage(ws,'STELLAR_RELAY_AUTH_RESPONSE_V1:'+JSON.stringify({
    deviceId:1,registrationId:1,challenge:'test',signature:'fixture'
  }));
  await Promise.all(jobs);
  assert.deepEqual(received,['STELLAR_RELAY_AUTH_OK_V1']);
  const user=async()=> (await (await room.fetch(new Request(users,{headers}))).json()).presence.profiles[0];
  assert.equal((await user()).status,'online');
  now+=120000;
  relay.ctx.id={equals:val=>val==='inbox-v1:alice'};
  relay.ctx.getWebSockets=()=>[ws];
  ws.readyState=1;
  room.env.RELAY=relay.env.RELAY={idFromName:name=>name,get:()=>relay};
  await Promise.all(jobs);
  assert.equal((await user()).lastSeen,now);
  assert.deepEqual((await user()).platforms,[]);
  await relay.webSocketClose(ws);
  await Promise.all(jobs);
  assert.equal((await user()).status,'offline');
});

function api(room,path,init={headers}) {
  const env={MODERATION:{get:()=>room,idFromName:x=>x}};
  return worker.fetch(new Request(users.replace('/users','/'+path),init),env);
}
test('admin tools enforce role and method and exclude private metrics',async()=>{
  const room=fixture();
  for(const path of ['resources','activity','security/connections','ai/review']){
    const method=path==='ai/review'?'POST':'GET';
    assert.equal((await api(room,path,{method})).status,401);
    assert.equal((await api(room,path,{method:method==='GET'?'POST':'GET',headers})).status,405);
  }
  assert.equal((await worker.fetch(new Request('https://moderation.internal/metric',{method:'POST'}),{})).status,404);
});
test('AI receives only selected redacted report text and cannot decide a case',async()=>{
  const room=fixture(), id=crypto.randomUUID();
  const sql=room.ctx.storage.sql;
  sql.exec('INSERT INTO moderation_reports VALUES (?,?,?,?,?,?,?,?)',id,'alice','bob','Other','mail x@example.org or +38970111111','open',1,1);
  const review=()=>api(room,'ai/review',{method:'POST',headers,body:JSON.stringify({reportId:id})});
  assert.equal((await review()).status,503);
  room.env.AI={run:async(model,{messages})=>{
    assert.equal(messages.length,1);
    assert.equal(messages[0].content,'mail [email] or [number]');
    return {response:'unsafe\nS1'};
  }};
  const r=await review();
  assert.deepEqual(await r.json(),{flagged:true,codes:['S1'],reviewRequired:true});
  assert.equal((await review()).status,429);
  assert.equal(sql.exec('SELECT status FROM moderation_reports').one().status,'open');
  const activity=await (await api(room,'activity')).json();
  assert.equal(activity.events[0].action,'AI report review');
  assert.equal((await (await api(room,'security/connections')).json()).events.length,0);
});
test('security history is filtered, bounded, and cursor-paginated',async()=>{
  const room=fixture();
  for(let n=0;n<105;n++)room.ctx.storage.sql.exec('INSERT INTO admin_events VALUES(?,?,?,?,?)',Date.now(),'Sign in','admin',200,1);
  const page=await (await api(room,'security/connections')).json();
  assert.equal(page.events.length,100);
  const rest=await (await api(room,'security/connections?before='+page.next)).json();
  assert.equal(rest.events.length,5);
  assert.equal(rest.next,null);
  assert.equal((await api(room,'activity?before=invalid')).status,400);
});
test('resources return partial data without credentials and cache inventory',async t=>{
  const room=fixture();
  let calls=0;
  room.env.MODERATION_ATTACHMENTS={list:async()=>{calls++;return {objects:[{size:42}],truncated:true};}};
  t.mock.method(globalThis,'fetch',async()=>Response.json({ok:true}));
  const r=await (await api(room,'resources')).json();
  assert.equal(r.metrics['R2 data bytes (first 1000)'],42);
  assert.equal(r.metrics.Directory,'Online');
  assert.ok(r.errors.length);
  await api(room,'resources');
  assert.equal(calls,1);
});
test('Cloudflare analytics scope and partial failures do not expose credentials',async t=>{
  const room=fixture();
  room.env.CF_METRICS_TOKEN='secret-value';
  room.env.CF_METRICS_ACCOUNT='account-test';
  t.mock.method(globalThis,'fetch',async(url,init)=>{
    if (String(url).endsWith('/health')) return Response.json({ok:true});
    assert.equal(init.headers.Authorization,'Bearer secret-value');
    const parsed=JSON.parse(init.body);
    if (!parsed.query.includes('workersInvocationsAdaptive')) return Response.json({errors:[{message:'secret-value'}]});
    return Response.json({data:{viewer:{accounts:[{rows:[{sum:{requests:11,errors:1},quantiles:{cpuTimeP50:22,cpuTimeP99:93}}]}]}}});
  });
  const r=await (await api(room,'resources')).json();
  assert.equal(r.metrics['Relay requests'],11);
  assert.ok(r.errors.length);
  assert.ok(!JSON.stringify(r).includes('secret-value'));
});
