import assert from "node:assert/strict";
import { webcrypto, randomUUID } from "node:crypto";
import fs from "node:fs";
import test from "node:test";

const source = fs.readFileSync(
  new URL("../src/index.js", import.meta.url), "utf8",
).replace(/\nexport default[\s\S]*$/, "")
  .replace(/export class DirectoryStore/g, "class DirectoryStore");
const { DirectoryStore } = new Function(
  "crypto", "btoa", "atob", "TextEncoder",
  `${source}\nreturn { DirectoryStore };`,
)(webcrypto, btoa, atob, TextEncoder);

class Storage {
  constructor() { this.items = new Map(); this.lock = Promise.resolve(); }
  async get(key) {
    return this.items.has(key) ? structuredClone(this.items.get(key)) : undefined;
  }
  async put(key, value) { this.items.set(key, structuredClone(value)); }
  async delete(key) { return this.items.delete(key); }
  async list({ prefix = "" } = {}) {
    return new Map([...this.items.keys()].filter((key) => key.startsWith(prefix))
      .sort().map((key) => [key, structuredClone(this.items.get(key))]));
  }
  async transaction(callback) {
    let release;
    const previous = this.lock;
    this.lock = new Promise((resolve) => { release = resolve; });
    await previous;
    try { return await callback(this); } finally { release(); }
  }
  async setAlarm() {}
  async deleteAlarm() {}
}

const P = (1n << 255n) - 19n;
function mod(n) { return ((n % P) + P) % P; }
function modPow(base, exponent) {
  let result = 1n;
  for (; exponent > 0n; exponent >>= 1n) {
    if (exponent & 1n) result = mod(result * base);
    base = mod(base * base);
  }
  return result;
}
function leBigInt(bytes) {
  return bytes.reduceRight((n, byte) => (n << 8n) | BigInt(byte), 0n);
}
function bytesLE(value, length) {
  const bytes = new Uint8Array(length);
  for (let i = 0; i < length; i++) {
    bytes[i] = Number(value & 255n);
    value >>= 8n;
  }
  return bytes;
}
async function identity() {
  const pair = await webcrypto.subtle.generateKey(
    { name: "Ed25519" }, true, ["sign", "verify"],
  );
  const ed = new Uint8Array(await webcrypto.subtle.exportKey("raw", pair.publicKey));
  const signBit = ed[31] >>> 7;
  ed[31] &= 127;
  const y = leBigInt(ed);
  const u = mod((1n + y) * modPow(mod(1n - y), P - 2n));
  const identityKey = btoa(String.fromCharCode(5, ...bytesLE(u, 32)));
  return {
    identityKey,
    async sign(message) {
      const signature = new Uint8Array(await webcrypto.subtle.sign(
        { name: "Ed25519" }, pair.privateKey, new TextEncoder().encode(message),
      ));
      signature[63] |= signBit << 7;
      return btoa(String.fromCharCode(...signature));
    },
  };
}

const SECRET = "account-deletion-test-secret-0123456789";
const NICKNAME = "alice";
const DEVICE_ID = 1;
const REGISTRATION_ID = 101;
const request = (directory, path, body) => directory.fetch(new Request(
  `https://directory.test${path}`,
  { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) },
));

async function setup() {
  const storage = new Storage();
  let relayCalls = 0;
  const env = {
    ACCOUNT_DELETION_SECRET: SECRET,
    RELAY_SHARED_SECRET: "relay-secret-that-is-long-enough-123",
    GUARD_MODERATOR_ACTION_SECRET: "moderator-secret-that-is-long-1234",
    ACCOUNT_DELETION_RELAY: {
      async fetch(request) {
        assert.equal(request.headers.get("Authorization"), `Bearer ${SECRET}`);
        relayCalls++;
        return Response.json({ ok: true });
      },
    },
  };
  const directory = new DirectoryStore({ storage }, env);
  const owner = await identity();
  const bundle = {
    deviceId: DEVICE_ID,
    registrationId: REGISTRATION_ID,
    identityKey: owner.identityKey,
    signedPreKey: {
      keyId: 2,
      publicKey: owner.identityKey,
      signature: btoa(String.fromCharCode(...new Uint8Array(64))),
    },
    preKey: { keyId: 3, publicKey: owner.identityKey },
  };
  const registered = await request(directory, "/v1/register", {
    nickname: NICKNAME, bundle,
  });
  assert.equal(registered.status, 201);
  return { directory, storage, owner, bundle, getRelayCalls: () => relayCalls };
}

async function challenge(directory, owner, action) {
  const response = await request(directory, "/v1/account-deletion/challenge", {
    nickname: NICKNAME,
    deviceId: DEVICE_ID,
    registrationId: REGISTRATION_ID,
    identityKey: owner.identityKey,
    action,
  });
  return { response, body: await response.json() };
}

function authMessage(action, challenge, requestId = "", value = "") {
  return JSON.stringify([
    "stellar-account-deletion-v1", action, NICKNAME, DEVICE_ID,
    REGISTRATION_ID, challenge, requestId, value,
  ]);
}

async function proof(directory, owner, action, challengeValue, requestId = "", value = "", signer = owner) {
  return request(directory, "/v1/account-deletion/proof", {
    nickname: NICKNAME,
    deviceId: DEVICE_ID,
    registrationId: REGISTRATION_ID,
    identityKey: owner.identityKey,
    action,
    challenge: challengeValue,
    requestId,
    value,
    signature: await signer.sign(authMessage(action, challengeValue, requestId, value)),
  });
}

test("invalid signatures do not consume account-deletion challenges; issuance is throttled", async () => {
  const { directory, owner, storage } = await setup();
  const issued = await challenge(directory, owner, "status");
  assert.equal(issued.response.status, 200);
  const key = "account-delete-challenge:alice:status:1:101";
  const bad = await proof(directory, owner, "status", issued.body.challenge,
    "", "", { sign: async () => owner.sign("wrong signed purpose") });
  assert.equal(bad.status, 401);
  assert.equal((await storage.get(key)).challenge, issued.body.challenge);
  assert.equal((await proof(directory, owner, "status", issued.body.challenge)).status, 200);
  for (let i = 0; i < 5; i++) assert.equal((await challenge(directory, owner, "status")).response.status, 200);
  assert.equal((await challenge(directory, owner, "status")).response.status, 429);
});

test("signed in-app deletion completes server cleanup and removes the Guard code index", async () => {
  const { directory, owner, storage, getRelayCalls } = await setup();
  const user = await storage.get(`user:${NICKNAME}`);
  const guardIndex = `guard-code:${user.guardCode}`;
  assert.equal(await storage.get(guardIndex), NICKNAME);
  const issued = await challenge(directory, owner, "delete");
  assert.equal(issued.response.status, 200);
  const result = await proof(directory, owner, "delete", issued.body.challenge, randomUUID());
  assert.equal(result.status, 200);
  assert.equal((await result.json()).status, "completed");
  assert.equal(getRelayCalls(), 1);
  assert.equal(await storage.get(`user:${NICKNAME}`), undefined);
  assert.equal(await storage.get(guardIndex), undefined);
});

test("web code is peppered, guesses are atomic, and deletion leaves a durable minimal tombstone", async () => {
  const { directory, owner, storage, bundle, getRelayCalls } = await setup();
  const issued = await challenge(directory, owner, "web-code");
  assert.equal(issued.response.status, 200);
  const requestId = randomUUID();
  const code = "12345678";
  const clientHash = await (async () => {
    const bytes = new Uint8Array(await webcrypto.subtle.digest(
      "SHA-256", new TextEncoder().encode(`${issued.body.salt}:${requestId}:${code}`),
    ));
    return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  })();
  const registered = await proof(directory, owner, "web-code", issued.body.challenge,
    requestId, clientHash);
  assert.equal(registered.status, 200);
  const webRecord = await storage.get(`account-delete-web:${requestId}`);
  assert.notEqual(webRecord.codeVerifier, clientHash);
  assert.equal(webRecord.attempts, 0);

  for (let i = 0; i < 5; i++) {
    const wrong = await request(directory, "/v1/account-deletion/web-complete", {
      requestId, code: "00000000",
    });
    assert.equal(wrong.status, 401);
  }
  const exhausted = await request(directory, "/v1/account-deletion/web-complete", {
    requestId, code,
  });
  assert.equal(exhausted.status, 429);
  assert.equal(await storage.get(`user:${NICKNAME}`) !== undefined, true);

  const fresh = await challenge(directory, owner, "web-code");
  const nextId = randomUUID();
  const nextCode = "87654321";
  const nextHashBytes = new Uint8Array(await webcrypto.subtle.digest(
    "SHA-256", new TextEncoder().encode(`${fresh.body.salt}:${nextId}:${nextCode}`),
  ));
  const nextHash = Array.from(nextHashBytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  assert.equal((await proof(directory, owner, "web-code", fresh.body.challenge,
    nextId, nextHash)).status, 200);
  const completed = await request(directory, "/v1/account-deletion/web-complete", {
    requestId: nextId, code: nextCode,
  });
  assert.equal(completed.status, 200);
  assert.equal(getRelayCalls(), 1);
  assert.equal(await storage.get(`user:${NICKNAME}`), undefined);
  const tombstone = await storage.get(`account-deleted-identity:${webRecord.identityHash}`);
  assert.deepEqual(tombstone, { identityHash: webRecord.identityHash });

  const reRegistration = await request(directory, "/v1/register", {
    nickname: NICKNAME, bundle,
  });
  assert.equal(reRegistration.status, 410);
  const renamedRestore = await request(directory, "/v1/register", {
    nickname: "alice_new", bundle,
  });
  assert.equal(renamedRestore.status, 410);
  const statusChallenge = await challenge(directory, owner, "status");
  assert.equal(statusChallenge.response.status, 200);
  const status = await proof(directory, owner, "status", statusChallenge.body.challenge);
  assert.deepEqual(await status.json(), { status: "deleted" });
});
