// Run with node tests/inbox.workerd.mjs after npm install (Miniflare 4).
import { Miniflare, Response } from "miniflare";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { once } from "node:events";
import { EventEmitter } from "node:events";
const source = readFileSync(new URL("../src/index.js",import.meta.url),"utf8");
const opts = {
 modules:true, script:source, compatibilityDate:"2026-07-30",
 durableObjects:{RELAY:{className:"RelayRoom",useSQLite:true}},
 bindings:{DIRECTORY_URL:"https://directory.test",RELAY_SHARED_SECRET:"test-only-credential",
 ACCOUNT_DELETION_SECRET:"d".repeat(40), GUARD_MODERATOR_ACTION_SECRET:"g".repeat(40)},
 outboundService: async req => {
   assert.equal(req.url,"https://directory.test/v1/internal/relay-auth");
   return Response.json({ok:(await req.json()).signature==="fixture"});
 }
};
const mf = new Miniflare({workers:[{name:"relay",...opts}]});
const encoder = new TextEncoder();

function makeEnvelope(recipient, payload = "payload") {
  const token = encoder.encode("test-token");
  const route = encoder.encode(recipient);
  const body = encoder.encode(payload);

  const bytes = new Uint8Array(
    2 + 4 + 2 + token.length + 2 + route.length + 4 + body.length,
  );

  const view = new DataView(bytes.buffer);
  let offset = 0;

  view.setUint16(offset, 1, false);
  offset += 2;

  view.setUint32(offset, 3600, false);
  offset += 4;

  view.setUint16(offset, token.length, false);
  offset += 2;
  bytes.set(token, offset);
  offset += token.length;

  view.setUint16(offset, route.length, false);
  offset += 2;
  bytes.set(route, offset);
  offset += route.length;

  view.setUint32(offset, body.length, false);
  offset += 4;

  bytes.set(body, offset);

  return bytes;
}
async function open(peer,auth=true) {
 const res=await mf.dispatchFetch("http://example.test/v1/connect?peer="+peer,{headers:{Upgrade:"websocket"}});
 assert.equal(res.status,101);
 const socket=res.webSocket, q=[], e=new EventEmitter();
 socket.addEventListener("message",m=>{q.push(m.data);e.emit("ready")});
 socket.addEventListener("close",m=>{q.push("closed:"+m.code);e.emit("ready")});
 socket.accept();
 const next=async()=>{
   if(!q.length) await once(e,"ready",{signal:AbortSignal.timeout(4000)});
   return q.shift();
 };
 const challenge=(await next()).split(":")[1];
 socket.send("STELLAR_RELAY_AUTH_RESPONSE_V1:"+JSON.stringify({challenge,deviceId:1,registrationId:1,signature:auth?"fixture":"bad"}));
 const reply=await next();
 assert.equal(reply,auth?"STELLAR_RELAY_AUTH_OK_V1":"closed:1008");
 return {socket,next,q};
}
async function send(s,token,bytes,kind="message"){
 s.socket.send("STELLAR_RELAY_SEND_V1:"+token+"|"+kind);
 s.socket.send(bytes);
 assert.equal(await s.next(),"STELLAR_RELAY_SEND_OK_V1:"+token);
}
async function receive(r,from,bytes){
 const frame=await r.next();
 assert.match(frame,/^STELLAR_RELAY_DELIVERY_V1:\d+$/);
 const id=Number(frame.split(":")[1]);
 assert.equal(await r.next(),"STELLAR_RELAY_SENDER_V1:"+from);
 assert.deepEqual(new Uint8Array(await r.next()),bytes);
 return id;
}
async function ack(r,id){
 r.socket.send("STELLAR_RELAY_ACK_V1:"+id);
 assert.equal(await r.next(),"STELLAR_RELAY_ACK_OK_V1:"+id);
}
try {
 const old=makeEnvelope("maria","pending");
 // Seed a pre-cutover database with the previous global routing semantics.
 const legacy=source.replace("this.sharded = Boolean(ctx.id && env.RELAY);","this.sharded = false;")
   .replace("const stub = peerRoom(env, peer);",'const stub = env.RELAY.get(env.RELAY.idFromName("global"));');
 await mf.setOptions({workers:[{name:"relay",...opts,script:legacy}]});
 const previous=await open("peter");
 await send(previous,"pending",old);
 for(let i=0;i<70;i++) await send(previous,"old"+i,makeEnvelope("batch","row"+i));
 previous.socket.close();
 await mf.setOptions({workers:[{name:"relay",...opts}]});
 const batch=await open("batch");
 const pendingIds=[];
 for(let i=0;i<70;i++) pendingIds.push(await receive(batch,"peter",makeEnvelope("batch","row"+i)));
 for(const id of pendingIds) await ack(batch,id);
 console.log("PASS paginated legacy delivery");
 const maria=await open("maria");
 const oldId=await receive(maria,"peter",old);
 assert.ok(oldId<2**42);
 const peter=await open("peter");
 await send(peter,"pending",old);
 const fresh=makeEnvelope("maria","fresh");
 await send(peter,"fresh",fresh);
 const newId=await receive(maria,"peter",fresh);
 assert.ok(newId>2**42);
 await ack(maria,oldId);
 maria.socket.close();
 const again=await open("maria");
 assert.equal(await receive(again,"peter",fresh),newId);
 await ack(again,newId);
 console.log("PASS existing queue, old receipt retry, overlapping IDs and new queue");
 assert.equal((await mf.dispatchFetch("http://example.test/_inbox/deliver",{method:"POST"})).status,404);
 assert.equal((await mf.dispatchFetch("http://example.test/v1/connect?peer=bad!")).status,400);
 const a=await open("alice");
 const b=await open("bob");
 const msg=makeEnvelope("bob");
 await send(a,"hello",msg);
 const id=await receive(b,"alice",msg);
 assert.ok(id>2**42);
 const c=await open("carol");
 await ack(c,id);
 b.socket.close();
 await open("bob",false);
 const b2=await open("bob");
 assert.equal(await receive(b2,"alice",msg),id);
 await ack(b2,id);
 await send(a,"hello",msg);
 const sig=makeEnvelope("bob","signal");
 await send(a,"sig_"+"a".repeat(32),sig,"receipt");
 await ack(b2,await receive(b2,"alice",sig));
 console.log("PASS auth, isolated ACK, reconnect, deduplication, signal");
 const uploadId=crypto.randomUUID();
 const bytes=makeEnvelope("bob","x".repeat(1100000));
 const size=128*1024, chunkCount=Math.ceil(bytes.length/size);
 const start="STELLAR_UPLOAD_START_V1:"+JSON.stringify({uploadId,recipient:"bob",receiptId:"attachment",totalBytes:bytes.length,chunkCount});
 a.socket.send(start);
 assert.match(await a.next(),/"type":"started"/);
 for(let i=0;i<chunkCount;i++){
   const part=bytes.subarray(i*size,(i+1)*size);
   const frame=Buffer.alloc(53+part.length);
   frame.write("STUP1"+uploadId);
   frame.writeUInt32BE(i,41);
   frame.writeUInt32BE(chunkCount,45);
   frame.writeUInt32BE(bytes.length,49);
   frame.set(part,53);
   a.socket.send(frame);
   assert.match(await a.next(),/"type":"chunk"/);
   if (i===0) {
     a.socket.send(start);
     assert.match(await a.next(),/"receivedIndexes":\[0\]/);
     await send(a,"parallel",msg);
     await ack(b2,await receive(b2,"alice",msg));
   }
 }
 a.socket.send("STELLAR_UPLOAD_DONE_V1:"+JSON.stringify({uploadId}));
 assert.match(await a.next(),/"type":"done"/);
 const fid=Number((await b2.next()).split(":")[1]);
 assert.equal(await b2.next(),"STELLAR_RELAY_SENDER_V1:alice");
 const parts=[];
 for(let i=0;i<3;i++){
   assert.equal(await b2.next(),"STELLAR_RELAY_CHUNK_V1:"+fid+":"+i+":3");
   parts.push(Buffer.from(await b2.next()));
 }
 assert.ok(Buffer.concat(parts).equals(Buffer.from(bytes)));
 await ack(b2,fid);
 console.log("PASS upload, resume, chat while uploading, chunk reassembly");
 const group=await Promise.all(["carol","dave","erin"].map(async peer=>makeEnvelope(peer,"group")));
 for(const [i,bytes] of group.entries()) await send(a,"group_"+i,bytes);
 await ack(c,await receive(c,"alice",group[0]));
 const d=await open("dave");
 await ack(d,await receive(d,"alice",group[1]));
 console.log("PASS group fanout and offline receiver");
 const revoke=await mf.dispatchFetch("http://example.test/v1/internal/guard-theft-cleanup",{
   method:"POST",headers:{Authorization:"Bearer "+"g".repeat(40)},
   body:JSON.stringify({nickname:"alice",caseId:crypto.randomUUID()})});
 assert.equal(revoke.status,200);
 assert.equal(await a.next(),"closed:1008");
 const erin=await open("erin");
 await send(c,"after",makeEnvelope("erin","new"));
 await ack(erin,await receive(erin,"carol",makeEnvelope("erin","new")));
 console.log("PASS Guard closes sender and cleans recipient queues");

 const writer=await open("writer");
 const x=await open("reader"), y=await open("reader");
 const content=makeEnvelope("reader");
 await send(writer,"both",content);
 const both=await Promise.all([receive(x,"writer",content),receive(y,"writer",content)]);
 assert.equal(both[0],both[1]);
 await Promise.all([ack(x,both[0]),ack(y,both[1])]);
 const expired=makeEnvelope("reader","expired");
 new DataView(expired.buffer).setUint32(2,0);
 await send(writer,"sig_"+"0".repeat(32),expired,"receipt");
 const call=makeEnvelope("reader","call");
 await send(writer,"sig_"+"1".repeat(32),call,"receipt");
 const delayed=await receive(x,"writer",call);
 await ack(y,await receive(y,"writer",call));
 const solo=await open("solo");
 const soloSignal=makeEnvelope("solo","signal");
 await send(writer,"sig_"+"2".repeat(32),soloSignal,"receipt");
 const late=await receive(solo,"writer",soloSignal);
 await new Promise(resolve=>setTimeout(resolve,2250));
 await send(writer,"follow",makeEnvelope("solo","next"));
 await ack(solo,await receive(solo,"writer",makeEnvelope("solo","next")));
 await ack(solo,late);
 await ack(x,delayed);
 console.log("PASS multiple sessions, zero TTL and delayed ACK");
 for(const target of ["deleted","guarded"]) {
 const sourceSocket=await open("from_"+target);
 const uploadId=crypto.randomUUID();
 const bytes=makeEnvelope(target,"x".repeat(1100000));
 const size=128*1024, chunkCount=Math.ceil(bytes.length/size);
 const start="STELLAR_UPLOAD_START_V1:"+JSON.stringify({uploadId,recipient:target,receiptId:"attachment",totalBytes:bytes.length,chunkCount});
 sourceSocket.socket.send(start);
 assert.match(await sourceSocket.next(),/"type":"started"/);
 for(let i=0;i<chunkCount;i++){
   const part=bytes.subarray(i*size,(i+1)*size);
   const frame=Buffer.alloc(53+part.length);
   frame.write("STUP1"+uploadId);
   frame.writeUInt32BE(i,41);
   frame.writeUInt32BE(chunkCount,45);
   frame.writeUInt32BE(bytes.length,49);
   frame.set(part,53);
   sourceSocket.socket.send(frame);
   assert.match(await sourceSocket.next(),/"type":"chunk"/);
}

 let revoke;
 if(target==="deleted"){
 const ns=await mf.getDurableObjectNamespace("RELAY","relay");
revoke=await ns.get(ns.idFromName("global")).fetch("https://relay.internal/v1/internal/account-delete",{method:"POST",headers:{Authorization:"Bearer "+"d".repeat(40)},body:JSON.stringify({nickname:target,requestId:crypto.randomUUID()})});

 } else {
 revoke=await mf.dispatchFetch("http://example.test/v1/internal/guard-theft-cleanup",{
   method:"POST",headers:{Authorization:"Bearer "+"g".repeat(40)},
   body:JSON.stringify({nickname:target,caseId:crypto.randomUUID()})});

 }
 assert.equal(revoke.status,200);
 sourceSocket.socket.send(start);
 assert.match(await sourceSocket.next(),/UPLOAD_ERROR/);
 sourceSocket.socket.send("STELLAR_UPLOAD_DONE_V1:"+JSON.stringify({uploadId}));
 assert.match(await sourceSocket.next(),/unknown_transfer/);
 console.log("PASS in-flight upload purge",target);
 }
} finally {await mf.dispose()}
