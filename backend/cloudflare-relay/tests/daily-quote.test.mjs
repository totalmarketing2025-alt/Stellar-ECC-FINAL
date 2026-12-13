import test from "node:test";
import assert from "node:assert/strict";
import worker, { ModerationRoom } from "../src/index.js";

function harness(t) {
  let state, latest, writes = 0;
  const sql = {
    exec(query, ...args) {
      const q = query.trim();
      let rows = [];
      if (q.startsWith("SELECT day, last_index")) rows = state ? [state] : [];
      else if (q.startsWith("SELECT title, message")) rows = latest ? [latest] : [];
      else if (q.startsWith("INSERT OR REPLACE INTO daily_quote_state")) {
        state = { day: args[0], last_index: args[1] };
      } else if (q.startsWith("INSERT INTO moderation_broadcasts")) {
        latest = { title: args[1], message: args[2], created_at: args[3] };
        writes++;
      } else if (!/^(CREATE TABLE|ALTER TABLE|DELETE FROM|SELECT broadcast_id)/.test(q)) {
        throw new Error(q);
      }
      return { toArray: () => rows };
    },
  };
  const room = new ModerationRoom({ storage: { sql, transactionSync: fn => fn() }, waitUntil() {} }, {});
  const env = { MODERATION: {
    idFromName: name => name,
    get(id) {
      assert.equal(id, "global");
      return { fetch: (url, init) => room.fetch(new Request(url, init)) };
    },
  } };
  let now;
  t.mock.method(Date, "now", () => now);
  return {
    run(iso) {
      now = Date.parse(iso);
      return worker.scheduled({ scheduledTime: now }, env);
    },
    setLatest: item => { latest = item; },
    latest: () => latest,
    writes: () => writes,
  };
}

for (const [day, hour] of [["2026-03-29", "06"], ["2026-10-25", "07"]]) {
  test("08:07 Skopje on " + day + " survives duplicate triggers and expiry", async t => {
    const h = harness(t);
    await h.run(day + "T" + hour + ":06:00Z");
    assert.equal(h.writes(), 0);
    const due = day + "T" + hour + ":07:00Z";
    await Promise.all([h.run(due), h.run(due)]);
    assert.equal(h.writes(), 1);
    assert.equal(h.latest().title, "Quote of the Day | " + day);
    assert.match(h.latest().message, /— Stellar[\s\S]+stellarecc\.com\/#download$/);
    h.setLatest(null);
    await h.run(day + "T18:07:00Z");
    assert.equal(h.writes(), 1);
  });
}

test("late recovery preserves a newer manual broadcast and resumes next day", async t => {
  const h = harness(t);
  h.setLatest({ title: "Manual", created_at: Date.parse("2026-12-13T08:00:00Z") });
  await h.run("2026-12-13T09:07:00Z");
  assert.equal(h.writes(), 0);
  await h.run("2026-12-14T13:07:00Z");
  assert.equal(h.writes(), 1);
});

test("migration skips today's legacy quote even if posted early", async t => {
  const h = harness(t);
  h.setLatest({ title: "Quote of the Day | 2026-12-13", created_at: 0 });
  await h.run("2026-12-13T07:07:00Z");
  assert.equal(h.writes(), 0);
});

test("public requests cannot invoke the internal publisher", async () => {
  const r = await worker.fetch(new Request("https://moderation.internal/daily-quote", { method: "POST" }), {});
  assert.equal(r.status, 404);
});
