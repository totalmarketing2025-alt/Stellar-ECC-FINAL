import test from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { RelayRoom } from "../src/index.js";

test("age out routes and receipts while retaining pending and recent IDs",async t=>{
  const db=new DatabaseSync(":memory:");
  t.after(()=>db.close());
  const sql={exec(query,...args){
    const rows=db.prepare(query).all(...args);
    rows.one=()=>{assert.equal(rows.length,1);return rows[0]};
    rows.toArray=()=>rows;
    return rows;
  }};
  sql.exec("CREATE TABLE relay_routes(token TEXT PRIMARY KEY, peer TEXT NOT NULL, legacy_hash TEXT)");
  sql.exec("INSERT INTO relay_routes VALUES('prior','bob',NULL)");
  let alarm;
  const room=new RelayRoom({id:{equals:()=>false},waitUntil:p=>p,
    storage:{sql,getAlarm:async()=>alarm??null,setAlarm:async n=>{alarm=n}}},{RELAY:{idFromName:x=>x}});
  const now=Date.now();
  assert.ok(sql.exec("SELECT until_ms FROM relay_routes").one().until_ms>now);
  sql.exec("INSERT INTO relay_routes VALUES('old','bob',NULL,1)");
  sql.exec("INSERT INTO relay_queue(recipient,envelope,created_at,expires_at) VALUES ('bob',X'00',1,?)",now+60000);
  for(const [id,age] of [[1,1],[2,1],[3,now]]) {
    sql.exec("INSERT INTO relay_send_receipts VALUES ('alice',?,'bob','hash',?,?)",String(id),id,age);
  }
  await room.alarm();
  assert.deepEqual([...sql.exec("SELECT delivery_id FROM relay_send_receipts ORDER BY delivery_id")].map(r=>r.delivery_id),[1,3]);
  assert.equal(sql.exec("SELECT token FROM relay_routes").one().token,"prior");
  assert.ok(alarm>now);
});
