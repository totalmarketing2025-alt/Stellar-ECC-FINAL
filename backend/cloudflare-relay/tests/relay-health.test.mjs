import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import worker from "../src/index.js";
import { checkDeployment, checkHealth, verifySeries } from "../scripts/verify-relay.mjs";

const version = "bcdefabc-11a1-4222-8aaa-123456789abc";
const tag = "git-012345abcdef";
const env = {
  CF_VERSION_METADATA: { id: version, tag },
  DIRECTORY_URL: "https://directory.test",
  RELAY_SHARED_SECRET: "fake-secret",
  FCM_PROJECT_ID: "fake-project",
  FCM_CLIENT_EMAIL: "test@example.invalid",
  FCM_PRIVATE_KEY: "fake-key",
};
const health = url => worker.fetch(new Request(url), env);

test("both Wrangler entry points have version metadata, with automatic request logging and persistence off", () => {
  for (const file of ["../wrangler.jsonc", "../../../wrangler.jsonc"]) {
    const config = JSON.parse(readFileSync(new URL(file, import.meta.url)));
    assert.equal(config.version_metadata.binding, "CF_VERSION_METADATA");
    assert.equal(config.observability.logs.invocation_logs, false);
    assert.equal(config.observability.logs.persist, false);
    assert.equal(config.observability.traces.enabled, false);
  }
});

test("live checker validates the real Worker, bypasses caches and does not expose configuration", async () => {
  const challenges = new Set();
  for (let i = 0; i < 2; i++) await checkHealth(async (url, options) => {
    assert.equal(options.redirect, "error");
    assert.equal(options.cache, "no-store");
    challenges.add(new URL(url).searchParams.get("probe"));
    const response = await health(url);
    const text = await response.clone().text();
    for (const value of Object.values(env).filter(v => typeof v === "string")) assert.ok(!text.includes(value));
    assert.equal(response.headers.get("CDN-Cache-Control"), "no-store");
    assert.equal(response.headers.get("Cloudflare-CDN-Cache-Control"), "no-store");
    return response;
  }, version, tag);
  assert.equal(challenges.size, 2);
});

test("reject mixed deployments, previous versions and absent metadata", () => {
  const active = { version_id: version, percentage: 100 };
  checkDeployment({ versions: [active] }, version);
  for (const versions of [[], [active, active], [{...active, percentage: 95}], [{...active, version_id: tag}]]) {
    assert.throws(() => checkDeployment({ versions }, version));
  }
  assert.throws(() => checkDeployment({ versions: [active] }, ""));
});

test("health refuses arbitrary probe content and custom tag text", async () => {
  const r = await worker.fetch(new Request("https://relay.test/health?probe=untrusted"),
    { ...env, CF_VERSION_METADATA: { id: version, tag: "untrusted" } });
  const body = await r.json();
  assert.equal(body.buildTag, null);
  assert.equal("probe" in body, false);
  assert.ok(!JSON.stringify(body).includes("untrusted"));
});

test("HTTP 200 from stale or incomplete Workers fails the check", async () => {
  for (const override of [
    { callWakeSignalingVersion: undefined }, { callWakeSignalingVersion: "2" },
    { callWakeSignalingVersion: 1 }, { workerVersion: null }, { workerVersion: version.replace("b", "a") },
    { probe: "0".repeat(32) }, { buildTag: null }, { ok: false }, { service: "stellar-directory" },
    { runtime: {} }, { relayRevision: "legacy" },
  ]) {
    await assert.rejects(checkHealth(async url => {
      const response = await health(url);
      return Response.json({...await response.json(), ...override}, {headers: response.headers});
    }, version, tag));
  }
  await assert.rejects(checkHealth(async () => new Response("", {status:503}), version, tag));
  await assert.rejects(checkHealth(async url => Response.json(await (await health(url)).json()), version, tag));
});

test("missing or placeholder FCM bindings cannot pass deployment", async () => {
  for (const override of [
    {FCM_PRIVATE_KEY:"DEV_PLACEHOLDER"}, {FCM_CLIENT_EMAIL:"dev-placeholder@example.invalid"},
    {FCM_PRIVATE_KEY:" "}, {FCM_PROJECT_ID:undefined}, {RELAY_SHARED_SECRET:""}, {DIRECTORY_URL:undefined},
  ]) {
    await assert.rejects(checkHealth(url => worker.fetch(new Request(url), {...env,...override}), version, tag),
      /Incomplete configuration/);
  }
});

test("a stale reply resets the streak and intermittent replies cannot pass", async () => {
  let n = 0;
  const now = async () => {};
  await verifySeries(async () => { if (++n === 3) throw new Error("stale"); }, now);
  assert.equal(n, 7);
  await assert.rejects(verifySeries(async () => { if (++n % 2) throw new Error("stale"); }, now));
});

test("Worker diagnostics contain fixed error codes only", () => {
  const source = readFileSync(new URL("../src/index.js", import.meta.url), "utf8");
  const withoutCodes = source.replace(/console\.(?:error|warn)\("[A-Z0-9_]+"\)/g, "");
  assert.doesNotMatch(withoutCodes, /\bconsole\s*[.[]/);
});
