// Run the checked-in Workers entirely on a disposable loopback interface.
import { createRequire } from "node:module";
import { readFileSync, writeFileSync, rmSync, existsSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { once } from "node:events";
import assert from "node:assert/strict";
const require = createRequire(new URL("../backend/cloudflare-relay/package.json", import.meta.url));
const { Miniflare, Response, Log, LogLevel } = require("miniflare");
if (process.env.RUNNER_ENVIRONMENT !== "github-hosted") throw Error("Disposable hosts only");
const load = path => readFileSync(path, "utf8");
const source = load("test/chat_alice_bob_relay_test.dart");
const test = "qa/local_relay_test.dart";
assert(!existsSync(test));
const fixture = source
  .replace("wss://stellar-ecc-final.totalmarketing2025.workers.dev/v1/connect", "ws://127.0.0.1:18789/v1/connect")
  .replace("https://stellar-ecc-directory.totalmarketing2025.workers.dev", "http://127.0.0.1:18789")
  .replace("STELLAR_LIVE_RELAY_TEST", "STELLAR_LOCAL_RELAY_TEST");
assert.equal((fixture.match(/127\.0\.0\.1:18789/g) ?? []).length, 2);
assert(!/workers\.dev|https:|wss:|STELLAR_LIVE_RELAY_TEST/.test(fixture));
// Match the pinned local runtime used by backend/cloudflare-relay/tests/inbox.workerd.mjs.
// This has no effect on either worker's production compatibility date.
const config = { modules: true, compatibilityDate: "2026-07-30" };
const secret = randomBytes(32).toString("hex");
const block = () => new Response("No external requests", { status: 403 });
const server = new Miniflare({
  host: "127.0.0.1", port: 18789,
  log: new Log(LogLevel.ERROR),
  workers: [
    {
      ...config, name: "local-entry", outboundService: block,
      serviceBindings: { DIR: "directory", WS: "relay" },
      script: `export default { fetch(req, env) {
        const path = new URL(req.url).pathname;
        if (path === '/v1/connect') return env.WS.fetch(req);
        if (path === '/v1/register') return env.DIR.fetch(req);
        return new Response(null, {status:404});
      } };`
    },
    {
      ...config, name: "directory",
      script: load("backend/cloudflare-directory/src/index.js"),
      bindings: { RELAY_SHARED_SECRET: secret },
      durableObjects: { DIRECTORY: { className: "DirectoryStore", useSQLite: true } },
      outboundService: block
    },
    {
      ...config, name: "relay",
      script: load("backend/cloudflare-relay/src/index.js"),
      bindings: { DIRECTORY_URL: "https://directory.test", RELAY_SHARED_SECRET: secret },
      durableObjects: { RELAY: { className: "RelayRoom", useSQLite: true },
        MODERATION: { className: "ModerationRoom", useSQLite: true } },
      outboundService: "directory"
    }
  ]
});
try {
  await server.ready;
  console.log("Local Directory and Relay workers started on loopback only.");
  writeFileSync(test, fixture, { flag: "wx" });
  const worker = spawn("cmd.exe", ["/d", "/c", "flutter test --no-pub --reporter expanded qa/local_relay_test.dart"], {
    stdio: "inherit", env: { ...process.env, STELLAR_LOCAL_RELAY_TEST: "1", STELLAR_LIVE_RELAY_TEST: "0" }
  });
  const [status] = await once(worker, "exit");
  assert.equal(status, 0);
} finally {
  rmSync(test, { force: true });
  await server.dispose();
}
