// Deployment smoke check. Never print raw Wrangler output or HTTP response bodies.
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const endpoint = "https://stellar-ecc-final.totalmarketing2025.workers.dev/health";
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const tagFormat = /^git-[0-9a-f]{12}$/;
const required = [
  "DIRECTORY_URL", "RELAY_SHARED_SECRET", "FCM_PROJECT_ID", "FCM_CLIENT_EMAIL", "FCM_PRIVATE_KEY",
];

function requireCheck(ok, message) {
  if (!ok) throw new Error(message);
}

export function checkDeployment(deployment, expected) {
  const versions = deployment?.versions;
  requireCheck(typeof expected === "string" && uuid.test(expected), "Missing deployed Worker ID");
  requireCheck(Array.isArray(versions) && versions.length === 1 &&
    versions[0].percentage === 100 && versions[0].version_id === expected,
    "Cloudflare must route 100% of traffic to the newly deployed Worker version");
}

export async function checkHealth(request, version, tag) {
  requireCheck(uuid.test(version) && tagFormat.test(tag), "Invalid expected version or tag");
  const probe = randomBytes(16).toString("hex");
  const response = await request(endpoint + "?probe=" + probe, {
    redirect: "error",
    cache: "no-store",
    signal: AbortSignal.timeout(10000),
    headers: { "Cache-Control": "no-cache, no-store", "Accept": "application/json" },
  });
  requireCheck(response.status === 200, "Unexpected HTTP status " + response.status);
  requireCheck(/\bno-store\b/i.test(response.headers.get("Cache-Control")), "Cacheable health response");
  const health = await response.json();
  requireCheck(health?.ok === true && health.service === "stellar-relay" &&
    health.relayRevision === "inbox-v2-52", "Wrong service, inbox or liveness");
  requireCheck(health.probe === probe, "Stale health response");
  requireCheck(health.workerVersion === version && health.buildTag === tag, "Worker version or source tag mismatch");
  requireCheck(health.callWakeSignalingVersion === 2, "V2 wake capability missing");
  for (const name of required) requireCheck(health.runtime?.[name] === true, "Incomplete configuration: " + name);
}

export async function verifySeries(check, wait = delay) {
  // A single old response during propagation resets the entire success streak.
  let consecutive = 0;
  for (let i = 0; i < 12; i++) {
    if (i) await wait(6000);
    try {
      await check();
      consecutive++;
      console.log("Fresh V2 health response " + consecutive + "/4");
      if (consecutive === 4) return;
    } catch (error) {
      consecutive = 0;
      console.warn("Probe " + (i + 1) + " failed (" + error.name + "), resetting streak");
      if (i === 11) throw error;
    }
  }
  throw new Error("Relay did not return four consecutive verified responses");
}

function readDeployment() {
  try { return JSON.parse(readFileSync(0, "utf8")); }
  catch { throw new Error("Invalid Cloudflare deployment result"); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , mode, version, tag] = process.argv;
  if (mode === "history") {
    const history = readDeployment();
    requireCheck(Array.isArray(history) && history.length > 0, "Deployment history unavailable");
    // The CLI emits oldest first. Exclude authors, messages, bindings and credentials.
    for (const item of history.slice(-6)) {
      const created = new Date(item.created_on).toISOString();
      const source = /^[a-zA-Z0-9_-]{1,32}$/.test(item.source) ? item.source : "unknown";
      for (const v of item.versions) {
        requireCheck(uuid.test(v.version_id) && Number.isFinite(v.percentage), "Invalid version history");
        console.log("Prior deployment", created, source, v.version_id, v.percentage + "%");
      }
    }
  } else if (mode === "deployment") {
    checkDeployment(readDeployment(), version);
    console.log("Cloudflare confirms 100% on " + version);
  } else if (mode === "health") {
    await verifySeries(() => checkHealth(fetch, version, tag));
    console.log("Confirmed Relay V2 on " + version + " (" + tag + ")");
  } else {
    throw new Error("Choose history, deployment or health");
  }
}
