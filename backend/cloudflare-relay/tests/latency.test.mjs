import test from "node:test";
import assert from "node:assert/strict";
const { DatabaseSync } = await import("node:sqlite").catch(error => {
  if (error.code !== "ERR_UNKNOWN_BUILTIN_MODULE") throw error;
  return {};
});
const sqliteTest = DatabaseSync ? test : test.skip;
import worker, { RelayRoom } from "../src/index.js";

function setup(t) {
  const db = new DatabaseSync(":memory:");
  t.after(() => db.close());
  const sql = { exec(query, ...params) {
    const stmt = db.prepare(query);
    return stmt.all(...params);
  }};
  const room = new RelayRoom({storage: {sql}}, {});
  const insert = (recipient, value) => sql.exec(
    "INSERT INTO relay_queue(recipient,envelope,created_at,expires_at) VALUES(?,?,?,?)",
    recipient, new Uint8Array([value]), Date.now(), Date.now()+60000);
  return { room, sql, insert };
}

sqliteTest("burst skips in-flight rows, reconnect and window expiry replay until ACK", async t => {
  const {room,sql,insert} = setup(t);
  const seen = [];
  const send = value => { if (typeof value !== "string") seen.push(value[0]); };
  const socket = {send};
  insert("bob", 100);
  for(let i=1;i<=10;i++) {
    insert("alice",i);
    assert.equal(await room.flushQueue(socket,"alice"),true);
  }
  assert.deepEqual(seen,[1,2,3,4,5,6,7,8,9,10]);
  await room.flushQueue({send},"alice");
  assert.equal(seen.length,20);
  room.flushWindows.get(socket).until = 0;
  await room.flushQueue(socket,"alice");
  assert.equal(seen.length,30);
  assert.match(sql.exec("EXPLAIN QUERY PLAN SELECT * FROM relay_queue WHERE recipient=? AND id>? ORDER BY id","alice",0)[0].detail,/relay_recipient_id/);
});

sqliteTest("interrupted socket retries unsent data and preserves durable rows", async t => {
  const {room,insert,sql} = setup(t);
  insert("alice",1);
  const socket = {send() {throw Error("disconnect");}};
  assert.equal(await room.flushQueue(socket,"alice"),false);
  const seen = [];
  socket.send = frame => seen.push(frame);
  await room.flushQueue(socket,"alice");
  assert.equal(seen.at(-1)[0],1);
  assert.equal(sql.exec("SELECT count(*) n FROM relay_queue")[0].n,1);
});

test("tag lookup retains legacy sockets and avoids repeated full scans", t => {
  const room = Object.create(RelayRoom.prototype);
  room.ctx = {};
  const legacy = {readyState:1}, modern = {readyState:1};
  let scans = 0;
  room.ctx.getWebSockets = tag => tag ? [modern] : (++scans,[modern,legacy]);
  room.ctx.getTags = ws => ws === modern ? ["alice"] : [];
  assert.deepEqual(room.recipientSockets("alice"),[modern,legacy]);
  legacy.readyState = 3;
  assert.deepEqual(room.recipientSockets("alice"),[modern]);
  assert.equal(scans,1);
});

test("health identifies the deployed relay revision", async () => {
  const res = await worker.fetch(new Request("https://relay.test/health"),{});
  assert.equal((await res.json()).relayRevision,"reports-only-52");
});

test("legacy private copies never access storage or the moderation service", async () => {
  for (const url of ["/v1/messages", "/v1/messages/a/attachment",
      "/v1/moderation/received-messages", "/v1/moderation/received-messages/a/attachment"]) {
    const request = new Request("https://test.invalid"+url, {method:"POST",body:"test"});
    const response = await worker.fetch(request, {});
    assert.equal(response.status, 204);
    assert.equal(request.bodyUsed, false);
  }
});

test("report and profile routes still reach the authenticated moderation service", async () => {
  const env = {MODERATION: {idFromName: name => name, get: () => ({
    fetch: async req => new Response(new URL(req.url).pathname),
  })}};
  for (const [path,method] of [["/v1/moderation/reports","POST"],
      ["/v1/moderation/admin/reports","GET"], ["/v1/moderation/admin/users","GET"]]) {
    const response = await worker.fetch(new Request("https://test.invalid"+path,{method}),env);
    assert.equal(await response.text(),path);
  }
});
