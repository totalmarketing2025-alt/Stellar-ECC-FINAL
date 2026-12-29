import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { webcrypto, generateKeyPairSync } from "node:crypto";

const sourceUrl = new URL("../src/index.js", import.meta.url);
const originalSource = await readFile(sourceUrl, "utf8");

function loadRelay(fetchMock) {
  const source = originalSource
    .replace(
      /\bexport class RelayRoom\b/,
      "class RelayRoom",
    )
    .replace(
      /\bexport class ModerationRoom\b/,
      "class ModerationRoom",
    )
    .replace(
      /\bexport default\s*\{/,
      "const worker = {",
    );

  assert.match(source, /class RelayRoom/);
  assert.match(source, /const worker = \{/);

  const quietConsole = {
    log() {},
    warn() {},
    error() {},
  };

  const immediateTimeout = (callback) => {
    callback();
    return 0;
  };

  const factory = new Function(
    "crypto",
    "fetch",
    "setTimeout",
    "console",
    "TextEncoder",
    "btoa",
    "atob",
    `${source}\nreturn { RelayRoom };`,
  );

  return factory(
    webcrypto,
    fetchMock,
    immediateTimeout,
    quietConsole,
    TextEncoder,
    btoa,
    atob,
  ).RelayRoom;
}

function createRoom(fetchMock, overrides = {}) {
  const RelayRoom = loadRelay(fetchMock);
  const room = Object.create(RelayRoom.prototype);

  room.env = {
    DIRECTORY_URL: "https://directory.test",
    RELAY_SHARED_SECRET: "test-relay-secret",
    FCM_PROJECT_ID: "stellar-test-project",
    FCM_CLIENT_EMAIL: "stellar-test@example.invalid",
    FCM_PRIVATE_KEY: "DEV_PLACEHOLDER",
    ...overrides,
  };

  return room;
}

function jsonResponse(body, status = 200, headers = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...headers,
    },
  });
}

function generateTestPrivateKey() {
  const { privateKey } = generateKeyPairSync("rsa", {
    modulusLength: 2048,
    privateKeyEncoding: {
      type: "pkcs8",
      format: "pem",
    },
    publicKeyEncoding: {
      type: "spki",
      format: "pem",
    },
  });

  return privateKey;
}

const testPrivateKey = generateTestPrivateKey();

function configuredRoom(fetchMock) {
  return createRoom(fetchMock, {
    FCM_PRIVATE_KEY: testPrivateKey,
  });
}

test("missing FCM configuration makes no network requests", async () => {
  let requests = 0;

  const room = createRoom(async () => {
    requests++;
    throw new Error("Unexpected network request");
  });

  await room.sendPushWake("alice");

  assert.equal(requests, 0);
});

test("message wakes remain distinct while the Android device is offline", async () => {
  const fcmMessages = [];
  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);
    if (parsedUrl.hostname === "directory.test") {
      return jsonResponse({
        pushRegistrations: [
          { token: "android-offline-token", platform: "android" },
        ],
      });
    }
    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }
    if (parsedUrl.hostname === "fcm.googleapis.com") {
      fcmMessages.push(JSON.parse(options.body).message);
      return jsonResponse({ name: `mock-message-${fcmMessages.length}` });
    }
    throw new Error(`Unexpected request: ${url}`);
  });

  await room.sendPushWake("alice");
  await room.sendPushWake("alice");

  assert.equal(fcmMessages.length, 2);
  assert.notEqual(fcmMessages[0].data.wakeId, fcmMessages[1].data.wakeId);
  for (const message of fcmMessages) {
    assert.equal(message.android.priority, "high");
    assert.equal("collapse_key" in message.android, false);
    assert.equal(message.android.notification.title_loc_key, "app_name");
    assert.equal(message.android.notification.body_loc_key, "notification_new_message");
    assert.equal(
      message.android.notification.tag,
      `stellar.message.${message.data.wakeId}`,
    );
    assert.equal(message.data.wake, "1");
  }
});

test("incoming call sends the expected high-priority FCM payload", async () => {
  const requests = [];
  const registrations = [
    { token: "android-test-token", platform: "android" },
    { token: "ios-test-token", platform: "ios" },
    { token: "unsupported-token", platform: "web" },
    { token: "", platform: "android" },
  ];

  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);
    const method = options.method ?? "GET";

    requests.push({
      url: parsedUrl.href,
      method,
      options,
    });

    if (
      parsedUrl.hostname === "directory.test" &&
      method === "GET"
    ) {
      return jsonResponse({ pushRegistrations: registrations });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      return jsonResponse({ name: "mock-message-id" });
    }

    throw new Error(`Unexpected request: ${method} ${url}`);
  });

  await room.sendPushWake("alice", {
    callId: "call-123",
    from: "bob",
    kind: "video",
    chatId: "direct_bob",
  });

  const fcmRequests = requests.filter(
    (request) =>
      new URL(request.url).hostname === "fcm.googleapis.com",
  );

  assert.equal(fcmRequests.length, 2);

  for (const request of fcmRequests) {
    const body = JSON.parse(request.options.body);
    const message = body.message;

    assert.equal(message.data.wake, "1");
    assert.match(message.data.wakeId, /^[0-9a-f-]{36}$/i);
    assert.equal(message.data.type, "call");
    assert.equal(message.data.callId, "call-123");
    assert.equal(message.data.remoteNickname, "bob");
    assert.equal("from" in message.data, false);
    assert.equal(message.data.kind, "video");
    assert.equal(message.data.chatId, "direct_bob");
    assert.equal(message.android.priority, "high");
    assert.equal(message.android.notification, undefined);
    assert.equal(
      request.options.headers.Authorization,
      "Bearer mock-access-token",
    );
  }

  assert.deepEqual(
    fcmRequests.map((request) =>
      JSON.parse(request.options.body).message.token,
    ).sort(),
    ["android-test-token", "ios-test-token"],
  );
  assert.equal(
    new Set(fcmRequests.map((request) =>
      JSON.parse(request.options.body).message.data.wakeId,
    )).size,
    1,
    "all device registrations for one wake share its deduplication ID",
  );
});

test("call wake WebSocket forwards V2 as a string and preserves unversioned clients", async () => {
  const pushes = [];
  const room = configuredRoom(async (url, options = {}) => {
    switch (new URL(url).hostname) {
      case "directory.test":
        return jsonResponse({ pushRegistrations: [{ token: "test", platform: "android" }] });
      case "oauth2.googleapis.com":
        return jsonResponse({ access_token: "mock-access-token" });
      case "fcm.googleapis.com":
        pushes.push(JSON.parse(options.body).message.data);
        return jsonResponse({ name: "mock-message" });
      default:
        throw new Error("Unexpected network access");
    }
  });
  const pending = [];
  room.ctx = {
    storage: { get: async () => undefined },
    waitUntil: (promise) => pending.push(promise),
  };
  const ws = {
    deserializeAttachment: () => ({
      authenticated: true, authState: "authenticated", peer: "bob",
    }),
  };
  const callId = "0123456789abcdef0123456789abcdef";
  async function send(extra) {
    const wake = {
      callId, recipient: "alice", kind: "video", chatId: "direct_alice",
      ...extra,
    };
    await room.webSocketMessage(ws, "STELLAR_CALL_WAKE_V1:" + JSON.stringify(wake));
    await Promise.all(pending.splice(0));
    assert.equal(pushes.length, 1);
    const { wakeId, ...data } = pushes.shift();
    assert.match(wakeId, /^[0-9a-f-]{36}$/i);
    return data;
  }
  const direct = { wake: "1", type: "call", callId, remoteNickname: "bob", kind: "video" };
  const ended = { wake: "1", type: "call-ended", callId };
  assert.deepEqual(await send({ signalingVersion: 2 }), { ...direct, signalingVersion: "2" });
  assert.deepEqual(await send({ signalingVersion: 2, event: "ended" }), {
    ...ended, signalingVersion: "2",
  });
  assert.deepEqual(await send({}), { ...direct, chatId: "direct_alice" });
  assert.deepEqual(await send({ event: "ended" }), ended);
  for (const version of [1, "2", 3, null, [2]]) {
    const data = await send({ signalingVersion: version });
    assert.equal("signalingVersion" in data, false);
  }
  for (const version of [undefined, 2]) {
    const { sentAt, ...group } = await send({ group: true, signalingVersion: version });
    assert.match(sentAt, /^\d+$/);
    assert.deepEqual(group, {
      wake: "1", type: "group-call", roomId: callId,
      ...(version === 2 ? { signalingVersion: "2" } : {}),
    });
  }
});

test("UNREGISTERED token is removed from Directory", async () => {
  const requests = [];

  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);
    const method = options.method ?? "GET";

    requests.push({
      url: parsedUrl.href,
      method,
      options,
    });

    if (parsedUrl.hostname === "directory.test" && method === "GET") {
      return jsonResponse({
        pushRegistrations: [
          { token: "expired-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      return jsonResponse(
        {
          error: {
            details: [
              {
                "@type":
                  "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                errorCode: "UNREGISTERED",
              },
            ],
          },
        },
        404,
      );
    }

    if (
      parsedUrl.hostname === "directory.test" &&
      method === "DELETE"
    ) {
      return new Response(null, { status: 204 });
    }

    throw new Error(`Unexpected request: ${method} ${url}`);
  });

  await room.sendPushWake("alice");

  const deleteRequests = requests.filter(
    (request) => request.method === "DELETE",
  );

  assert.equal(deleteRequests.length, 1);
  assert.match(
    deleteRequests[0].url,
    /\/v1\/users\/alice\/push-token$/,
  );
  assert.equal(
    deleteRequests[0].options.headers.Authorization,
    "Bearer test-relay-secret",
  );
  assert.deepEqual(
    JSON.parse(deleteRequests[0].options.body),
    { token: "expired-token" },
  );
});

test("transient FCM error is retried and then succeeds", async () => {
  let fcmAttempts = 0;

  const room = configuredRoom(async (url) => {
    const parsedUrl = new URL(url);

    if (
      parsedUrl.hostname === "directory.test"
    ) {
      return jsonResponse({
        pushRegistrations: [
          { token: "retry-test-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      fcmAttempts++;

      if (fcmAttempts === 1) {
        return jsonResponse(
          { error: { message: "Temporary test failure" } },
          503,
        );
      }

      return jsonResponse({ name: "mock-message-id" });
    }

    throw new Error(`Unexpected request: ${url}`);
  });

  await room.sendPushWake("alice");

  assert.equal(fcmAttempts, 2);
});

test("INVALID_ARGUMENT does not remove the registered token", async () => {
  const requests = [];

  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);
    const method = options.method ?? "GET";

    requests.push({ url: parsedUrl.href, method, options });

    if (parsedUrl.hostname === "directory.test" && method === "GET") {
      return jsonResponse({
        pushRegistrations: [
          { token: "keep-this-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      return jsonResponse({
        error: {
          status: "INVALID_ARGUMENT",
          message: "Invalid message payload",
        },
      }, 400);
    }

    throw new Error(`Unexpected request: ${method} ${url}`);
  });

  await room.sendPushWake("alice");

  assert.equal(
    requests.filter((request) => request.method === "DELETE").length,
    0,
    "INVALID_ARGUMENT must not trigger token removal",
  );
});

test("persistent transient FCM failure stops after three attempts", async () => {
  let fcmAttempts = 0;

  const room = configuredRoom(async (url) => {
    const parsedUrl = new URL(url);

    if (parsedUrl.hostname === "directory.test") {
      return jsonResponse({
        pushRegistrations: [
          { token: "retry-limit-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      fcmAttempts++;

      return jsonResponse({
        error: { message: "Temporary test failure" },
      }, 503);
    }

    throw new Error(`Unexpected request: ${url}`);
  });

  await room.sendPushWake("alice");

  assert.equal(fcmAttempts, 3);
});

test("ordinary Android wake includes a generic background notification", async () => {
  const fcmMessages = [];

  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);

    if (parsedUrl.hostname === "directory.test") {
      return jsonResponse({
        pushRegistrations: [
          { token: "ordinary-wake-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      fcmMessages.push(JSON.parse(options.body).message);
      return jsonResponse({ name: "mock-message-id" });
    }

    throw new Error(`Unexpected request: ${url}`);
  });

  const stableEnvelopeId = "a".repeat(64);
  await room.sendPushWake("alice", null, { wakeId: stableEnvelopeId });

  assert.equal(fcmMessages.length, 1);
  assert.equal(fcmMessages[0].data.wake, "1");
  assert.equal(fcmMessages[0].data.wakeId, stableEnvelopeId);
  assert.deepEqual(Object.keys(fcmMessages[0].data).sort(), ["wake", "wakeId"]);
  assert.equal(fcmMessages[0].android.priority, "high");
  assert.deepEqual(fcmMessages[0].android.notification, {
    title_loc_key: "app_name",
    body_loc_key: "notification_new_message",
    tag: `stellar.message.${stableEnvelopeId}`,
    channel_id: "stellar_messages",
    visibility: "PRIVATE",
  });
  assert.equal("collapse_key" in fcmMessages[0].android, false);
});

test("separate message wakes receive different notification deduplication IDs", async () => {
  const wakeIds = [];
  const room = configuredRoom(async (url, options = {}) => {
    const hostname = new URL(url).hostname;
    if (hostname === "directory.test") {
      return jsonResponse({
        pushRegistrations: [
          { token: "message-wake-token", platform: "android" },
        ],
      });
    }
    if (hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }
    if (hostname === "fcm.googleapis.com") {
      wakeIds.push(JSON.parse(options.body).message.data.wakeId);
      return jsonResponse({ name: "mock-message-id" });
    }
    throw new Error(`Unexpected request: ${url}`);
  });

  await room.sendPushWake("alice");
  await room.sendPushWake("alice");

  assert.equal(wakeIds.length, 2);
  assert.notEqual(wakeIds[0], wakeIds[1]);
});


test("receipt-backed message always sends one stable visible wake even when socket looks online", async () => {
  const room = configuredRoom(async () => {
    throw new Error("sendPushWake should be captured before network access");
  });
  const pending = [];
  let wake;
  room.ctx = {
    getWebSockets: () => [{
      deserializeAttachment: () => ({
        authenticated: true,
        authState: "authenticated",
        peer: "alice",
      }),
    }],
    waitUntil: (promise) => pending.push(promise),
  };
  room.flushQueue = async () => true;
  room.queueEnvelopeWithReceipt = async () => ({
    deliveryId: 19,
    duplicate: false,
  });
  room.sendPushWake = async (_recipient, _callMeta, options) => {
    wake = options;
  };

  const route = new TextEncoder().encode("alice");
  const envelope = new Uint8Array(10 + route.length + 4);
  envelope.set([0, 1, 0, 0, 0, 0, 0, 0], 0);
  envelope[8] = 0;
  envelope[9] = route.length;
  envelope.set(route, 10);
  const ciphertextLengthOffset = 10 + route.length;
  envelope.set([0, 0, 0, 0], ciphertextLengthOffset);

  const senderSocket = {
    deserializeAttachment: () => ({
      authenticated: true,
      authState: "authenticated",
      peer: "bob",
    }),
    send() {},
  };

  await room.handleSendWithReceipt(senderSocket, "receipt-19", envelope);
  await Promise.all(pending);

  const digest = new Uint8Array(
    await webcrypto.subtle.digest("SHA-256", envelope),
  );
  const expectedWakeId = [...digest]
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");

  assert.deepEqual(wake, {
    wakeKind: "message",
    wakeId: expectedWakeId,
  });
});

test("receipt-sync wake uses high FCM priority", async () => {
  const fcmMessages = [];

  const room = configuredRoom(async (url, options = {}) => {
    const parsedUrl = new URL(url);

    if (parsedUrl.hostname === "directory.test") {
      return jsonResponse({
        pushRegistrations: [
          { token: "receipt-wake-token", platform: "android" },
        ],
      });
    }

    if (parsedUrl.hostname === "oauth2.googleapis.com") {
      return jsonResponse({ access_token: "mock-access-token" });
    }

    if (parsedUrl.hostname === "fcm.googleapis.com") {
      fcmMessages.push(JSON.parse(options.body).message);
      return jsonResponse({ name: "mock-message-id" });
    }

    throw new Error(`Unexpected request: ${url}`);
  });

  await room.sendPushWake("alice", null, { wakeKind: "receipt" });

  assert.equal(fcmMessages.length, 1);
  assert.equal(fcmMessages[0].data.wake, "1");
  assert.deepEqual(Object.keys(fcmMessages[0].data).sort(), ["wake", "wakeId"]);
  assert.equal(fcmMessages[0].android.priority, "high");
  assert.equal(fcmMessages[0].android.notification, undefined);
  assert.equal(fcmMessages[0].android.collapse_key, "stellar-receipt");
});

test("parallel wakes share OAuth only, refresh on 401 and before expiry", async () => {
  let oauth = 0, directory = 0, sent = 0;
  const room = configuredRoom(async (url, options) => {
    switch (new URL(url).hostname) {
      case "directory.test":
        directory++;
        return jsonResponse({push: {platform: "android", token: "phone"}});
      case "oauth2.googleapis.com":
        return jsonResponse({access_token: "t" + ++oauth, expires_in: 3600});
      case "fcm.googleapis.com":
        sent++;
        if (sent === 4) return jsonResponse({}, 401);
        assert.equal(options.headers.Authorization, "Bearer t" + oauth);
        return jsonResponse({});
      default: throw Error("unexpected destination");
    }
  });
  await Promise.all([room.sendPushWake("alice"), room.sendPushWake("bob")]);
  await room.sendPushWake("bob");
  assert.deepEqual([oauth, directory, sent], [1,3,3]);
  await room.sendPushWake("alice");
  assert.deepEqual([oauth, directory, sent], [2,4,5]);
  room.fcmToken.refreshAt = Date.now() - 1;
  await room.sendPushWake("bob");
  assert.deepEqual([oauth, directory, sent], [3,5,6]);
});

test("OAuth outage does not poison subsequent requests", async () => {
  let calls = 0;
  const room = configuredRoom(async () => ++calls === 1
    ? jsonResponse({}, 503) : jsonResponse({access_token:"ok",expires_in:3600}));
  await assert.rejects(room.fcmBearer());
  assert.equal(await room.fcmBearer(), "ok");
});

test("health reports support for versioned call wakes without changing the inbox revision", async () => {
  const { default: worker } = await import("../src/index.js");
  const response = await worker.fetch(new Request("https://relay.test/health"), {});
  const health = await response.json();
  assert.equal(response.status, 200);
  assert.equal(health.service, "stellar-relay");
  assert.equal(health.ok, true);
  assert.equal(health.relayRevision, "inbox-v2-52");
  assert.equal(health.callWakeSignalingVersion, 2);
});
