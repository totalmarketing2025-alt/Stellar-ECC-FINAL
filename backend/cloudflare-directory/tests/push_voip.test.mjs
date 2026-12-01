import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";
import { webcrypto } from "node:crypto";

const source = fs.readFileSync(
  new URL("../src/index.js", import.meta.url), "utf8",
).replace(/\nexport default[\s\S]*$/, "")
  .replace(/export class DirectoryStore/g, "class DirectoryStore");
const { DirectoryStore } = new Function(
  "crypto", "btoa", "atob", "TextEncoder",
  `${source}\nreturn { DirectoryStore };`,
)(webcrypto, btoa, atob, TextEncoder);

const P = (1n << 255n) - 19n;
function mod(value) { return ((value % P) + P) % P; }
function modPow(base, exponent) {
  let result = 1n;
  for (; exponent > 0n; exponent >>= 1n) {
    if (exponent & 1n) result = mod(result * base);
    base = mod(base * base);
  }
  return result;
}
function bytesLE(value, length) {
  const bytes = new Uint8Array(length);
  for (let index = 0; index < length; index++) {
    bytes[index] = Number(value & 255n);
    value >>= 8n;
  }
  return bytes;
}
function leBigInt(bytes) {
  return bytes.reduceRight((value, byte) => (value << 8n) | BigInt(byte), 0n);
}

async function newIdentity() {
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

class Storage {
  constructor() { this.values = new Map(); this.pending = Promise.resolve(); }
  async get(key) { return structuredClone(this.values.get(key)); }
  async put(key, value) { this.values.set(key, structuredClone(value)); }
  async delete(key) { return this.values.delete(key); }
  async transaction(callback) {
    let release;
    const previous = this.pending;
    this.pending = new Promise((resolve) => { release = resolve; });
    await previous;
    try { return await callback(this); } finally { release(); }
  }
}

async function request(directory, method, path, body, headers = {}) {
  const response = await directory.fetch(new Request(`https://directory.test${path}`, {
    method,
    headers: { "content-type": "application/json", ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  }));
  return { status: response.status, body: await response.json() };
}

async function setup() {
  const storage = new Storage();
  const directory = new DirectoryStore({ storage }, {
    RELAY_SHARED_SECRET: "relay-test-secret",
  });
  const identity = await newIdentity();
  const bundle = {
    deviceId: 1,
    registrationId: 101,
    identityKey: identity.identityKey,
    signedPreKey: {
      keyId: 3,
      publicKey: identity.identityKey,
      signature: btoa(String.fromCharCode(...new Uint8Array(64))),
    },
    preKey: { keyId: 4, publicKey: identity.identityKey },
  };
  const registered = await request(directory, "POST", "/v1/register", {
    nickname: "alice", bundle,
  });
  assert.equal(registered.status, 201);
  return { directory, storage, identity };
}

async function issuePushChallenge(directory) {
  return request(directory, "POST", "/v1/users/alice/push-token/challenge", {
    deviceId: 1, registrationId: 101,
  });
}

test("VoIP token registration requires and stores an identity-bound iOS proof", async () => {
  const { directory, storage, identity } = await setup();
  const issued = await issuePushChallenge(directory);
  assert.equal(issued.status, 200);
  const challenge = issued.body.challenge;
  const fields = [
    "stellar-push-v1", "alice", 1, 101, "ios", "fcm-test-token", challenge,
    "ab".repeat(32), "development",
  ];
  const signature = await identity.sign(JSON.stringify(fields));
  const saved = await request(directory, "PUT", "/v1/users/alice/push-token", {
    token: "fcm-test-token",
    platform: "ios",
    challenge,
    signature,
    voipToken: "ab".repeat(32),
    voipEnvironment: "development",
  });
  assert.equal(saved.status, 200);
  const user = await storage.get("user:alice");
  assert.equal(user.pushRegistrations[0].token, "fcm-test-token");
  assert.equal(user.pushRegistrations[0].voipToken, "ab".repeat(32));
  assert.equal(user.pushRegistrations[0].voipEnvironment, "development");
});

test("invalid VoIP environment is rejected before registration", async () => {
  const { directory } = await setup();
  const issued = await issuePushChallenge(directory);
  const challenge = issued.body.challenge;
  const response = await request(directory, "PUT", "/v1/users/alice/push-token", {
    token: "fcm-test-token",
    platform: "ios",
    challenge,
    signature: "not-used-before-validation",
    voipToken: "ab".repeat(32),
    voipEnvironment: "staging",
  });
  assert.equal(response.status, 400);
});

test("the signed push proof prevents changing a registered VoIP environment", async () => {
  const { directory, storage, identity } = await setup();
  const issued = await issuePushChallenge(directory);
  const challenge = issued.body.challenge;
  const voipToken = "ab".repeat(32);
  const signature = await identity.sign(JSON.stringify([
    "stellar-push-v1", "alice", 1, 101, "ios", "fcm-test-token", challenge,
    voipToken, "development",
  ]));
  const response = await request(directory, "PUT", "/v1/users/alice/push-token", {
    token: "fcm-test-token",
    platform: "ios",
    challenge,
    signature,
    voipToken,
    voipEnvironment: "production",
  });
  assert.equal(response.status, 401);
  assert.equal((await storage.get("user:alice")).pushRegistrations, undefined);
});

test("APNs invalidation removes only the matching VoIP token", async () => {
  const { directory, storage } = await setup();
  await storage.put("user:alice", {
    nickname: "alice",
    pushRegistrations: [{
      token: "fcm-test-token",
      platform: "ios",
      deviceId: 1,
      registrationId: 101,
      voipToken: "ab".repeat(32),
      voipEnvironment: "production",
    }],
    push: { token: "fcm-test-token", platform: "ios" },
  });
  const removed = await request(
    directory,
    "DELETE",
    "/v1/users/alice/push-token/voip",
    { voipToken: "ab".repeat(32) },
    { authorization: "Bearer relay-test-secret" },
  );
  assert.equal(removed.status, 200);
  const user = await storage.get("user:alice");
  assert.equal(user.pushRegistrations[0].token, "fcm-test-token");
  assert.equal("voipToken" in user.pushRegistrations[0], false);
});
