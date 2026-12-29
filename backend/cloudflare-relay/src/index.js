// Keep the advertised version and both stages of the wake path in sync.
const CALL_WAKE_SIGNALING_VERSION = 2;

function wakeConfiguration(env) {
  const present = value => typeof value === "string" && value.trim().length > 0;
  return {
    DIRECTORY_URL: present(env.DIRECTORY_URL),
    RELAY_SHARED_SECRET: present(env.RELAY_SHARED_SECRET),
    FCM_PROJECT_ID: present(env.FCM_PROJECT_ID),
    FCM_CLIENT_EMAIL: present(env.FCM_CLIENT_EMAIL) &&
      !env.FCM_CLIENT_EMAIL.trim().startsWith("dev-placeholder@"),
    FCM_PRIVATE_KEY: present(env.FCM_PRIVATE_KEY) &&
      env.FCM_PRIVATE_KEY.trim() !== "DEV_PLACEHOLDER",
  };
}

function relayHealth(url, env) {
  const runtime = wakeConfiguration(env);
  const metadata = env.CF_VERSION_METADATA;
  // Echo only a bounded random challenge. This distinguishes a new response
  // from an earlier success without exposing any client or configuration data.
  const probe = url.searchParams.get("probe");
  return Response.json({
    ok: true,
    service: "stellar-relay",
    relayRevision: "inbox-v2-52",
    callWakeSignalingVersion: CALL_WAKE_SIGNALING_VERSION,
    workerVersion: metadata?.id ?? null,
    buildTag: /^git-[a-f0-9]{12}$/.test(metadata?.tag) ? metadata.tag : null,
    ...(typeof probe === "string" && /^[a-f0-9]{32}$/.test(probe) ? { probe } : {}),
    runtime,
  }, { headers: {
    "Cache-Control": "no-store, no-cache, max-age=0, must-revalidate",
    "CDN-Cache-Control": "no-store",
    "Cloudflare-CDN-Cache-Control": "no-store",
  } });
}

function readU16(bytes, offset) {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    .getUint16(offset, false);
}

function readU32(bytes, offset) {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    .getUint32(offset, false);
}

function isValidStoryRecoveryEnvelope(value) {
  if (typeof value !== "string" || value.length > 4096) return false;
  let envelope;
  try { envelope = JSON.parse(value); } catch (_) { return false; }
  const base64 = (input, length, ending = "") => typeof input === "string" &&
    /^[A-Za-z0-9+/]+={0,2}$/.test(input) && input.length === length &&
    (ending === "" || (input.endsWith(ending) &&
      (ending !== "=" || !input.endsWith("=="))));
  return envelope?.version === 1 && base64(envelope.nonce, 16) &&
    base64(envelope.ciphertext, 44, "=") && base64(envelope.mac, 24, "==");
}

function decodeRecipientRoute(buffer) {
  const bytes = new Uint8Array(buffer);
  let offset = 0;

  if (bytes.length < 8) {
    throw new Error("Invalid envelope");
  }

  const version = readU16(bytes, offset);
  if (version !== 1 && version !== 2) {
    throw new Error("Unsupported envelope version");
  }
  offset += 2; // version
  offset += 4; // ttl

  if (offset + 2 > bytes.length) {
    throw new Error("Invalid envelope");
  }

  const tokenLen = readU16(bytes, offset);
  offset += 2;

  if (offset + tokenLen > bytes.length) {
    throw new Error("Invalid envelope");
  }

  offset += tokenLen;

  if (offset + 2 > bytes.length) {
    throw new Error("Invalid envelope");
  }

  const routeLen = readU16(bytes, offset);
  offset += 2;

  if (offset + routeLen > bytes.length) {
    throw new Error("Invalid envelope");
  }

  const route = new TextDecoder().decode(
    bytes.slice(offset, offset + routeLen),
  );

  offset += routeLen;

  if (version === 2) {
    if (offset + 1 > bytes.length) {
      throw new Error("Invalid envelope");
    }
    const ciphertextType = bytes[offset++];
    if (ciphertextType !== 2 && ciphertextType !== 3) {
      throw new Error("Invalid Signal ciphertext type");
    }
  }

  if (offset + 4 > bytes.length) {
    throw new Error("Invalid envelope");
  }

  const ciphertextLen = readU32(bytes, offset);
  offset += 4;

  if (offset + ciphertextLen !== bytes.length) {
    throw new Error("Invalid envelope");
  }

  return route;
}


function base64UrlEncode(bytes) {
  let binary = "";
  for (const byte of bytes) {
    binary += String.fromCharCode(byte);
  }

  return btoa(binary)
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/g, "");
}

function stringToBase64Url(value) {
  return base64UrlEncode(new TextEncoder().encode(value));
}

async function sha256Hex(value) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", value));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function readJsonWithLimit(request, maxBytes) {
  const reader = request.body?.getReader();
  if (!reader) throw new Error("INVALID_JSON");
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        try { await reader.cancel(); } catch (_) {}
        throw new Error("BODY_TOO_LARGE");
      }
      chunks.push(value);
    }
  } finally {
    try { reader.releaseLock(); } catch (_) {}
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  return JSON.parse(new TextDecoder().decode(bytes));
}

function pemToArrayBuffer(pem) {
  const normalizedPem = pem.replace(/\\n/g, "\n");

  const base64 = normalizedPem
    .replace("-----BEGIN PRIVATE KEY-----", "")
    .replace("-----END PRIVATE KEY-----", "")
    .replace(/\s+/g, "");

  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);

  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }

  return bytes.buffer;
}

function getFcmRetryDelayMs(response, attempt) {
  const retryAfter = response
    ? response.headers.get("Retry-After")
    : null;

  if (retryAfter) {
    const seconds = Number(retryAfter);

    if (Number.isFinite(seconds) && seconds >= 0) {
      return Math.min(seconds * 1000, 10000);
    }

    const retryAt = Date.parse(retryAfter);

    if (Number.isFinite(retryAt)) {
      const delay = Math.max(0, retryAt - Date.now());
      return Math.min(delay, 10000);
    }
  }

  return Math.min(1000 * (2 ** attempt), 10000);
}

// Never log request or provider data. Keep diagnostics to fixed event codes.
async function classifyFcmResponse(response) {
  let body = null;

  try {
    body = await response.json();
  } catch (_) {
    body = null;
  }

  const error = body?.error;
  const responseDetails = Array.isArray(error?.details)
    ? error.details
    : [];

  const hasUnregisteredError = responseDetails.some(
    (detail) =>
      detail &&
      typeof detail === "object" &&
      detail["@type"] ===
        "type.googleapis.com/google.firebase.fcm.v1.FcmError" &&
      detail.errorCode === "UNREGISTERED",
  );

  if (hasUnregisteredError) {
    return "invalid-token";
  }

  if (
    response.status === 429 ||
    response.status === 500 ||
    response.status === 502 ||
    response.status === 503 ||
    response.status === 504
  ) {
    return "transient";
  }

  /*
   * INVALID_ARGUMENT is intentionally NOT treated as an invalid
   * registration. FCM may use INVALID_ARGUMENT for malformed
   * requests or invalid message parameters, so the token must
   * remain registered until FCM explicitly reports UNREGISTERED.
   */

  return "other";
}

async function removePushToken(directoryUrl, sharedSecret, nickname, token) {
  try {
    await fetch(
      `${directoryUrl}/v1/users/${encodeURIComponent(nickname)}/push-token`,
      {
        method: "DELETE",
        headers: {
          Authorization: `Bearer ${sharedSecret}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ token }),
      },
    );
  } catch (_) {
    // Push cleanup must never affect relay delivery.
  }
}

async function sendFcmMessage({
  projectId,
  accessToken,
  refreshAccessToken,
  token,
  data,
  eventKind = "message",
  ttl = "604800s",
  collapseKey = "stellar-sync",
  platform = "unknown",
}) {
  for (let attempt = 0; attempt < 3; attempt++) {
    let response;

    try {
      response = await fetch(
        `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`,
        {
          method: "POST",
          headers: {
            Authorization: `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            message: {
              token,
              data,
              android: {
                priority: "high",
                ttl,
                ...(collapseKey ? { collapse_key: collapseKey } : {}),
                ...(platform === "android" && eventKind === "message"
                  ? {
                      // Match the local notification's tag so relay sync can
                      // update this alert in place after decrypting the
                      // envelope. The ID is a digest of ciphertext, not the
                      // message content or routing token.
                      notification: {
                        title_loc_key: "app_name",
                        body_loc_key: "notification_new_message",
                        tag: `stellar.message.${data?.wakeId || "unknown"}`,
                        channel_id: "stellar_messages",
                        visibility: "PRIVATE",
                      },
                    }
                  : {}),
              },
            },
          }),
        },
      );
    } catch (_) {
      if (attempt === 2) {
        console.error("FCM_FETCH_ERROR");
        return "other";
      }

      await new Promise((resolve) =>
        setTimeout(resolve, getFcmRetryDelayMs(null, attempt)),
      );
      continue;
    }

    if (response.ok) {
      return "sent";
    }

    // Refresh a rejected bearer once, within the existing three-attempt budget.
    if (response.status === 401 && refreshAccessToken && attempt < 2) {
      await response.body?.cancel().catch(() => {});
      accessToken = await refreshAccessToken(accessToken);
      refreshAccessToken = null;
      continue;
    }
    const responseKind = await classifyFcmResponse(response);

    if (responseKind === "invalid-token") {
      console.error("FCM_SEND_INVALID_TOKEN");
      return "invalid-token";
    }

    if (responseKind !== "transient" || attempt === 2) {
      console.error("FCM_SEND_FAILURE");
      return "other";
    }

    await new Promise((resolve) =>
      setTimeout(resolve, getFcmRetryDelayMs(response, attempt)),
    );
  }

  return "other";
}

async function createFcmAccessToken(clientEmail, privateKey) {
  const now = Math.floor(Date.now() / 1000);

  const header = stringToBase64Url(
    JSON.stringify({
      alg: "RS256",
      typ: "JWT",
    }),
  );

  const payload = stringToBase64Url(
    JSON.stringify({
      iss: clientEmail,
      scope: "https://www.googleapis.com/auth/firebase.messaging",

      aud: "https://oauth2.googleapis.com/token",
      iat: now,
      exp: now + 3600,
    }),
  );

  const unsignedToken = `${header}.${payload}`;

  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToArrayBuffer(privateKey),
    {
      name: "RSASSA-PKCS1-v1_5",
      hash: "SHA-256",
    },
    false,
    ["sign"],
  );

  const signature = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    key,
    new TextEncoder().encode(unsignedToken),
  );

  const assertion =
    `${unsignedToken}.${base64UrlEncode(new Uint8Array(signature))}`;

  const tokenResponse = await fetch(
    "https://oauth2.googleapis.com/token",
    {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
      },
      body:
        "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer" +
        `&assertion=${encodeURIComponent(assertion)}`,
    },
  );

  if (!tokenResponse.ok) {
    await tokenResponse.body?.cancel().catch(() => {});
    console.error("FCM_OAUTH_ERROR");
    throw new Error(`FCM OAuth token request failed (${tokenResponse.status})`);
  }

  const tokenBody = await tokenResponse.json();

  if (
    typeof tokenBody.access_token !== "string" ||
    !tokenBody.access_token
  ) {
    throw new Error("FCM OAuth access token missing");
  }

  const ttl = Number(tokenBody.expires_in);
  return {
    token: tokenBody.access_token,
    refreshAt: Number.isFinite(ttl)
      ? (now + Math.min(ttl, 3600) - 120) * 1000
      : 0,
  };
}

const RELAY_AUTH_CHALLENGE_PREFIX =
  "STELLAR_RELAY_AUTH_CHALLENGE_V1:";

const RELAY_AUTH_RESPONSE_PREFIX =
  "STELLAR_RELAY_AUTH_RESPONSE_V1:";

const RELAY_AUTH_OK =
  "STELLAR_RELAY_AUTH_OK_V1";

const RELAY_DELIVERY_PREFIX =
  "STELLAR_RELAY_DELIVERY_V1:";

const RELAY_SENDER_PREFIX =
  "STELLAR_RELAY_SENDER_V1:";

const RELAY_CHUNK_PREFIX =
  "STELLAR_RELAY_CHUNK_V1:";

const RELAY_CHUNK_SIZE = 512 * 1024;

const RELAY_ACK_PREFIX =
  "STELLAR_RELAY_ACK_V1:";

const RELAY_ACK_OK_PREFIX =
  "STELLAR_RELAY_ACK_OK_V1:";

// Sender-side durable acceptance receipt. This is separate from
// the recipient's STELLAR_RELAY_ACK_V1 delivery acknowledgement.
const RELAY_SEND_PREFIX = "STELLAR_RELAY_SEND_V1:";
const RELAY_SEND_OK_PREFIX = "STELLAR_RELAY_SEND_OK_V1:";

// Sender-side attachment upload protocol.
// Separate from recipient delivery ACK/chunk protocol.
const RELAY_UPLOAD_CHUNK_PREFIX =
  "STELLAR_UPLOAD_CHUNK_V1:";

const RELAY_UPLOAD_START_PREFIX =
  "STELLAR_UPLOAD_START_V1:";

// Binary frame: STUP1 + UUID (36 bytes) + index/count/total (uint32)
// followed by the encrypted envelope chunk.
const RELAY_UPLOAD_FRAME_MAGIC = "STUP1";

const RELAY_UPLOAD_ACK_PREFIX =
  "STELLAR_UPLOAD_ACK_V1:";

const RELAY_UPLOAD_DONE_PREFIX =
  "STELLAR_UPLOAD_DONE_V1:";

const RELAY_UPLOAD_ERROR_PREFIX =
  "STELLAR_UPLOAD_ERROR_V1:";

const RELAY_UPLOAD_CHUNK_SIZE = 128 * 1024;
// 8 MiB attachment payloads expand via base64 before Signal encryption.
const RELAY_UPLOAD_MAX_BYTES = 12 * 1024 * 1024;
// Allow slow mobile clients enough time for ACK-gated 128 KiB chunks.
const RELAY_UPLOAD_TTL_MS = 15 * 60 * 1000;

const RELAY_AUTH_TTL_MS = 60 * 1000;

const MODERATION_AUTH_TTL_MS = 60 * 1000;
// Admin login sessions last 8 hours; challenges remain short-lived.
const MODERATION_ADMIN_SESSION_TTL_MS = 8 * 60 * 60 * 1000;
function accountDeletionSecretValid(env, request) {
  const secret = env.ACCOUNT_DELETION_SECRET;
  return typeof secret === "string" && secret.length >= 32 &&
    secret !== env.RELAY_SHARED_SECRET &&
    secret !== env.GUARD_MODERATOR_ACTION_SECRET &&
    request.headers.get("Authorization") === `Bearer ${secret}`;
}

function createRelayChallenge() {
  const bytes = crypto.getRandomValues(
    new Uint8Array(32),
  );

  return base64UrlEncode(bytes);
}

function validRelayPeer(peer) {
  return (
    typeof peer === "string" &&
    /^[a-z0-9_]{3,32}$/.test(peer)
  );
}

function createModerationChallenge() {
  const bytes = crypto.getRandomValues(
    new Uint8Array(32),
  );

  return base64UrlEncode(bytes);
}

function createModerationSessionToken() {
  const bytes = crypto.getRandomValues(
    new Uint8Array(32),
  );

  return base64UrlEncode(bytes);
}

function createModerationAdminChallenge() {
  const bytes = crypto.getRandomValues(
    new Uint8Array(32),
  );

  return base64UrlEncode(bytes);
}

async function constantTimeStringEqual(candidate, expected) {
  if (
    typeof candidate !== "string" ||
    typeof expected !== "string"
  ) {
    return false;
  }

  const encoder = new TextEncoder();
  const [candidateHash, expectedHash] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(candidate)),
    crypto.subtle.digest("SHA-256", encoder.encode(expected)),
  ]);

  const a = new Uint8Array(candidateHash);
  const b = new Uint8Array(expectedHash);
  let difference = 0;

  for (let i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }

  return difference === 0;
}

async function verifyModerationAdminProof({
  challenge,
  proof,
  secret,
}) {
  if (
    typeof challenge !== "string" ||
    challenge.length === 0 ||
    typeof proof !== "string" ||
    proof.length === 0 ||
    typeof secret !== "string" ||
    secret.length === 0
  ) {
    return false;
  }

  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    {
      name: "HMAC",
      hash: "SHA-256",
    },
    false,
    ["verify"],
  );

  let signature;

  try {
    signature = Uint8Array.from(
      atob(
        proof
          .replace(/-/g, "+")
          .replace(/_/g, "/")
          .padEnd(
            proof.length + ((4 - (proof.length % 4)) % 4),
            "=",
          ),
      ),
      (char) => char.charCodeAt(0),
    );
  } catch (_) {
    return false;
  }

  return crypto.subtle.verify(
    "HMAC",
    key,
    signature,
    new TextEncoder().encode(challenge),
  );
}

// The public Worker never forwards these paths. Only authenticated relay
// objects use them, over the namespace binding with a server-side credential.
// Keep deduplication data for at least 30 days, and longer for pending mail.
const RECEIPT_TTL = 30 * 86400000;
const WIRE_BASE = 2 ** 42;
const USER_PREFIX = "inbox-v1:";
function peerRoom(env, peer) {
  if (!validRelayPeer(peer)) throw new Error("Invalid relay peer");
  return env.RELAY.get(env.RELAY.idFromName(USER_PREFIX + peer));
}
function isOwner(room, peer) {
  return validRelayPeer(peer) &&
    room.ctx.id.equals(room.env.RELAY.idFromName(USER_PREFIX + peer));
}
async function relayRequest(room, peer, action, params, body) {
  const secret = room.env.RELAY_SHARED_SECRET;
  if (!secret) throw new Error("Missing relay credential");
  const target = peer === null
    ? room.env.RELAY.get(room.env.RELAY.idFromName("global"))
    : peerRoom(room.env, peer);
  const response = await target.fetch(new Request("https://relay.internal/_inbox/" + action, {
    method: "POST",
    headers: {Authorization: "Bearer " + secret, "X-Route": JSON.stringify(params)},
    body,
  }));
  if (response.status === 409) throw new Error("RELAY_RECEIPT_ID_CONFLICT");
  if (!response.ok) throw new Error("Relay unavailable " + response.status);
  return response;
}

export class RelayRoom {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        recipient TEXT NOT NULL,
        sender TEXT,
        envelope BLOB NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        chunked INTEGER NOT NULL DEFAULT 0,
        chunk_count INTEGER NOT NULL DEFAULT 0
      )
    `);

    this.ctx.storage.sql.exec(
      "CREATE INDEX IF NOT EXISTS relay_recipient_id ON relay_queue(recipient, id)",
    );

    const columns = this.ctx.storage.sql.exec(
      `PRAGMA table_info(relay_queue)`,
    );

    const columnNames = Array.from(columns).map(
      (column) => column.name,
    );

    if (!columnNames.includes("sender")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE relay_queue ADD COLUMN sender TEXT`,
      );
    }

    if (!columnNames.includes("chunked")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE relay_queue ADD COLUMN chunked INTEGER NOT NULL DEFAULT 0`,
      );
    }

    if (!columnNames.includes("chunk_count")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE relay_queue ADD COLUMN chunk_count INTEGER NOT NULL DEFAULT 0`,
      );
    }

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_queue_chunks (
        delivery_id INTEGER NOT NULL,
        chunk_index INTEGER NOT NULL,
        chunk BLOB NOT NULL,
        PRIMARY KEY (delivery_id, chunk_index)
      )
    `);

    // Idempotency ledger for sender-side durable acceptance receipts.
    // Keep entries after queue delivery ACKs so retrying the same
    // receipt ID can never create another queued envelope.
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_send_receipts (
        sender TEXT NOT NULL,
        receipt_id TEXT NOT NULL,
        recipient TEXT NOT NULL,
        envelope_hash TEXT NOT NULL,
        delivery_id INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (sender, receipt_id)
      )
    `);

    // Temporary sender-side attachment uploads.
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_upload_transfers (
        upload_id TEXT PRIMARY KEY,
        sender TEXT NOT NULL,
        recipient TEXT NOT NULL,
        receipt_id TEXT,
        total_bytes INTEGER NOT NULL,
        chunk_count INTEGER NOT NULL,
        received_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        status TEXT NOT NULL DEFAULT 'uploading'
      )
    `);

    const uploadColumns = Array.from(this.ctx.storage.sql.exec(
      `PRAGMA table_info(relay_upload_transfers)`,
    )).map((column) => column.name);
    if (!uploadColumns.includes("receipt_id")) {
      this.ctx.storage.sql.exec(
        `ALTER TABLE relay_upload_transfers ADD COLUMN receipt_id TEXT`,
      );
    }

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_upload_chunks (
        upload_id TEXT NOT NULL,
        chunk_index INTEGER NOT NULL,
        chunk BLOB NOT NULL,
        PRIMARY KEY (upload_id, chunk_index)
      )
    `);
    this.sharded = Boolean(ctx.id && env.RELAY);
    this.globalRoom = this.sharded && ctx.id.equals(env.RELAY.idFromName("global"));
    if (this.sharded) {
      this.ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS relay_routes(token TEXT PRIMARY KEY, peer TEXT NOT NULL, legacy_hash TEXT)");
      this.ctx.storage.sql.exec("CREATE INDEX IF NOT EXISTS relay_routes_peer ON relay_routes(peer)");
    }
    if (this.sharded) {
      const sql = ctx.storage.sql;
      if (!sql.exec("PRAGMA table_info(relay_routes)").toArray().some(c=>c.name==="until_ms")) {
        sql.exec("ALTER TABLE relay_routes ADD COLUMN until_ms INTEGER");
        sql.exec("UPDATE relay_routes SET until_ms=?", Date.now()+RECEIPT_TTL);
      }
      sql.exec("CREATE INDEX IF NOT EXISTS relay_route_expiry ON relay_routes(until_ms)");
      sql.exec("CREATE INDEX IF NOT EXISTS relay_receipt_age ON relay_send_receipts(created_at)");
      sql.exec("CREATE TABLE IF NOT EXISTS relay_message_metrics(id INTEGER PRIMARY KEY, expiry INTEGER)");
      sql.exec("CREATE TABLE IF NOT EXISTS upload_sources(sender TEXT PRIMARY KEY, expiry INTEGER NOT NULL)");
      ctx.waitUntil(this.scheduleUploadCleanup());
      // A restart can interrupt a remote receipt response after commit.
      // The same upload token makes retrying finalization idempotent.
      ctx.storage.sql.exec("UPDATE relay_upload_transfers SET status='uploading' WHERE status='finalizing'");
    }
    if (this.globalRoom) {
      // Old hibernating clients must reconnect through the named inbox.
      for (const ws of ctx.getWebSockets()) {
        try { ws.close(1012, "Reconnect"); } catch (_) {}
      }
    }
  }

  async scheduleUploadCleanup() {
    const storage = this.ctx.storage;
    const {expiry,history} = storage.sql.exec(
      "SELECT (SELECT MIN(expires_at) FROM relay_upload_transfers) expiry, EXISTS(SELECT 1 FROM relay_routes) OR EXISTS(SELECT 1 FROM relay_send_receipts) OR EXISTS(SELECT 1 FROM upload_sources) history"
    ).one();
    if (!history && expiry === null) return;
    const next = Math.max(Date.now()+1000, Math.min(expiry ?? Infinity,Date.now()+86400000));
    const prior = await storage.getAlarm();
    if (prior === null || prior > next) await storage.setAlarm(next);
  }

  async alarm() {
    const now = Date.now();
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM relay_upload_chunks WHERE upload_id IN (SELECT upload_id FROM relay_upload_transfers WHERE expires_at<=?)",now);
    sql.exec("DELETE FROM relay_upload_transfers WHERE expires_at<=?",now);
    if (this.env.MODERATION) sql.exec("DELETE FROM relay_message_metrics WHERE expiry<=? OR id NOT IN (SELECT id FROM relay_queue)",now);
    sql.exec("DELETE FROM upload_sources WHERE expiry<=?",now);
    sql.exec("DELETE FROM relay_routes WHERE until_ms<=?",now);
    sql.exec("DELETE FROM relay_send_receipts WHERE created_at<=? AND NOT EXISTS (SELECT 1 FROM relay_queue WHERE id=delivery_id AND expires_at>?)",now-RECEIPT_TTL,now);
    await this.scheduleUploadCleanup();
  }

  // Each sender owns a routing index for account cleanup and receipt uniqueness.
  // The actual acceptance record and envelope commit together in the inbox.
  async routeEnvelope(sender, recipient, bytes, receipt, wakeKind, upload = false) {
    if (this.closing || !isOwner(this, sender) || !validRelayPeer(recipient)) throw new Error("Bad route");
    const sql = this.ctx.storage.sql;
    if (receipt) {
      await this.ensureRoutes(sender);
      if (this.closing || await this.ctx.storage.get("relay-revoked:"+sender) ||
          await this.ctx.storage.get("relay-deleted:"+sender)) throw Error("Account closed");
      const row = sql.exec("SELECT * FROM relay_routes WHERE token = ?", receipt).toArray()[0];
      if (row && row.peer !== recipient) throw new Error("RELAY_RECEIPT_ID_CONFLICT");
      if (row?.legacy_hash) {
        if (await sha256Hex(bytes) !== row.legacy_hash) throw new Error("RELAY_RECEIPT_ID_CONFLICT");
        return {duplicate: true, online: false};
      }
    }
    const until = Date.now() + Math.max(RECEIPT_TTL,readU32(bytes,2)*1000);
    sql.exec("INSERT INTO relay_routes(token,peer,until_ms) VALUES (?,?,?) ON CONFLICT(token) DO UPDATE SET until_ms=max(until_ms,excluded.until_ms)",
      receipt || ":" + recipient, recipient, until);
    this.ctx.waitUntil(this.scheduleUploadCleanup());
    const metadata = {sender, recipient, receipt, wakeKind, upload};
    if (sender === recipient) return this.acceptEnvelope(metadata, bytes);
    const deliver = async () => {
      const response = await relayRequest(this, recipient, "deliver", metadata, bytes);
      return response.json();
    };
    // Preserve per-recipient order without serializing unrelated recipients,
    // large uploads, or independent real-time signaling.
    if (upload) return deliver();
    this.lanes ??= new Map();
    const lane = recipient + (wakeKind === "receipt" && /^sig_[0-9a-f]{32}$/.test(receipt || "") ? ":signal" : ":chat");
    const pending = this.lanes.get(lane);
    const current = pending ? pending.then(deliver,deliver) : deliver();
    this.lanes.set(lane,current);
    try { return await current; }
    finally { if (this.lanes.get(lane) === current) this.lanes.delete(lane); }
  }

  async acceptEnvelope({sender,recipient,receipt,wakeKind,upload}, bytes) {
    if (!isOwner(this, recipient) || !validRelayPeer(sender) ||
        decodeRecipientRoute(bytes).trim().toLowerCase() !== recipient ||
        (receipt && !/^[A-Za-z0-9_-]{1,128}$/.test(receipt))) {
      throw new Error("Bad envelope route");
    }
    await this.checkLegacyStatus(recipient);
    if (this.closing) throw new Error("Account closing");
    const result = receipt
      ? await this.queueEnvelopeWithReceipt(recipient, sender, bytes, receipt)
      : {deliveryId: await this.queueEnvelope(recipient, sender, bytes), duplicate: false};
    this.ctx.waitUntil(this.scheduleUploadCleanup());
    if (!result.duplicate && wakeKind === "message" && !upload && this.env.MODERATION) {
      try {
        this.ctx.storage.sql.exec("INSERT OR IGNORE INTO relay_message_metrics VALUES (?,?)",
          result.deliveryId, Date.now() + RECEIPT_TTL);
        this.countRelayEvent("accepted");
      } catch (_) { /* analytics never interrupt delivery */ }
    }
    const signal = wakeKind === "receipt" && /^sig_[0-9a-f]{32}$/.test(receipt || "");
    if (signal && !result.duplicate) {
      const row = this.ctx.storage.sql.exec("SELECT expires_at FROM relay_queue WHERE id=?",result.deliveryId).toArray()[0];
      if (!row || row.expires_at <= Date.now()) {
        this.removeQueued(result.deliveryId,recipient);
        return {online:false,duplicate:false};
      }
    }
    let online = false;
    for (const ws of this.recipientSockets(recipient)) {
      try {
        const a = ws.deserializeAttachment();
        if (!a?.authenticated || a.authState !== "authenticated" || a.peer !== recipient) continue;
        // Signals may bypass a backlog without advancing its delivery cursor.
        if (signal && !result.duplicate && bytes.length <= RELAY_CHUNK_SIZE) {
          ws.send(RELAY_DELIVERY_PREFIX + (WIRE_BASE + result.deliveryId));
          ws.send(RELAY_SENDER_PREFIX + sender);
          ws.send(bytes);
          this.markSignal(ws, result.deliveryId);
          online = true;
        } else if (!a.replaying) {
          online = (await this.flushQueue(ws, recipient)) || online;
        }

      } catch (_) { /* persistent rows survive a disconnected socket */ }
    }
    if (!(online && (signal || upload)) && !result.duplicate) {
      this.ctx.waitUntil((async () => {
        const wakeId = await sha256Hex(bytes);
        await this.sendPushWake(recipient, null, {wakeId, wakeKind: upload ? "receipt" : wakeKind});
      })().catch(() => console.error("INBOX_WAKE_FAILED")));
    }
    return {online, duplicate: result.duplicate};
  }

  markSignal(ws, id) {
    // Hibernation preserves attachments. Reconnect creates a fresh attachment.
    const a=ws.deserializeAttachment();
    const ids=a.sentSignals || [];
    if (ids.length>=96) { ws.close(1012,"Resync"); return; }
    ws.serializeAttachment({...a,sentSignals:[...ids,id]});
  }

  async checkLegacyStatus(peer) {
    const storage = this.ctx.storage;
    if (!await storage.get("inbox:checked")) {
      const data = await (await relayRequest(this, null, "status", {peer})).json();
      if (data.revoked) await storage.put("relay-revoked:" + peer, Date.now());
      await storage.put("inbox:checked", true);
    }
    if (await storage.get("relay-deleted:" + peer) || await storage.get("relay-revoked:" + peer)) throw new Error("Account revoked");
  }

  ensureRoutes(peer) {
    return this.routeLoad ??= this.loadLegacyRoutes(peer).catch(error=>{
      this.routeLoad=null;
      throw error;
    });
  }

  async loadLegacyRoutes(peer) {
    const storage = this.ctx.storage;
    if (await storage.get("inbox:routes")) return;
    let after = (await storage.get("inbox:after")) || "";
    for (;;) {
      const rows = await (await relayRequest(this, null, "routes", {peer,after})).json();
      storage.transactionSync(() => {
        for (const row of rows) {
          storage.sql.exec("INSERT OR IGNORE INTO relay_routes(token,peer,legacy_hash,until_ms) VALUES (?,?,?,?)",
            row.receipt_id, row.recipient, row.envelope_hash, Date.now()+RECEIPT_TTL);
        }
      });
      if (rows.length < 256) break;
      after = rows.at(-1).receipt_id;
      await storage.put("inbox:after", after);
    }
    await storage.put("inbox:routes", true);
    await this.scheduleUploadCleanup();
  }

  // Legacy rows keep their original wire IDs. Only a recipient ACK removes
  // them. Batch small messages and keep large attachments on a separate page.
  async replayLegacy(ws, peer) {
    if (await this.ctx.storage.get("inbox:drained")) return;
    let after = 0;
    for (;;) {
      const r = await relayRequest(this, null, "next", {peer, after});
      if (r.status === 204) {
        if (!after) await this.ctx.storage.put("inbox:drained", true);
        break;
      }
      if (r.headers.has("X-Batch")) {
        const page = new Uint8Array(await r.arrayBuffer());
        let pos=0;
        while (pos < page.length) {
          const len=readU32(page,pos); pos+=4;
          const {id,sender,size,expires}=JSON.parse(new TextDecoder().decode(page.subarray(pos,pos+len)));
          pos+=len;
          if (id<=after || id>=WIRE_BASE || pos+size>page.length) throw Error("Invalid legacy page");
          after=id;
          if (expires>Date.now()) {
            ws.send(RELAY_DELIVERY_PREFIX+id);
            if(sender) ws.send(RELAY_SENDER_PREFIX+sender);
            ws.send(page.subarray(pos,pos+size));
          }
          pos+=size;
        }
        continue;
      }
      const {id, sender, chunked, expires} = JSON.parse(r.headers.get("X-Row"));
      const data = new Uint8Array(await r.arrayBuffer());
      if (id <= after || id >= WIRE_BASE) throw new Error("Invalid legacy ID");
      after = id;
      if (expires<=Date.now()) continue;
      ws.send(RELAY_DELIVERY_PREFIX + id);
      if (sender) ws.send(RELAY_SENDER_PREFIX + sender);
      if (!chunked) ws.send(data);
      else {
        const count = Math.ceil(data.length / RELAY_CHUNK_SIZE);
        for (let i = 0; i < count; i++) {
          ws.send(RELAY_CHUNK_PREFIX + id + ":" + i + ":" + count);
          ws.send(data.subarray(i*RELAY_CHUNK_SIZE,(i+1)*RELAY_CHUNK_SIZE));
        }
      }
    }
  }

  removeQueued(id, peer) {
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM relay_queue_chunks WHERE delivery_id IN (SELECT id FROM relay_queue WHERE id=? AND recipient=?)", id, peer);
    return sql.exec("DELETE FROM relay_queue WHERE id=? AND recipient=?", id, peer);
  }

  purgeLocal(peer) {
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM relay_queue_chunks WHERE delivery_id IN (SELECT id FROM relay_queue WHERE sender=? OR recipient=?)",peer,peer);
    sql.exec("DELETE FROM relay_queue WHERE sender=? OR recipient=?",peer,peer);
    sql.exec("DELETE FROM relay_send_receipts WHERE sender=? OR recipient=?",peer,peer);
    sql.exec("DELETE FROM relay_upload_chunks WHERE upload_id IN (SELECT upload_id FROM relay_upload_transfers WHERE sender=? OR recipient=?)",peer,peer);
    sql.exec("DELETE FROM relay_upload_transfers WHERE sender=? OR recipient=?",peer,peer);
    sql.exec("DELETE FROM relay_routes WHERE peer=?",peer);
  }

  async cleanupInboxes(peer, revoked) {
    const response = await relayRequest(this, peer, "cleanup", {peer, revoked});
    await response.text();
    this.purgeLocal(peer);
  }

  async internal(request, action) {
    const secret = this.env.RELAY_SHARED_SECRET;
    if (!secret || request.method !== "POST" || new URL(request.url).hostname !== "relay.internal" ||
        request.headers.get("Authorization") !== "Bearer " + secret) {
      return new Response(null,{status:403});
    }
    const meta = JSON.parse(request.headers.get("X-Route") || "{}");
    const {peer,after,id} = meta;
    const sql = this.ctx.storage.sql;
    if (action === "presence" && isOwner(this, peer)) {
      const sessions = [];
      for (const socket of this.ctx.getWebSockets(peer)) {
        try {
          const a = socket.deserializeAttachment();
          if (a?.authenticated && a.authState === "authenticated" && a.peer === peer &&
              a.presenceId && socket.readyState === 1) sessions.push(a.presenceId);
        } catch (_) { return new Response(null, {status:503}); }
      }
      return Response.json(sessions);
    }
    if (action === "deliver") {
      try {
        const bytes = new Uint8Array(await request.arrayBuffer());
        return Response.json(await this.acceptEnvelope(meta,bytes));
      } catch (err) {
        if (err.message === "RELAY_RECEIPT_ID_CONFLICT") return new Response(null,{status:409});
        throw err;
      }
    }
    if (!validRelayPeer(peer)) return new Response(null,{status:400});
    if (action === "upload-source" && isOwner(this,peer) && validRelayPeer(meta.sender)) {
      await this.checkLegacyStatus(peer);
      if (this.closing) return new Response(null,{status:410});
      sql.exec("INSERT OR REPLACE INTO upload_sources VALUES (?,?)",meta.sender,Date.now()+RELAY_UPLOAD_TTL_MS+60000);
      this.ctx.waitUntil(this.scheduleUploadCleanup());
      return Response.json({ok:true});
    }
    if (action === "purge" && isOwner(this, meta.owner)) {
      this.purgeLocal(peer);
      this.purged ??= new Set();
      this.purged.add(peer);
      return Response.json({ok:true});
    }
    if (action === "cleanup" && isOwner(this,peer)) {
      this.closing = true;
      try {
      await this.ctx.storage.put((meta.revoked?"relay-revoked:":"relay-deleted:") + peer,Date.now());
      for (const ws of this.ctx.getWebSockets()) {
        try { ws.close(1008,"Account closed"); } catch (_) {}
      }
      if (this.routeLoad) await this.routeLoad.catch(()=>{});
      if (this.lanes) await Promise.allSettled([...this.lanes.values()]);
      this.purgeLocal(peer);
      // Remove the routing entry only after the remote purge succeeds.
      for (const {owner} of sql.exec("SELECT peer AS owner FROM relay_routes UNION SELECT sender AS owner FROM upload_sources").toArray()) {
        if (owner !== peer && validRelayPeer(owner)) {
          await (await relayRequest(this,owner,"purge",{peer,owner})).text();
        }
        sql.exec("DELETE FROM relay_routes WHERE peer=?",owner);
        sql.exec("DELETE FROM upload_sources WHERE sender=?",owner);
      }
      return Response.json({ok:true});
      } finally { this.closing = false; }
    }
    if (!this.globalRoom) return new Response(null,{status:403});
    if (action === "status") {
      return Response.json({revoked:Boolean(await this.ctx.storage.get("relay-revoked:" + peer))});
    }
    if (action === "routes") {
      return Response.json(sql.exec("SELECT receipt_id,recipient,envelope_hash FROM relay_send_receipts WHERE sender=? AND receipt_id>? ORDER BY receipt_id LIMIT 256",peer,after).toArray());
    }
    if (action === "ack" && Number.isSafeInteger(id) && id>0 && id<WIRE_BASE) {
      this.removeQueued(id,peer);
      return Response.json({ok:true});
    }
    if (action === "next" && Number.isSafeInteger(after) && after>=0) {
      let cursor = after;
      for (;;) {
        const row = sql.exec("SELECT id,sender,envelope,chunked,chunk_count,expires_at FROM relay_queue WHERE recipient=? AND id>? ORDER BY id LIMIT 1",peer,cursor).toArray()[0];
        if (!row) return new Response(null,{status:204});
        cursor = Number(row.id);
        if (row.expires_at <= Date.now()) { this.removeQueued(cursor,peer); continue; }
        if (!row.chunked) {
          const parts=[];
          let length=0;
          for (const item of sql.exec("SELECT id,sender,envelope,chunked,expires_at FROM relay_queue WHERE recipient=? AND id>=? ORDER BY id LIMIT 64",peer,cursor)) {
            if (item.chunked || length>=524288 || item.expires_at<=Date.now() && length) break;
            const info = new TextEncoder().encode(JSON.stringify({id:item.id,sender:item.sender,size:item.envelope.byteLength,expires:item.expires_at}));
            const prefix=new Uint8Array(4);
            new DataView(prefix.buffer).setUint32(0,info.length);
            parts.push(prefix,info,item.envelope);
            length+=4+info.length+item.envelope.byteLength;
          }
          return new Response(new Blob(parts),{headers:{"X-Batch":"1"}});
        }
        let bytes = row.envelope;
        if (row.chunked) {
          const chunks = sql.exec("SELECT chunk_index,chunk FROM relay_queue_chunks WHERE delivery_id=? ORDER BY chunk_index",cursor).toArray();
          if (!chunks.length || chunks.length !== row.chunk_count ||
              chunks.some((c,i)=>c.chunk_index!==i || !c.chunk)) {
            console.error("LEGACY_CHUNK_INCOMPLETE");
            continue;
          }
          bytes = new Blob(chunks.map(c=>c.chunk));
        }
        return new Response(bytes,{headers:{"X-Row":JSON.stringify({id:cursor,sender:row.sender,expires:row.expires_at,chunked:row.chunked})}});
      }
    }
    return new Response(null,{status:404});
  }

  recipientSockets(recipient) {
    // Tags only narrow the search. Every caller still checks authenticated identity.
    const peers = this.ctx.getWebSockets(recipient);
    if (!this.ctx.getTags) return peers;
    // Support sockets accepted before tags were introduced, including hibernation.
    if (!this.untagged) {
      this.untagged = this.ctx.getWebSockets().filter(ws => !this.ctx.getTags(ws).length);
    }
    if (this.untagged.length) {
      this.untagged = this.untagged.filter(ws => ws.readyState === 1);
    }
    return peers.concat(this.untagged);
  }

  async queueEnvelope(recipient, sender, message) {
    if (await this.ctx.storage.get(`relay-revoked:${recipient}`)) {
      throw new Error("Recipient account revoked");
    }
    const bytes =
      typeof message === "string"
        ? new TextEncoder().encode(message)
        : message instanceof ArrayBuffer
          ? new Uint8Array(message)
          : new Uint8Array(
              message.buffer,
              message.byteOffset,
              message.byteLength,
            );

    if (bytes.length < 6) {
      throw new Error("Invalid envelope");
    }

    if (this.sharded && (this.closing || await this.ctx.storage.get("relay-deleted:"+recipient))) throw Error("Recipient closed");
    const ttlSeconds = readU32(bytes, 2);
    const createdAt = Date.now();
    const expiresAt = createdAt + ttlSeconds * 1000;

    const chunked = bytes.length > RELAY_CHUNK_SIZE;
    const chunkCount = chunked
      ? Math.ceil(bytes.length / RELAY_CHUNK_SIZE)
      : 0;

    /*
     * Keep the legacy single-BLOB row for small envelopes.
     *
     * Large envelopes are represented by one logical parent row
     * plus <=512 KiB child BLOB rows. This stays below the
     * Durable Objects SQLite 2 MiB row/BLOB limit.
     */
    this.ctx.storage.sql.exec(
      `INSERT INTO relay_queue
        (
          recipient,
          sender,
          envelope,
          created_at,
          expires_at,
          chunked,

          chunk_count
        )
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
      recipient,
      sender,
      chunked ? new Uint8Array(0) : bytes,
      createdAt,
      expiresAt,
      chunked ? 1 : 0,
      chunkCount,
    );

    const row = this.ctx.storage.sql
      .exec(`SELECT last_insert_rowid() AS id`)
      .one();

    const deliveryId = Number(row.id);

    if (!chunked) {
      return deliveryId;
    }

    for (
      let chunkIndex = 0;
      chunkIndex < chunkCount;
      chunkIndex++
    ) {
      const start = chunkIndex * RELAY_CHUNK_SIZE;
      const end = Math.min(
        start + RELAY_CHUNK_SIZE,
        bytes.length,
      );

      this.ctx.storage.sql.exec(
        `INSERT INTO relay_queue_chunks
          (delivery_id, chunk_index, chunk)
         VALUES (?, ?, ?)`,
        deliveryId,
        chunkIndex,
        bytes.slice(start, end),
      );
    }

    return deliveryId;
  }

  async queueEnvelopeWithReceipt(recipient, sender, message, receiptId) {
    if (await this.ctx.storage.get(`relay-revoked:${recipient}`)) {
      throw new Error("Recipient account revoked");
    }
    const bytes =
      typeof message === "string"
        ? new TextEncoder().encode(message)
        : message instanceof ArrayBuffer
          ? new Uint8Array(message)
          : new Uint8Array(
              message.buffer,
              message.byteOffset,
              message.byteLength,
            );

    if (bytes.length < 8) {
      throw new Error("Invalid envelope");
    }

    const decodedRecipient = decodeRecipientRoute(bytes)
      .trim()
      .toLowerCase();

    if (!decodedRecipient || decodedRecipient !== recipient) {
      throw new Error("Receipt envelope recipient mismatch");
    }

    const digest = await crypto.subtle.digest("SHA-256", bytes);
    const envelopeHash = Array.from(new Uint8Array(digest))
      .map((value) => value.toString(16).padStart(2, "0"))
      .join("");

    if (this.sharded && (this.closing || await this.ctx.storage.get("relay-deleted:"+recipient) ||
        await this.ctx.storage.get("relay-revoked:"+recipient))) throw Error("Recipient closed");
    const createdAt = Date.now();
    const expiresAt = createdAt + readU32(bytes, 2) * 1000;
    const chunked = bytes.length > RELAY_CHUNK_SIZE;
    const chunkCount = chunked
      ? Math.ceil(bytes.length / RELAY_CHUNK_SIZE)
      : 0;

    /*
     * The receipt ledger and queued envelope must commit together.
     * A retry with the same sender, receipt ID, recipient and bytes
     * returns the original delivery ID instead of creating a duplicate.
     */
    return this.ctx.storage.transactionSync(() => {
      const existingRows = Array.from(
        this.ctx.storage.sql.exec(
          `SELECT recipient, envelope_hash, delivery_id
           FROM relay_send_receipts
           WHERE sender = ? AND receipt_id = ?`,
          sender,
          receiptId,
        ),
      );

      if (existingRows.length > 0) {
        const existing = existingRows[0];

        if (
          existing.recipient !== recipient ||
          existing.envelope_hash !== envelopeHash
        ) {
          throw new Error("RELAY_RECEIPT_ID_CONFLICT");
        }

        return {
          deliveryId: Number(existing.delivery_id),
          duplicate: true,
        };
      }

      this.ctx.storage.sql.exec(
        `INSERT INTO relay_queue
          (recipient, sender, envelope, created_at, expires_at,
           chunked, chunk_count)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
        recipient,
        sender,
        chunked ? new Uint8Array(0) : bytes,
        createdAt,
        expiresAt,
        chunked ? 1 : 0,
        chunkCount,
      );

      const row = this.ctx.storage.sql
        .exec(`SELECT last_insert_rowid() AS id`)
        .one();

      const deliveryId = Number(row.id);

      if (chunked) {
        for (
          let chunkIndex = 0;
          chunkIndex < chunkCount;
          chunkIndex++
        ) {
          const start = chunkIndex * RELAY_CHUNK_SIZE;
          const end = Math.min(start + RELAY_CHUNK_SIZE, bytes.length);

          this.ctx.storage.sql.exec(
            `INSERT INTO relay_queue_chunks
              (delivery_id, chunk_index, chunk)
             VALUES (?, ?, ?)`,
            deliveryId,
            chunkIndex,
            bytes.slice(start, end),
          );
        }
      }

      this.ctx.storage.sql.exec(
        `INSERT INTO relay_send_receipts
          (sender, receipt_id, recipient, envelope_hash,
           delivery_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?)`,
        sender,
        receiptId,
        recipient,
        envelopeHash,
        deliveryId,
        createdAt,
      );

      return { deliveryId, duplicate: false };
    });
  }

  async handleSendWithReceipt(
    ws,
    receiptId,
    message,
    { wakeKind = "message" } = {},
  ) {
    const attachment = ws.deserializeAttachment() || {};

    if (
      attachment.authenticated !== true ||
      attachment.authState !== "authenticated"
    ) {
      throw new Error("Relay authentication required");
    }

    const sender = String(attachment.peer || "").trim().toLowerCase();

    if (!sender) {
      throw new Error("Missing authenticated sender");
    }

    const bytes =
      message instanceof ArrayBuffer
        ? new Uint8Array(message)
        : new Uint8Array(
            message.buffer,
            message.byteOffset,
            message.byteLength,
          );

    const recipient = decodeRecipientRoute(bytes).trim().toLowerCase();

    if (!recipient) {
      throw new Error("Missing envelope recipient");
    }

    if (this.sharded) {
      await this.routeEnvelope(sender, recipient, bytes, receiptId, wakeKind);
      ws.send(RELAY_SEND_OK_PREFIX + receiptId);
      return;
    }
    await this.queueEnvelopeWithReceipt(
      recipient,
      sender,
      bytes,
      receiptId,
    );

    // The envelope and idempotency record are durable before this ACK.
    ws.send(`${RELAY_SEND_OK_PREFIX}${receiptId}`);

    // Online delivery still uses the existing queue/chunk/recipient-ACK
    // protocol. The queued row is NOT deleted by this sender receipt.
    let deliveredOnline = false;

    for (const peer of this.recipientSockets(recipient)) {
      if (peer === ws) continue;

      try {
        const peerAttachment = peer.deserializeAttachment();

        if (
          peerAttachment?.authenticated === true &&
          peerAttachment?.authState === "authenticated" &&
          String(peerAttachment.peer || "").trim().toLowerCase() === recipient
        ) {
          deliveredOnline = await this.flushQueue(peer, recipient);
          break;
        }
      } catch (_) {
        // Ignore a disconnected peer; the durable queue remains.
      }
    }

    // New clients identify signaling receipts. Online signaling already went
    // over the socket. CALL_WAKE still rings independently on sleeping phones.
    // Offline signals retain a silent sync fallback for older receivers.
    const onlineSignal = deliveredOnline && wakeKind === "receipt" &&
      /^sig_[0-9a-f]{32}$/.test(receiptId);
    if (!onlineSignal) {
      const wakeId = await sha256Hex(bytes);
      this.ctx.waitUntil(
        this.sendPushWake(recipient, null, { wakeKind, wakeId }).catch(() => {
          console.error("FCM_MESSAGE_WAKE_FAILED");
        }),
      );
    }
  }

  sendUploadError(ws, uploadId, code) {
    try {
      ws.send(
        `${RELAY_UPLOAD_ERROR_PREFIX}${JSON.stringify({
          uploadId: uploadId || "",
          code,
        })}`,
      );
    } catch (_) {}
  }

  async handleUploadStart(ws, payload, sender) {
    let uploadId = "";

    try {
      const meta = JSON.parse(payload);
      uploadId = String(meta.uploadId || "");

      const recipient = String(meta.recipient || "")
        .trim()
        .toLowerCase();
      const totalBytes = Number(meta.totalBytes);
      const chunkCount = Number(meta.chunkCount);
      const receiptId = meta.receiptId == null
        ? null
        : String(meta.receiptId).trim();

      if (
        !sender ||
        !/^[0-9a-f-]{36}$/i.test(uploadId) ||
        !recipient ||
        recipient.length > 128 ||
        !Number.isInteger(totalBytes) ||
        totalBytes < 1 ||
        totalBytes > RELAY_UPLOAD_MAX_BYTES ||
        !Number.isInteger(chunkCount) ||
        chunkCount !== Math.ceil(
          totalBytes / RELAY_UPLOAD_CHUNK_SIZE,
        ) ||
        (receiptId !== null &&
          !/^[A-Za-z0-9_-]{1,128}$/.test(receiptId))
      ) {
        this.sendUploadError(ws, uploadId, "invalid_start");
        return;
      }

      if (this.sharded && sender!==recipient) {
        this.purged?.delete(recipient);
        await (await relayRequest(this,recipient,"upload-source",{peer:recipient,sender})).text();
        if (this.purged?.has(recipient) || this.closing) throw Error("Closed transfer");
      }
      const now = Date.now();

      this.ctx.storage.sql.exec(
        `DELETE FROM relay_upload_chunks
         WHERE upload_id IN (
           SELECT upload_id FROM relay_upload_transfers
           WHERE expires_at <= ?
         )`,
        now,
      );

      this.ctx.storage.sql.exec(
        `DELETE FROM relay_upload_transfers WHERE expires_at <= ?`,
        now,
      );

      const existing = this.ctx.storage.sql.exec(
        `SELECT upload_id, sender, recipient, receipt_id, total_bytes,
                chunk_count, status
         FROM relay_upload_transfers
         WHERE upload_id = ?`,
        uploadId,
      ).toArray()[0];

      if (existing) {
        const sameTransfer =
          existing.sender === sender &&
          existing.recipient === recipient &&
          existing.receipt_id === receiptId &&
          Number(existing.total_bytes) === totalBytes &&
          Number(existing.chunk_count) === chunkCount;

        if (!sameTransfer || existing.status === "finalizing") {
          this.sendUploadError(ws, uploadId, "upload_id_conflict");
          return;
        }

        let receivedIndexes = [];
        if (existing.status === "completed") {
          receivedIndexes = Array.from(
            { length: chunkCount },
            (_, index) => index,
          );
        } else if (existing.status === "uploading") {
          receivedIndexes = Array.from(this.ctx.storage.sql.exec(
            `SELECT chunk_index FROM relay_upload_chunks
             WHERE upload_id = ? ORDER BY chunk_index ASC`,
            uploadId,
          )).map((row) => Number(row.chunk_index));
        } else {
          this.sendUploadError(ws, uploadId, "upload_state_invalid");
          return;
        }

        ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
          type: "started",
          uploadId,
          receivedBytes: receivedIndexes.reduce((sum, index) => {
            const start = index * RELAY_UPLOAD_CHUNK_SIZE;
            return sum + Math.min(
              RELAY_UPLOAD_CHUNK_SIZE,
              totalBytes - start,
            );
          }, 0),
          totalBytes,
          receivedIndexes,
          completed: existing.status === "completed",
        })}`);
        return;
      }

      this.ctx.storage.sql.exec(
        `INSERT INTO relay_upload_transfers
          (upload_id, sender, recipient, receipt_id, total_bytes, chunk_count,
           received_count, created_at, expires_at, status)
         VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?, 'uploading')`,
        uploadId,
        sender,
        recipient,
        receiptId,
        totalBytes,
        chunkCount,
        now,
        now + RELAY_UPLOAD_TTL_MS,
      );

      if (this.sharded) this.ctx.waitUntil(this.scheduleUploadCleanup());
      ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
        type: "started",
        uploadId,
        receivedBytes: 0,
        totalBytes,
      })}`);
    } catch (_) {
      this.sendUploadError(ws, uploadId, "invalid_start");
    }
  }

  async handleUploadChunk(ws, frame, sender) {
    let uploadId = "";

    try {
      // 5-byte magic + 36-byte UUID + three uint32 fields = 53 bytes.
      if (frame.length < 53) {
        this.sendUploadError(ws, uploadId, "invalid_chunk_frame");
        return;
      }

      uploadId = String.fromCharCode(...frame.subarray(5, 41));

      const chunkIndex = readU32(frame, 41);
      const chunkCount = readU32(frame, 45);
      const totalBytes = readU32(frame, 49);
      const chunk = frame.slice(53);

      if (
        !/^[0-9a-f-]{36}$/i.test(uploadId) ||
        !sender ||
        chunk.length < 1 ||
        chunk.length > RELAY_UPLOAD_CHUNK_SIZE
      ) {
        this.sendUploadError(ws, uploadId, "invalid_chunk");
        return;
      }

      const transfer = this.ctx.storage.sql.exec(
        `SELECT upload_id, sender, recipient, receipt_id, total_bytes, chunk_count,
                received_count, expires_at, status
         FROM relay_upload_transfers WHERE upload_id = ?`,
        uploadId,
      ).toArray()[0];

      if (
        !transfer ||
        transfer.sender !== sender ||
        transfer.status !== "uploading" ||
        Number(transfer.expires_at) <= Date.now() ||
        Number(transfer.total_bytes) !== totalBytes ||
        Number(transfer.chunk_count) !== chunkCount ||

        chunkIndex >= chunkCount ||
        chunkCount !== Math.ceil(
          totalBytes / RELAY_UPLOAD_CHUNK_SIZE,
        )
      ) {
        this.sendUploadError(ws, uploadId, "unknown_or_invalid_transfer");
        return;
      }

      const expectedLength = chunkIndex === chunkCount - 1
        ? totalBytes - RELAY_UPLOAD_CHUNK_SIZE * (chunkCount - 1)
        : RELAY_UPLOAD_CHUNK_SIZE;

      if (chunk.length !== expectedLength) {
        this.sendUploadError(ws, uploadId, "invalid_chunk_size");
        return;
      }

      const previous = this.ctx.storage.sql.exec(
        `SELECT chunk FROM relay_upload_chunks
         WHERE upload_id = ? AND chunk_index = ?`,
        uploadId,
        chunkIndex,
      ).toArray()[0];

      if (previous) {
        const previousBytes = new Uint8Array(previous.chunk);
        const identical =
          previousBytes.length === chunk.length &&
          previousBytes.every(
            (value, index) => value === chunk[index],
          );

        if (!identical) {
          this.sendUploadError(ws, uploadId, "chunk_conflict");
          return;
        }
      } else {
        this.ctx.storage.sql.exec(
          `INSERT INTO relay_upload_chunks
            (upload_id, chunk_index, chunk)
           VALUES (?, ?, ?)`,
          uploadId,
          chunkIndex,
          chunk,
        );

        this.ctx.storage.sql.exec(
          `UPDATE relay_upload_transfers
           SET received_count = received_count + 1
           WHERE upload_id = ? AND status = 'uploading'`,
          uploadId,
        );
      }

      const sum = this.ctx.storage.sql.exec(
        `SELECT COALESCE(SUM(length(chunk)), 0) AS received_bytes
         FROM relay_upload_chunks WHERE upload_id = ?`,
        uploadId,
      ).one();

      ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
        type: "chunk",
        uploadId,
        index: chunkIndex,
        receivedBytes: Number(sum?.received_bytes || 0),
        totalBytes,
      })}`);
    } catch (_) {
      this.sendUploadError(ws, uploadId, "chunk_storage_failed");
    }
  }

  async handleUploadDone(ws, payload, sender) {
    let uploadId = "";

    try {
      const meta = JSON.parse(payload);
      uploadId = String(meta.uploadId || "");

      if (!/^[0-9a-f-]{36}$/i.test(uploadId) || !sender) {
        this.sendUploadError(ws, uploadId, "invalid_done");
        return;
      }

      const transfer = this.ctx.storage.sql.exec(
        `SELECT upload_id, sender, recipient, receipt_id, total_bytes, chunk_count,
                received_count, expires_at, status
         FROM relay_upload_transfers WHERE upload_id = ?`,
        uploadId,
      ).toArray()[0];

      if (!transfer || transfer.sender !== sender) {
        this.sendUploadError(ws, uploadId, "unknown_transfer");
        return;
      }

      // A concurrent DONE must not start a second delivery.
      if (transfer.status === "finalizing") {
        this.sendUploadError(ws, uploadId, "upload_in_progress");
        return;
      }

      // Make a repeated DONE request safe if the final ACK was lost.
      if (transfer.status === "completed") {
        ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
          type: "done",
          uploadId,
          totalBytes: Number(transfer.total_bytes),
          delivery: "accepted",
        })}`);
        return;
      }

      if (
        transfer.status !== "uploading" ||
        Number(transfer.expires_at) <= Date.now() ||
        Number(transfer.received_count) !== Number(transfer.chunk_count)
      ) {
        this.sendUploadError(
          ws,
          uploadId,
          "upload_incomplete_or_expired",
        );
        return;
      }

      const rows = Array.from(this.ctx.storage.sql.exec(
        `SELECT chunk_index, chunk FROM relay_upload_chunks
         WHERE upload_id = ? ORDER BY chunk_index ASC`,
        uploadId,
      ));

      if (rows.length !== Number(transfer.chunk_count)) {
        this.sendUploadError(ws, uploadId, "missing_chunks");
        return;
      }

      const envelope = new Uint8Array(Number(transfer.total_bytes));
      let offset = 0;

      for (let index = 0; index < rows.length; index++) {
        if (Number(rows[index].chunk_index) !== index) {
          this.sendUploadError(ws, uploadId, "chunk_order_invalid");
          return;
        }

        const part = new Uint8Array(rows[index].chunk);

        if (offset + part.length > envelope.length) {
          this.sendUploadError(ws, uploadId, "envelope_size_invalid");
          return;
        }

        envelope.set(part, offset);
        offset += part.length;
      }

      if (offset !== envelope.length) {
        this.sendUploadError(ws, uploadId, "envelope_size_invalid");
        return;
      }

      const envelopeRecipient = decodeRecipientRoute(envelope)
        .trim()
        .toLowerCase();

      if (
        !envelopeRecipient ||
        envelopeRecipient !== transfer.recipient
      ) {
        this.sendUploadError(ws, uploadId, "recipient_mismatch");
        return;
      }

      // Atomically claim finalization to prevent duplicate delivery.
      const claim = this.ctx.storage.sql.exec(
        `UPDATE relay_upload_transfers
         SET status = 'finalizing'
         WHERE upload_id = ? AND sender = ? AND status = 'uploading'
         RETURNING upload_id`,
        uploadId,
        sender,
      );

      if (claim.toArray().length === 0) {
        const latest = this.ctx.storage.sql.exec(
          `SELECT upload_id, sender, recipient, total_bytes, chunk_count,
                  received_count, expires_at, status
           FROM relay_upload_transfers WHERE upload_id = ?`,
          uploadId,
        ).toArray()[0];

        if (latest?.status === "completed" && latest.sender === sender) {
          ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
            type: "done",
            uploadId,
            totalBytes: Number(latest.total_bytes),
            delivery: "accepted",
          })}`);
        } else if (
          latest?.status === "finalizing" &&
          latest.sender === sender
        ) {
          this.sendUploadError(ws, uploadId, "upload_in_progress");
        } else {
          this.sendUploadError(
            ws,
            uploadId,
            "upload_incomplete_or_expired",
          );
        }
        return;
      }

      let delivery;
      if (this.sharded) {
        const answer = await this.routeEnvelope(sender,transfer.recipient,envelope,
          transfer.receipt_id || "upload_" + uploadId,"receipt",true);
        delivery = answer.online ? "online" : "queued";
      } else if (transfer.receipt_id) {
        // Receipt-based uploads are placed in the durable recipient queue
        // before the sender receives completion. Retries with the same
        // receipt ID reuse the original queue row.
        await this.queueEnvelopeWithReceipt(
          transfer.recipient,
          sender,
          envelope,
          transfer.receipt_id,
        );
        delivery = "accepted";
        for (const peer of this.recipientSockets(transfer.recipient)) {
          if (peer === ws) continue;
          try {
            const peerAttachment = peer.deserializeAttachment();
            if (
              peerAttachment?.authenticated === true &&
              peerAttachment?.authState === "authenticated" &&
              String(peerAttachment.peer || "").trim().toLowerCase() ===
                transfer.recipient
            ) {
              delivery = await this.flushQueue(peer, transfer.recipient)
                ? "online"
                : "queued";
              break;
            }
          } catch (_) {
            // The durable row remains available for a reconnect.
          }
        }
      } else {
        delivery = await this.deliverUploadedEnvelope(
          ws,
          transfer.recipient,
          sender,
          envelope,
        );
      }

      this.ctx.storage.sql.exec(
        `UPDATE relay_upload_transfers
         SET status = 'completed'
         WHERE upload_id = ? AND sender = ? AND status = 'finalizing'`,
        uploadId,
        sender,
      );

      this.ctx.storage.sql.exec(
        `DELETE FROM relay_upload_chunks WHERE upload_id = ?`,
        uploadId,
      );

      ws.send(`${RELAY_UPLOAD_ACK_PREFIX}${JSON.stringify({
        type: "done",
        uploadId,
        totalBytes: envelope.length,
        delivery,
      })}`);
    } catch (_) {
      // A failed durable queue transaction must be retryable with the same
      // completed upload bytes instead of leaving the transfer stuck in
      // finalizing until its TTL expires.
      try {
        this.ctx.storage.sql.exec(
          `UPDATE relay_upload_transfers
           SET status = 'uploading'
           WHERE upload_id = ? AND sender = ? AND status = 'finalizing'`,
          uploadId,
          sender,
        );
      } catch (_) {}
      this.sendUploadError(ws, uploadId, "finalize_failed");
    }
  }

  async deliverUploadedEnvelope(senderSocket, recipient, sender, envelope) {
    await this.queueEnvelope(recipient, sender, envelope);
    let deliveredOnline = false;
    for (const peer of this.recipientSockets(recipient)) {
      if (peer === senderSocket) continue;

      try {
        const peerAttachment = peer.deserializeAttachment();

        if (
          peerAttachment?.authenticated === true &&
          peerAttachment?.authState === "authenticated" &&
          String(peerAttachment.peer || "").trim().toLowerCase() === recipient
        ) {
          deliveredOnline = await this.flushQueue(peer, recipient);
          break;
        }
      } catch (_) {
        // Ignore disconnected peers; continue to the durable queue.
      }
    }

    if (!deliveredOnline) {
      this.ctx.waitUntil(
        // Upload completion is only a follow-up sync hint; the original
      // envelope already produced the user's message notification.
      this.sendPushWake(recipient, null, { wakeKind: "receipt" }).catch(() => {
          console.error("FCM_UPLOAD_WAKE_FAILED");
        }),
      );
    }
    return deliveredOnline ? "online" : "queued";
  }

  async flushQueue(ws, recipient) {
    const now = Date.now();

    // A short, fixed window avoids resending the same unacknowledged files on
    // every burst. A new socket, hibernation or a failed flush always replays.
    this.flushWindows ??= new WeakMap();
    const prior = this.flushWindows.get(ws);
    const window = prior?.recipient === recipient && prior.until > now
      ? prior : { recipient, until: now + 2000, last: 0 };
    const sentSignals = new Set(this.sharded ? ws.deserializeAttachment().sentSignals : []);
    let last = window.last;
    const result = this.ctx.storage.sql.exec(
      `SELECT
         id,
         sender,
         envelope,
         expires_at,
         chunked,
         chunk_count
       FROM relay_queue
       WHERE recipient = ? AND id > ?
       ORDER BY id ASC`,
      recipient, window.last,
    );

    for (const row of result) {
      try {
        if (Number(row.expires_at) <= now) {
          this.ctx.storage.sql.exec(
            `DELETE FROM relay_queue_chunks
             WHERE delivery_id = ?`,
            row.id,
          );

          this.ctx.storage.sql.exec(
            `DELETE FROM relay_queue
             WHERE id = ? AND recipient = ?`,
            row.id,
            recipient,
          );

          continue;
        }

        let chunks = null;

        // Validate the complete chunk set BEFORE sending any
        // delivery metadata, so a damaged old row cannot block
        // or misroute subsequent deliveries.
        if (Number(row.chunked) === 1) {
          chunks = Array.from(
            this.ctx.storage.sql.exec(
              `SELECT chunk_index, chunk
               FROM relay_queue_chunks
               WHERE delivery_id = ?
               ORDER BY chunk_index ASC`,
              row.id,
            ),
          );

          const expectedCount = Number(row.chunk_count);
          const valid =
            Number.isInteger(expectedCount) &&
            expectedCount > 0 &&
            chunks.length === expectedCount &&
            chunks.every(
              (chunk, index) =>
                Number(chunk.chunk_index) === index &&
                chunk.chunk != null,
            );

          if (!valid) {
            console.error("RELAY_QUEUE_CHUNK_INCOMPLETE");
            continue;
          }
        }

        // Send metadata only after the delivery is fully validated.

        const wireId = Number(row.id) + (this.sharded ? WIRE_BASE : 0);
        if (sentSignals.has(Number(row.id))) {
          last = Number(row.id);
          continue;
        }
        ws.send(`${RELAY_DELIVERY_PREFIX}${wireId}`);

        if (typeof row.sender === "string" && row.sender) {
          ws.send(`${RELAY_SENDER_PREFIX}${row.sender}`);
        }

        if (chunks !== null) {
          const expectedCount = Number(row.chunk_count);

          for (let index = 0; index < chunks.length; index++) {
            ws.send(
              `${RELAY_CHUNK_PREFIX}${wireId}:${index}:${expectedCount}`,
            );

            ws.send(new Uint8Array(chunks[index].chunk));
          }
        } else {
          ws.send(new Uint8Array(row.envelope));
        }
        last = Number(row.id);
      } catch (_) {
        console.error("RELAY_QUEUE_FLUSH_FAILED");
        this.flushWindows.delete(ws);
        return false;
      }
    }

    this.flushWindows.set(ws, { ...window, last });
    return true;
  }

  // Only cache service credentials in this room's memory. Device registrations
  // are always read fresh from Directory, including after logout or rotation.
  async fcmBearer(rejected) {
    if (rejected && this.fcmToken?.token === rejected) this.fcmToken = null;
    if (this.fcmToken?.refreshAt > Date.now()) return this.fcmToken.token;
    if (!this.fcmRefresh) {
      this.fcmRefresh = createFcmAccessToken(
        this.env.FCM_CLIENT_EMAIL, this.env.FCM_PRIVATE_KEY,
      ).then(entry => {
        this.fcmToken = entry;
        return entry.token;
      }).finally(() => { this.fcmRefresh = null; });
    }
    return this.fcmRefresh;
  }

  async sendPushWake(
    recipient,
    callMeta = null,
    { wakeKind = "message", wakeId: stableWakeId = null } = {},
  ) {
    const directoryUrl = this.env.DIRECTORY_URL;
    const sharedSecret = this.env.RELAY_SHARED_SECRET;
    const projectId = this.env.FCM_PROJECT_ID;
    if (!Object.values(wakeConfiguration(this.env)).every(Boolean)) {
      console.error("FCM_CONFIG_MISSING");
      return;
    }

    let response;

    try {
      response = await fetch(
        `${directoryUrl}/v1/users/${encodeURIComponent(recipient)}/push-token`,
        {
          headers: {
            Authorization: `Bearer ${sharedSecret}`,
          },
        },
      );
    } catch (_) {
      console.error("FCM_DIRECTORY_FETCH_FAILED");
      return;
    }

    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      console.error("FCM_DIRECTORY_ERROR");
      return;
    }

    let body;

    try {
      body = await response.json();
    } catch (_) {
      console.error("FCM_DIRECTORY_INVALID_RESPONSE");
      return;
    }

    const registrations = Array.isArray(body.pushRegistrations)
      ? body.pushRegistrations
      : body.push
        ? [body.push]
        : [];

    const validRegistrations = registrations.filter(
      (registration) =>
        registration &&
        typeof registration.token === "string" &&
        registration.token &&
        (registration.platform === "android" ||
          registration.platform === "ios"),
    );

    if (validRegistrations.length === 0) {
      console.error("FCM_NO_VALID_REGISTRATIONS");
      return;
    }

    // A stable ciphertext digest is shared across device registrations
    // for this envelope. Other sync wakes receive an opaque random ID.
    const wakeId =
      typeof stableWakeId === "string" &&
      /^[a-f0-9]{64}$/.test(stableWakeId)
        ? stableWakeId
        : crypto.randomUUID();

    let accessToken;

    try {
      accessToken = await this.fcmBearer();
    } catch (_) {
      console.error("FCM_ACCESS_TOKEN_ERROR");
      return;
    }

    const sends = validRegistrations.map(async (registration) => {
      const result = await sendFcmMessage({
        projectId,
        accessToken,
        refreshAccessToken: rejected => this.fcmBearer(rejected),
        token: registration.token,
        data: {
          wake: "1",
          wakeId,
          ...(callMeta?.signalingVersion === CALL_WAKE_SIGNALING_VERSION
            ? { signalingVersion: String(CALL_WAKE_SIGNALING_VERSION) } : {}),
          ...(callMeta?.group === true
            ? { type: "group-call", roomId: callMeta.callId, sentAt: String(callMeta.sentAt) }
            : callMeta?.status === "ended"
            ? {
                type: "call-ended",
                callId: callMeta.callId,
              }
            : callMeta
            ? {
                type: "call",
                callId: callMeta.callId,
                remoteNickname: callMeta.from,
                kind: callMeta.kind,
                ...(callMeta.chatId
                  ? { chatId: callMeta.chatId }
                  : {}),
              }
            : {}),
        },
        // Keep every Android FCM wake urgent, including receipt-sync wakes.
        eventKind: callMeta ? "call" : wakeKind,
        ttl: callMeta ? "45s" : "604800s",
        // Message wakes must not collapse while a phone is offline: each
        // verified relay envelope gets its own notification after decryption.
        // Receipt-only sync wakes remain collapsible because only the newest
        // sync hint matters.
        collapseKey: callMeta || wakeKind !== "receipt"
          ? null
          : "stellar-receipt",
        platform: registration.platform,
      });

      if (result === "invalid-token") {
        await removePushToken(
          directoryUrl,
          sharedSecret,
          recipient,
          registration.token,
        );
      }
    });

    await Promise.all(sends);
  }

  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path.startsWith("/_inbox/")) return this.internal(request,path.slice(8));
    if (path === "/v1/internal/account-delete" && request.method === "POST") {
      if (!accountDeletionSecretValid(this.env, request)) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }
      let body;
      try { body = await request.json(); } catch (_) {
        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }
      const nickname = String(body?.nickname || "").trim().toLowerCase();
      const requestId = body?.requestId;
      if (!validRelayPeer(nickname) || typeof requestId !== "string" ||
          !/^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(requestId)) {
        return Response.json({ error: "Invalid account deletion" }, { status: 400 });
      }
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue_chunks WHERE delivery_id IN
         (SELECT id FROM relay_queue WHERE recipient = ? OR sender = ?)`,
        nickname, nickname,
      );
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue WHERE recipient = ? OR sender = ?`,
        nickname, nickname,
      );
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_send_receipts WHERE recipient = ? OR sender = ?`,
        nickname, nickname,
      );
      for (const ws of this.ctx.getWebSockets()) {
        if (ws.deserializeAttachment()?.peer === nickname) {
          try { ws.close(1008, "Account deleted"); } catch (_) {}
        }
      }
      if (this.globalRoom) await this.cleanupInboxes(nickname,false);
      return Response.json({ ok: true, requestId });
    }
    if (path === "/v1/internal/guard-revoke" && request.method === "POST") {
      const secret = this.env.GUARD_MODERATOR_ACTION_SECRET;
      if (typeof secret !== "string" || secret.length < 32 ||
          secret === this.env.RELAY_SHARED_SECRET ||
          request.headers.get("Authorization") !== `Bearer ${secret}`) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }
      let body;
      try { body = await request.json(); } catch (_) {
        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }
      const nickname = body?.nickname;
      if (!validRelayPeer(nickname)) {
        return Response.json({ error: "Invalid identity" }, { status: 400 });
      }
      await this.ctx.storage.put(`relay-revoked:${nickname}`, Date.now());
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue_chunks WHERE delivery_id IN
         (SELECT id FROM relay_queue WHERE recipient = ? OR sender = ?)`,
        nickname, nickname,
      );
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue WHERE recipient = ? OR sender = ?`,
        nickname, nickname,
      );
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_send_receipts WHERE recipient = ? OR sender = ?`,
        nickname, nickname,
      );
      for (const ws of this.ctx.getWebSockets()) {
        if (ws.deserializeAttachment()?.peer === nickname) {
          try { ws.close(1008, "Account revoked"); } catch (_) {}
        }
      }
      if (this.globalRoom) await this.cleanupInboxes(nickname,true);
      return Response.json({ ok: true });
    }

    if (request.headers.get("Upgrade") !== "websocket") {
      return Response.json({
        ok: true,
        service: "stellar-relay",
      });
    }

    const rawPeer =
      new URL(request.url).searchParams.get("peer");

    const normalizedPeer = String(rawPeer || "")
      .trim()
      .toLowerCase();

    if (!validRelayPeer(normalizedPeer)) {
      return new Response("Invalid peer", { status: 400 });
    }

    if (this.sharded && !isOwner(this, normalizedPeer)) return new Response(null,{status:403});
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];

    this.ctx.acceptWebSocket(server, [normalizedPeer]);

    const challenge = createRelayChallenge();

    server.serializeAttachment({
      peer: normalizedPeer,
      authenticated: false,
      platform: platformHint(request.headers.get("user-agent") || ""),
      authState: "challenge-sent",
      challenge,
      challengeExpiresAt: Date.now() + RELAY_AUTH_TTL_MS,
    });

    server.send(
      `${RELAY_AUTH_CHALLENGE_PREFIX}${challenge}`,
    );

    /*
     * IMPORTANT:
     * No queue flush here.
     *
     * The socket is only routing-identified by ?peer=.
     * It is not authenticated until the XEd25519 challenge
     * completes through the Directory.
     */

    return new Response(null, {
      status: 101,
      webSocket: client,
    });
  }

  countRelayEvent(kind) {
    try {
      if (!this.env.MODERATION) return;
      const room = this.env.MODERATION.get(this.env.MODERATION.idFromName("global"));
      this.ctx.waitUntil(room.fetch("https://moderation.internal/metric", {
        method:"POST", body:kind,
      }).then(r=>r.body?.cancel()).catch(()=>console.warn("RELAY_METRIC_FAILED")));
    } catch (_) { /* Never fail delivery for an optional counter. */ }
  }

  // Presence is best-effort. Never block delivery or authentication on analytics.
  recordPresence(ws, closed = false) {
    try {
      const a = ws.deserializeAttachment();
      if (!this.env.MODERATION || !a?.authenticated || !a.presenceId) return;
      const now = Date.now();
      if (!closed && now - (a.lastPresenceAt || 0) < 45000) return;
      if (!closed) ws.serializeAttachment({ ...a, lastPresenceAt: now });
      const target = this.env.MODERATION.get(this.env.MODERATION.idFromName("global"));
      const payload = {
        nickname: a.peer, sid: a.presenceId, registration: a.registrationId,
        device: a.deviceId, platform: a.platform, version: a.version,
        started: a.authenticatedAt, at: now, closed,
      };
      this.ctx.waitUntil(target.fetch("https://moderation.internal/presence", {
        method: "POST", body: JSON.stringify(payload),
      }).then(r => r.body?.cancel()).catch(() => console.warn("PRESENCE_UPDATE_FAILED")));
    } catch (_) { /* Disconnect cleanup can race hibernation. */ }
  }

  async webSocketMessage(ws, message) {

    const attachment = ws.deserializeAttachment() || {};
    if (this.sharded && !isOwner(this, attachment.peer)) {
      ws.close(1012,"Reconnect");
      return;
    }
    if (attachment.peer &&
        await this.ctx.storage.get(`relay-revoked:${attachment.peer}`)) {
      try { ws.close(1008, "Account revoked"); } catch (_) {}
      return;
    }
    const now = Date.now();

    /*
     * Authentication protocol is the only accepted protocol
     * before authenticated=true.
     */
    if (!attachment.authenticated) {
      if (
        typeof message !== "string" ||
        !message.startsWith(RELAY_AUTH_RESPONSE_PREFIX)
      ) {
        try {
          ws.close(1008, "Relay authentication required");
        } catch (_) {}
        return;
      }

      if (attachment.authState !== "challenge-sent") {
        try {
          ws.close(1008, "Invalid relay authentication state");
        } catch (_) {}
        return;
      }

      if (
        !attachment.challenge ||
        Number(attachment.challengeExpiresAt) < now
      ) {
        try {
          ws.close(1008, "Relay authentication expired");
        } catch (_) {}
        return;
      }

      let response;

      try {
        response = JSON.parse(
          message.slice(RELAY_AUTH_RESPONSE_PREFIX.length),
        );
      } catch (_) {
        try {
          ws.close(1008, "Invalid relay authentication");
        } catch (_) {}
        return;
      }

      if (attachment.authState !== "challenge-sent") {
        try {
          ws.close(1008, "Relay authentication replay");
        } catch (_) {}
        return;
      }

      const authDeviceId = Number(response.deviceId);
      const authRegistrationId = Number(response.registrationId);

      if (
        response.challenge !== attachment.challenge ||
        !Number.isInteger(authDeviceId) ||
        authDeviceId < 1 ||
        authDeviceId > 0x7fffffff ||
        !Number.isInteger(authRegistrationId) ||
        authRegistrationId < 1 ||
        authRegistrationId > 0x7fffffff ||
        typeof response.signature !== "string" ||
        !response.signature
      ) {
        console.warn("RELAY_AUTH_INVALID_RESPONSE_FIELDS");
        try {
          ws.close(1008, "Invalid relay authentication");
        } catch (_) {}

        return;
      }

      /*
       * Move to verifying state before external async I/O.
       * This prevents duplicate responses on the same socket
       * from starting parallel verification attempts.
       */
      const serverAttachment = {
        ...attachment,
        authState: "verifying",
      };

      ws.serializeAttachment(serverAttachment);

      const directoryUrl = this.env.DIRECTORY_URL;
      const sharedSecret = this.env.RELAY_SHARED_SECRET;

      if (!directoryUrl || !sharedSecret) {
        try {
          ws.close(1011, "Relay authentication unavailable");
        } catch (_) {}
        return;
      }

      try {
        const verificationResponse = await fetch(
          `${directoryUrl}/v1/internal/relay-auth`,
          {
            method: "POST",
            headers: {
              Authorization: `Bearer ${sharedSecret}`,
              "Content-Type": "application/json",
            },
            body: JSON.stringify({
              nickname: attachment.peer,
              deviceId: authDeviceId,
              registrationId: authRegistrationId,
              challenge: response.challenge,
              signature: response.signature,
            }),
          },
        );

        if (!verificationResponse.ok) {
          await verificationResponse.body?.cancel().catch(() => {});
          console.error("RELAY_AUTH_DIRECTORY_REJECTED");

          try {
            ws.close(1008, "Relay authentication failed");
          } catch (_) {}
          return;
        }

        const result = await verificationResponse.json();

        if (result?.ok !== true) {
          try {
            ws.close(1008, "Relay authentication failed");
          } catch (_) {}
          return;
        }

        /*
         * Re-check the socket-bound challenge after the external
         * Directory verification. Authentication must not be
         * finalized after the challenge has expired.
         */
        if (
          !attachment.challenge ||
          attachment.challenge !== response.challenge ||
          Number(attachment.challengeExpiresAt) < Date.now()
        ) {
          try {
            ws.close(1008, "Relay authentication expired");
          } catch (_) {}
          return;
        }

        /*
         * Final state is persisted in the WebSocket attachment
         * so it survives Durable Object hibernation.
         */
        if (this.sharded) {
          // Only a new successful Directory challenge may reopen a voluntarily
          // deleted nickname. Guard revocations stay terminal.
          const deletedAt = await this.ctx.storage.get("relay-deleted:"+attachment.peer);
          if (deletedAt && !this.closing && deletedAt < attachment.challengeExpiresAt-RELAY_AUTH_TTL_MS) {
            await this.ctx.storage.delete("relay-deleted:"+attachment.peer);
          }
          await this.checkLegacyStatus(attachment.peer);

          if (this.closing || Number(attachment.challengeExpiresAt) < Date.now() ||
              await this.ctx.storage.get("relay-revoked:" + attachment.peer)) {
            ws.close(1008,"Account revoked");
            return;
          }
        }
        ws.serializeAttachment({
          deviceId:authDeviceId, registrationId:authRegistrationId,
          presenceId: crypto.randomUUID(),
          platform: attachment.platform || "unknown",
          version: null,
          replaying: Boolean(this.sharded),
          peer: attachment.peer,
          authenticated: true,
          authState: "authenticated",
          challenge: null,
          challengeExpiresAt: null,
          authenticatedAt: Date.now(),
        });

        if (this.sharded) {
          for (const other of this.recipientSockets(attachment.peer)) {
            const prior=other.deserializeAttachment();
            if (other!==ws && prior?.authenticated &&
                (prior.deviceId!==authDeviceId || prior.registrationId!==authRegistrationId)) {
              other.serializeAttachment({...prior,authenticated:false});
              other.close(1008,"Registration changed");
            }
          }
        }
        ws.send(RELAY_AUTH_OK);
        this.recordPresence(ws);


        /*
         * Queue is flushed only after authentication succeeds.
         */
        if (this.sharded) {
          this.ctx.waitUntil(this.ensureRoutes(attachment.peer).catch(()=>console.error("ROUTE_SYNC_RETRY")));
          await this.replayLegacy(ws, attachment.peer);
          ws.serializeAttachment({...ws.deserializeAttachment(),replaying:false});
        }
        await this.flushQueue(
          ws,
          attachment.peer,
        );
      } catch (_) {
        try {
          ws.close(1011, "Relay authentication error");
        } catch (_) {}
      }

      return;
    }

    if (
      attachment.authState !== "authenticated"
    ) {
      try {
        ws.close(1008, "Invalid relay authentication state");
      } catch (_) {}
      return;
    }

    this.recordPresence(ws);

    /*
     * Sender-side receipt protocol:
     * a control text frame arms the next binary frame on this socket.
     * The marker is one-shot and is cleared before asynchronous work.
     */
    if (
      typeof message === "string" &&
      message.startsWith(RELAY_SEND_PREFIX)
    ) {
      const metadata = message.slice(RELAY_SEND_PREFIX.length).trim();
      const separator = metadata.lastIndexOf("|");
      const receiptId =
        separator < 0 ? metadata : metadata.slice(0, separator);
      const wakeKind =
        separator < 0 ? "message" : metadata.slice(separator + 1);

      if (
        attachment.pendingSendReceiptId ||
        !/^[A-Za-z0-9_-]{1,128}$/.test(receiptId) ||
        (wakeKind !== "message" && wakeKind !== "receipt")
      ) {
        try {
          ws.close(1008, "Invalid relay send receipt");
        } catch (_) {}
        return;
      }

      ws.serializeAttachment({
        ...attachment,
        pendingSendReceiptId: receiptId,
        pendingSendWakeKind: wakeKind,
      });
      return;
    }

    if (attachment.pendingSendReceiptId) {
      const receiptId = String(attachment.pendingSendReceiptId);
      const wakeKind =
        attachment.pendingSendWakeKind === "receipt" ? "receipt" : "message";

      if (
        typeof message === "string" ||
        !(message instanceof ArrayBuffer || ArrayBuffer.isView(message))
      ) {
        try {
          ws.close(1008, "Expected binary envelope after send receipt");
        } catch (_) {}
        return;
      }

      // Clear first, so this receipt ID cannot accidentally apply to
      // a later unrelated message if processing fails.
      ws.serializeAttachment({
        ...attachment,
        pendingSendReceiptId: null,
        pendingSendWakeKind: null,
      });

      try {
        await this.handleSendWithReceipt(ws, receiptId, message, { wakeKind });
      } catch (error) {
        console.error("RELAY_SEND_RECEIPT_FAILED");

        try {
          if (String(error?.message || error) === "RELAY_RECEIPT_ID_CONFLICT") {
            ws.close(1008, "Relay receipt ID conflict");
          } else {
            ws.close(1011, "Relay send receipt failed");
          }
        } catch (_) {}
      }

      return;
    }

    if (
      typeof message === "string" &&
      message.startsWith(RELAY_ACK_PREFIX)
    ) {
      const deliveryId = Number(
        message.slice(RELAY_ACK_PREFIX.length),
      );

      if (!Number.isInteger(deliveryId) || deliveryId <= 0) {
        return;
      }

      const authenticatedAttachment =
        ws.deserializeAttachment() || {};

      if (
        authenticatedAttachment.authenticated !== true ||
        authenticatedAttachment.authState !== "authenticated"
      ) {
        return;
      }

      const recipient = String(
        authenticatedAttachment.peer || "",
      )
        .trim()
        .toLowerCase();

      if (!recipient) {
        return;
      }

      if (this.sharded) {
        if (!Number.isSafeInteger(deliveryId)) return;
        if (deliveryId < WIRE_BASE) {
          await (await relayRequest(this,null,"ack",{peer:recipient,id:deliveryId})).text();
        } else {
          const localId=deliveryId-WIRE_BASE;
          const removed = this.removeQueued(localId,recipient);
          if (removed?.rowsWritten && this.env.MODERATION) {
            try {
              if (this.ctx.storage.sql.exec("DELETE FROM relay_message_metrics WHERE id=?",localId).rowsWritten)
                this.countRelayEvent("acknowledged");
            } catch (_) { /* keep transport independent */ }
          }
          const current=ws.deserializeAttachment();
          if (current.sentSignals?.includes(localId)) ws.serializeAttachment({...current,
            sentSignals:current.sentSignals.filter(id=>id!==localId)});
        }
        ws.send(RELAY_ACK_OK_PREFIX + deliveryId);
        return;
      }

      /*
       * ACK is scoped to the authenticated recipient.
       * A peer cannot delete another peer's queued envelope.
       */
      // Delete chunks only when the delivery belongs to this
      // authenticated recipient. A guessed deliveryId must not
      // allow another peer to destroy queued attachment data.
      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue_chunks
         WHERE delivery_id IN (
           SELECT id FROM relay_queue
           WHERE id = ? AND recipient = ?
         )`,
        deliveryId,
        recipient,
      );

      this.ctx.storage.sql.exec(
        `DELETE FROM relay_queue
         WHERE id = ? AND recipient = ?`,
        deliveryId,
        recipient,
      );

      ws.send(
        `${RELAY_ACK_OK_PREFIX}${deliveryId}`,
      );

      return;
    }

    if (
      typeof message === "string" &&
      message.startsWith(RELAY_UPLOAD_START_PREFIX)
    ) {
      await this.handleUploadStart(
        ws,
        message.slice(RELAY_UPLOAD_START_PREFIX.length),
        String(attachment.peer || "").trim().toLowerCase(),
      );
      return;
    }

    if (message instanceof ArrayBuffer || ArrayBuffer.isView(message)) {
      const uploadBytes = message instanceof ArrayBuffer
        ? new Uint8Array(message)
        : new Uint8Array(
            message.buffer,
            message.byteOffset,
            message.byteLength,
          );

      const magic = new TextEncoder().encode(RELAY_UPLOAD_FRAME_MAGIC);
      let isUploadFrame = uploadBytes.length >= magic.length;

      for (let i = 0; isUploadFrame && i < magic.length; i++) {
        if (uploadBytes[i] !== magic[i]) isUploadFrame = false;
      }

      if (isUploadFrame) {
        await this.handleUploadChunk(
          ws,
          uploadBytes,
          String(attachment.peer || "").trim().toLowerCase(),
        );
        return;
      }
    }

    if (
      typeof message === "string" &&
      message.startsWith(RELAY_UPLOAD_DONE_PREFIX)
    ) {
      await this.handleUploadDone(
        ws,
        message.slice(RELAY_UPLOAD_DONE_PREFIX.length),
        String(attachment.peer || "").trim().toLowerCase(),
      );
      return;
    }

    const callWakePrefix = "STELLAR_CALL_WAKE_V1:";

    if (typeof message === "string" && message.startsWith(callWakePrefix)) {
      try {
        const payload = JSON.parse(
          message.slice(callWakePrefix.length),
        );

        const recipient = String(payload.recipient || "")
          .trim()
          .toLowerCase();

        const callId = String(payload.callId || "").trim();
        const kind = String(payload.kind || "").trim().toLowerCase();
        const event = String(payload.event || "incoming").trim().toLowerCase();
        // This marker only selects the native wake UI. The signed encrypted
        // invitation is still required before the recipient can join.
        const v2 = payload.signalingVersion === CALL_WAKE_SIGNALING_VERSION;
        const chatId = !v2 && payload.chatId
          ? String(payload.chatId).trim()
          : "";

        const senderAttachment = ws.deserializeAttachment();

        if (
          senderAttachment?.authenticated !== true ||
          senderAttachment?.authState !== "authenticated"
        ) {
          return;
        }

        const sender = String(senderAttachment?.peer || "")
          .trim()
          .toLowerCase();

        if (
          !recipient ||
          !sender ||
          !/^[0-9a-f]{32}$/i.test(callId) ||
          (kind !== "voice" && kind !== "video") ||
          (event !== "incoming" && event !== "ended")
        ) {
          return;
        }

        const group = payload.group === true;
        if (
          (group && (event !== "incoming" || recipient === sender)) ||
          (group && !/^[0-9a-f]{32}$/.test(callId))
        ) {
          return;
        }

        this.countRelayEvent(event === "ended" ? "ended" : group ? "groupInvite" : kind);
        this.ctx.waitUntil(
          this.sendPushWake(recipient, {
            ...(v2 ? { signalingVersion: CALL_WAKE_SIGNALING_VERSION } : {}),
            ...(group ? { group: true, sentAt: Date.now() } : {}),
            ...(event === "ended" ? { status: "ended" } : {}),
            callId,
            from: sender,
            kind,
            ...(chatId ? { chatId } : {}),
          }).catch(() => {
            console.error("FCM_CALL_WAKE_FAILED");
          }),
        );
      } catch (_) {
        // Invalid call wake metadata is ignored.
      }

      return;
    }

    let recipient;
    let data;

    try {
      data =
        typeof message === "string"
          ? new TextEncoder().encode(message)
          : message instanceof ArrayBuffer
            ? message
            : message.buffer;

      recipient = decodeRecipientRoute(data)
        .trim()
        .toLowerCase();
    } catch (_) {
      return;
    }

    const senderAttachment = ws.deserializeAttachment();

    if (
      senderAttachment?.authenticated !== true ||
      senderAttachment?.authState !== "authenticated"
    ) {
      return;
    }

    const sender = String(senderAttachment?.peer || "")
      .trim()
      .toLowerCase();

    if (!sender) {
      return;

    }

    if (this.sharded) {
      await this.routeEnvelope(sender,recipient,new Uint8Array(data),null,"message");
      return;
    }

    // Persist every legacy envelope before attempting online delivery.
    // The queue row remains until the authenticated recipient ACKs it.
    await this.queueEnvelope(
      recipient,
      sender,
      message,
    );

    let recipientOnline = false;

    for (const peer of this.recipientSockets(recipient)) {
      if (peer === ws) {
        continue;
      }

      try {
        const attachment = peer.deserializeAttachment();

        if (
          attachment &&
          attachment.authenticated === true &&
          attachment.authState === "authenticated" &&
          String(attachment.peer || "").trim().toLowerCase() === recipient
        ) {
          recipientOnline = await this.flushQueue(peer, recipient);
          break;
        }
      } catch (_) {
        // Keep the durable queue row if the peer disconnects.
      }
    }

    // Always send a content-free wake. Android may suspend an app while
    // its authenticated relay socket still appears online. The digest is
    // stable for this exact encrypted envelope, allowing retries to update
    // one notification without exposing the delivery token.
    const wakeId = await sha256Hex(data);
    this.ctx.waitUntil(
      this.sendPushWake(recipient, null, { wakeId }).catch(() => {
        console.error("FCM_PUSH_WAKE_FAILED");
      }),
    );
  }

  async webSocketClose(ws) {
    this.recordPresence(ws, true);
    try {
      ws.close();
    } catch (_) {}
  }

  async webSocketError(ws) {
    this.recordPresence(ws, true);
    try {
      ws.close();
    } catch (_) {}
  }
}


// UTC cron runs hourly at :07. A local clock check covers both Skopje
// offsets and lets later invocations recover from a missed morning run.
const dailyQuotes = [
  "A small step today beats a perfect plan tomorrow.",
  "Patience makes the path stronger and progress last longer.",
  "Every good conversation begins with honest listening.",
  "Knowledge grows when we share it.",
  "You do not have to be the fastest; keep moving forward.",
  "A calm mind sees opportunities that haste can miss.",
  "Trust is built through small actions, every day.",
  "Start with what you have and improve it along the way.",
  "Kindness is a strength that needs no permission.",
  "Mistakes become directions when we learn from them.",
  "A good idea matters more when you put it into action.",
  "Silence can be the best beginning for a clear thought.",
  "Collaboration turns different views into shared progress.",
  "Resilience is taking one more small step.",
  "Time invested in people is never wasted.",
  "Clarity begins when you ask the right question.",
  "Every day is a chance to be a little better than yesterday.",
  "A reliable path is built one thoughtful step at a time.",
  "Courage is starting before you have a perfect plan.",
  "When we help one another, we move forward together."
];
const quoteClock = new Intl.DateTimeFormat("en-GB", {
  timeZone: "Europe/Skopje", year: "numeric", month: "2-digit", day: "2-digit",
  hour: "2-digit", minute: "2-digit", hourCycle: "h23",
});

function quoteSlot(time) {
  const parts = Object.fromEntries(quoteClock.formatToParts(time)
    .map(({ type, value }) => [type, value]));
  const localMinutes = Number(parts.hour) * 60 + Number(parts.minute);
  if (localMinutes < 487) return null;
  return {
    day: [parts.year, parts.month, parts.day].join("-"),
    due: Math.floor(time / 60000 - localMinutes + 487) * 60000,
  };
}

async function quoteIndex(day) {
  const bytes = new TextEncoder().encode("stellar-quote:" + day);
  const hash = await crypto.subtle.digest("SHA-256", bytes);
  return new DataView(hash).getUint32(0) % dailyQuotes.length;
}

// Session leases are independent so closing one device cannot log another out.
const PRESENCE_TTL = 90000;
function platformHint(agent) {
  if (/\bAndroid\b/i.test(agent)) return "android";
  if (/\bWindows NT\b/i.test(agent)) return "windows";
  if (/\b(iPhone|iPad)\b/i.test(agent)) return "ios";
  return "unknown";
}

// Check idle sockets through the inbox binding. Limit fan-out per admin refresh.
// A failed check remains unknown. The next query retries it.
async function reconcileSessions(room, now) {
  if (!room.env.RELAY || !room.env.RELAY_SHARED_SECRET || room.probing) return;
  room.probing = true;
  try {
    const sql = room.ctx.storage.sql;
    const pending = sql.exec(`SELECT nickname FROM moderator_presence WHERE closed=0 AND seen < ?
      GROUP BY nickname ORDER BY MIN(seen) LIMIT 24`, now-PRESENCE_TTL).toArray();
    for (let i=0; i<pending.length; i+=4) {
      await Promise.all(pending.slice(i,i+4).map(async ({nickname})=>{
        try {
          const sessions = await (await relayRequest(room, nickname, "presence", {peer:nickname})).json();
          if (!Array.isArray(sessions)) return;
          const stale = sql.exec("SELECT sid FROM moderator_presence WHERE nickname=? AND closed=0 AND seen < ?",
            nickname, now-PRESENCE_TTL).toArray();
          for (const {sid} of stale) {
            if (sessions.includes(sid)) sql.exec("UPDATE moderator_presence SET seen=? WHERE sid=? AND closed=0", now, sid);
            else sql.exec("UPDATE moderator_presence SET closed=1 WHERE sid=?",sid);
          }
        } catch (_) { /* last confirmed observation is preserved */ }
      }));
    }
  } finally { room.probing=false; }
}
function presenceSnapshot(sql, users, accounts, now) {
  const directory = new Map((accounts || []).map(a => [a.nickname, a]));
  const profiles = new Map();
  for (const nickname of new Set(users)) {
    const a = directory.get(nickname);
    profiles.set(nickname, {
      nickname, registeredAt: a?.registeredAt ?? null, lastSeen: null,
      status: "unknown", platforms: new Set(a?.platforms || []),
      devices: new Set(), versions: new Set(),
    });
  }
  for (const r of sql.exec("SELECT * FROM moderator_presence ORDER BY seen DESC").toArray()) {
    const p = profiles.get(r.nickname);
    const a = directory.get(r.nickname);
    if (!p || (a?.registrationId != null && r.reg !== a.registrationId) ||
        (p.registeredAt && r.started < p.registeredAt)) continue;
    const first = p.lastSeen == null;
    p.lastSeen = Math.max(p.lastSeen || 0, r.seen);
    if (r.platform !== "unknown") p.platforms.add(r.platform);
    if (r.version && !p.versions.size) p.versions.add(r.version);
    if (!r.closed && now - r.seen <= PRESENCE_TTL) {
      p.status = "online";
      p.devices.add(r.device);
    } else if (first) {
      if (r.closed) p.status = "offline";
    }
  }
  const rows = [...profiles.values()].map(p => ({
    ...p, platforms: [...p.platforms], devices: p.devices.size, versions: [...p.versions],
  }));
  const count = fn => rows.filter(fn).length;
  const day = 86400000;
  const formatter = new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/Skopje" });
  const date = t => formatter.format(t);
  const today = date(now);
  const totals = { total: rows.length, unknownPlatform: count(p => !p.platforms.length),
    newToday: count(p => p.registeredAt && date(p.registeredAt) === today),
    missingRegistration: count(p => !p.registeredAt),
    growth: Array.from({length: 7}, (_, i) => count(p => p.registeredAt &&
      Math.floor((now - p.registeredAt) / day) === 6 - i)),
  };
  for (const key of ["online", "offline", "unknown"]) totals[key] = count(p => p.status === key);
  for (const key of ["android", "windows", "ios"]) totals[key] = count(p => p.platforms.includes(key));
  for (const days of [1,7,30]) totals["active" + days] = count(p => p.lastSeen && now - p.lastSeen <= days * day);
  return { asOf: now, totals, profiles: rows };
}

const ADMIN_OPS = new Map([
  ["/v1/moderation/admin/security/connections", "GET"],
  ["/v1/moderation/admin/activity", "GET"],
  ["/v1/moderation/admin/resources", "GET"],
  ["/v1/moderation/admin/ai/review", "POST"],
]);
function adminJson(body, status=200) {
  return Response.json(body,{status,headers:{"Cache-Control":"private, no-store"}});
}

async function reviewReport(room, request) {
  let data;
  try { data=await request.json(); } catch (_) { return adminJson({error:"Invalid JSON"},400); }
  if (typeof data?.reportId !== "string" || !/^[a-f0-9-]{36}$/i.test(data.reportId))
    return adminJson({error:"Invalid report ID"},400);
  const report=room.ctx.storage.sql.exec(
    "SELECT description FROM moderation_reports WHERE report_id=?",data.reportId
  ).toArray()[0];
  if (!report) return adminJson({error:"Report not found"},404);
  if (!report.description?.trim()) return adminJson({error:"No report description"},422);
  if (!room.env.AI) return adminJson({error:"Workers AI is not configured"},503);
  if (room.reviewBusy || Date.now() < (room.reviewAfter || 0)) return adminJson({error:"Try again shortly"},429);
  room.reviewBusy=true;
  room.reviewAfter=Date.now()+3000;
  try {
    const content=report.description.slice(0,2000)
      .replace(/[^\s@]+@[^\s@]+/g,"[email]").replace(/\+?\d[\d ()-]{6,}\d/g,"[number]");
    const result=await room.env.AI.run("@cf/meta/llama-guard-3-8b",{
      messages:[{role:"user",content}],max_tokens:64,
    });
    const raw=result?.response ?? result;
    let flagged, codes=[];
    if (typeof raw === "string" && /^(unsafe|safe)\b/i.test(raw.trim())) {
      flagged=/^unsafe\b/i.test(raw.trim());
      codes=raw.match(/\bS(?:1[0-4]|[1-9])\b/g) || [];
    } else if (typeof raw?.safe === "boolean") {
      flagged=!raw.safe;
      codes=JSON.stringify(raw.categories||[]).match(/\bS(?:1[0-4]|[1-9])\b/g)||[];
    } else return adminJson({error:"No recognizable model verdict"},502);
    return adminJson({flagged,codes:[...new Set(codes)],reviewRequired:true});
  } catch (_) { return adminJson({error:"Workers AI unavailable"},503); }
  finally { room.reviewBusy=false; }
}

async function resourceSnapshot(room) {
  const env=room.env, now=Date.now();
  if (room.resourceCache?.asOf > now-300000) return room.resourceCache;
  const metrics={"Moderation SQLite (bytes)":room.ctx.storage.sql.databaseSize ?? null,
    "Relay":"Online", "AI binding":env.AI ? "Configured" : "Unavailable"};
  const errors=[];
  const token=env.CF_METRICS_TOKEN, account=env.CF_METRICS_ACCOUNT;
  const bucket="stellar-ecc-moderation-attachments";
  const vars={tag:account,start:new Date(now-86400000).toISOString(),end:new Date(now).toISOString()};
  async function read(label, fragment, extract) {
    try {
      const response=await fetch("https://api.cloudflare.com/client/v4/graphql",{
        method:"POST",redirect:"error",signal:AbortSignal.timeout(7500),
        headers:{Authorization:"Bearer "+token,"Content-Type":"application/json"},
        body:JSON.stringify({query:'query($tag:string!, $start:Time!, $end:Time!){viewer{accounts(filter:{accountTag:$tag}){rows:'+fragment+'}}}',variables:vars})
      });
      if (!response.ok) throw Error();
      const json=await response.json(), item=json.data?.viewer?.accounts?.[0]?.rows?.[0];
      if (json.errors?.length || !item) throw Error();
      for (const [key,value] of Object.entries(extract(item)))
        metrics[key]=Number.isFinite(value)?value:null;
    } catch (_) { errors.push(label+" unavailable"); }
  }
  const tasks=[];
  if (env.DIRECTORY_URL) tasks.push((async()=>{
    try {
      const r=await fetch(new URL("/health",env.DIRECTORY_URL),{signal:AbortSignal.timeout(4500)});
      metrics.Directory=r.ok && (await r.json()).ok ? "Online":"Unavailable";
    } catch (_) { metrics.Directory="Unavailable"; }
  })());
  if (token && account) {
    const range="datetime_geq:$start,datetime_lt:$end";
    for (const [label,script] of [["Relay","stellar-ecc-final"],["Directory","stellar-ecc-directory"]]) {
      tasks.push(read(label+" Worker",`workersInvocationsAdaptive(limit:1,filter:{scriptName:"${script}",${range}}){sum{requests errors} quantiles{cpuTimeP50 cpuTimeP99}}`,
        r=>({[label+" requests"]:r.sum.requests,[label+" errors"]:r.sum.errors,
          [label+" CPU p50 (µs)"]:r.quantiles.cpuTimeP50,[label+" CPU p99 (µs)"]:r.quantiles.cpuTimeP99})));
    }
    const filter=`filter:{bucketName:"${bucket}",${range}}`;
    tasks.push(read("R2 objects",`r2StorageAdaptiveGroups(limit:1,${filter},orderBy:[datetime_DESC]){max{objectCount payloadSize metadataSize} dimensions{datetime}}`,
      r=>({"R2 objects":r.max.objectCount,"R2 data (bytes)":r.max.payloadSize,"R2 metadata (bytes)":r.max.metadataSize})));
    tasks.push(read("R2 operations",`r2OperationsAdaptiveGroups(limit:1,${filter}){sum{requests}}`,r=>({"R2 operations":r.sum.requests})));
    tasks.push(read("R2 traffic",`r2BandwidthUsageAdaptiveGroups(limit:1,${filter}){sum{bytesUpload bytesDownload}}`,
      r=>({"R2 upload (bytes)":r.sum.bytesUpload,"R2 download (bytes)":r.sum.bytesDownload})));
    for (const [key,label] of [["RELAY","Inbox"],["MODERATION","Moderator"],["DIRECTORY","Directory"]]) {
      const id=env["CF_"+key+"_NAMESPACE"];
      if (!/^[a-f0-9]{32}$/i.test(id||"")) {errors.push(label+" namespace not configured");continue;}
      const f=`limit:1,filter:{namespaceId:"${id}",${range}}`;
      tasks.push(read(label+" DO",`durableObjectsInvocationsAdaptiveGroups(${f}){sum{requests responseBodySize}}`,
        r=>({[label+" DO requests"]:r.sum.requests,[label+" DO response bytes"]:r.sum.responseBodySize})));
      tasks.push(read(label+" storage",`durableObjectsStorageGroups(${f}){max{storedBytes}}`,
        r=>({[label+" DO peak storage (bytes)"]:r.max.storedBytes})));
    }
  } else errors.push("Cloudflare Analytics read access is not configured");
  await Promise.all(tasks);
  if (metrics["R2 objects"] == null && env.MODERATION_ATTACHMENTS?.list) {
    try {
      const page=await env.MODERATION_ATTACHMENTS.list({limit:1000});
      const suffix=page.truncated?" (first 1000)":"";
      metrics["R2 objects"+suffix]=page.objects.length;
      metrics["R2 data bytes"+suffix]=page.objects.reduce((n,obj)=>n+obj.size,0);
    } catch (_) {errors.push("R2 inventory unavailable");}
  }
  return room.resourceCache={asOf:now,metrics,errors};
}

async function adminOps(room,request,url) {
  if (!(await room.authenticateModerationAdminSession(request))) return adminJson({error:"Unauthorized"},401);
  if (request.method !== ADMIN_OPS.get(url.pathname)) return adminJson({error:"Invalid method"},405);
  if (url.pathname.endsWith("/ai/review")) return reviewReport(room,request);
  if (url.pathname.endsWith("/resources")) {
    room.resourceRequest ??= resourceSnapshot(room).finally(()=>{room.resourceRequest=null;});
    return adminJson(await room.resourceRequest);
  }
  const security=url.pathname.endsWith("/connections");
  const before=Number(url.searchParams.get("before")||Number.MAX_SAFE_INTEGER);
  if (!Number.isSafeInteger(before) || before<1) return adminJson({error:"Invalid cursor"},400);
  const events=room.ctx.storage.sql.exec(`SELECT rowid AS id,at,actor,action,status FROM admin_events
    WHERE rowid < ? AND at >= ? ${security?"AND security=1":""} ORDER BY rowid DESC LIMIT 101`,
    before,Date.now()-30*86400000).toArray();
  return adminJson({events:events.slice(0,100),next:events.length>100?events[99].id:null});
}

export class ModerationRoom {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;

    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS relay_counts (
      minute INTEGER, kind TEXT, total INTEGER, PRIMARY KEY(minute,kind)
    )`);
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS admin_events (
      at INTEGER, action TEXT, actor TEXT, status INTEGER, security INTEGER
    )`);
    this.ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS moderator_presence (
      sid TEXT PRIMARY KEY, nickname TEXT NOT NULL, reg INTEGER, device INTEGER,
      platform TEXT, version TEXT, started INTEGER, seen INTEGER, closed INTEGER
    )`);
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS moderation_reports (
        report_id TEXT PRIMARY KEY,
        reporter TEXT NOT NULL,
        target TEXT NOT NULL,
        reason TEXT NOT NULL,
        description TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    `);

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS moderation_messages (
        message_id TEXT PRIMARY KEY,
        sender TEXT NOT NULL,
        recipient TEXT NOT NULL,
        chat_id TEXT,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        content_type TEXT NOT NULL,
        plaintext TEXT NOT NULL,
        attachment_mime_type TEXT
      )
    `);

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS moderation_groups (
        group_id TEXT PRIMARY KEY,
        group_name TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    `);

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS moderation_broadcasts (
        broadcast_id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        message TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        created_by TEXT NOT NULL,
        attachment_mime_type TEXT,
        attachment_size INTEGER
      )
    `);

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS moderation_wanted_users (
        nickname TEXT PRIMARY KEY,
        updated_at INTEGER NOT NULL
      )
    `);

    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS stellar_stories (
        story_id TEXT PRIMARY KEY,
        owner TEXT NOT NULL,
        media_type TEXT NOT NULL,
        video_extension TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        media_size INTEGER NOT NULL,
        media_uploaded INTEGER NOT NULL DEFAULT 0,
        owner_recovery_envelope TEXT
      )
    `);
    try {
      this.ctx.storage.sql.exec(
        `ALTER TABLE stellar_stories ADD COLUMN owner_recovery_envelope TEXT`,
      );
    } catch (error) {
      if (!String(error).toLowerCase().includes("duplicate column")) throw error;
    }
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS stellar_story_audience (
        story_id TEXT NOT NULL,
        nickname TEXT NOT NULL,
        wrapped_key TEXT NOT NULL,
        PRIMARY KEY (story_id, nickname),
        FOREIGN KEY (story_id) REFERENCES stellar_stories(story_id)
          ON DELETE CASCADE
      )
    `);
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS stellar_story_reactions (
        story_id TEXT NOT NULL,
        nickname TEXT NOT NULL,
        emoji TEXT NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (story_id, nickname),
        FOREIGN KEY (story_id) REFERENCES stellar_stories(story_id)
          ON DELETE CASCADE
      )
    `);

    try {
      this.ctx.storage.sql.exec(
        `ALTER TABLE moderation_messages
         ADD COLUMN attachment_mime_type TEXT`,
      );
    } catch (error) {
      if (!String(error).toLowerCase().includes("duplicate column")) {
        throw error;
      }
    }
  }

  async authenticateModerationSession(request) {
    const authorization =
      request.headers.get("Authorization") || "";

    const prefix = "Bearer ";

    if (!authorization.startsWith(prefix)) {
      return null;
    }

    const token = authorization.slice(prefix.length);

    if (!token) {
      return null;
    }

    const sessionKey =
      `moderation-session:${token}`;

    const session =
      await this.ctx.storage.get(sessionKey);

    if (!session) {
      return null;
    }

    if (
      typeof session.expiresAt !== "number" ||
      session.expiresAt <= Date.now()
    ) {
      await this.ctx.storage.delete(sessionKey);
      return null;
    }

    if (
      typeof session.nickname !== "string" ||
      typeof session.deviceId !== "number" ||
      typeof session.registrationId !== "number"
    ) {
      return null;
    }

    return session;
  }

  async authenticateModerationAdminSession(request) {
    const authorization =
      request.headers.get("Authorization") || "";

    const prefix = "Bearer ";

    if (!authorization.startsWith(prefix)) {
      return null;
    }

    const token = authorization.slice(prefix.length);

    if (!token) {
      return null;
    }

    const sessionKey =
      `moderation-admin-session:${token}`;

    const session =
      await this.ctx.storage.get(sessionKey);

    if (!session) {
      return null;
    }

    if (
      typeof session.expiresAt !== "number" ||
      session.expiresAt <= Date.now()
    ) {
      await this.ctx.storage.delete(sessionKey);
      return null;
    }

    if (session.role !== "admin") {
      return null;
    }

    return session;
  }

  async registerGroup(request) {
    const session = await this.authenticateModerationSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    let body;
    try {
      body = await request.json();
    } catch (_) {
      return Response.json({ error: "Invalid JSON" }, { status: 400 });
    }

    if (!body || typeof body !== "object" || Array.isArray(body)) {
      return Response.json(
        { error: "Request body must be a JSON object" },
        { status: 400 },
      );
    }

    const groupId =
      typeof body.groupId === "string" ? body.groupId.trim() : "";
    const groupName =
      typeof body.groupName === "string" ? body.groupName.trim() : "";
    const creator = session.nickname;

    // New group IDs must match the UUID v4 format used by the app.
    // Older, already-stored groups remain discoverable through message history.
    if (
      typeof groupId !== "string" ||
      !/^group_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(groupId)
    ) {
      return Response.json({ error: "Invalid groupId" }, { status: 400 });
    }

    if (!groupName || groupName.length > 160) {
      return Response.json({ error: "Invalid groupName" }, { status: 400 });
    }

    const now = Date.now();

    this.ctx.storage.sql.exec(
      `INSERT OR IGNORE INTO moderation_groups
       (group_id, group_name, created_by, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?)`,
      groupId,
      groupName,
      creator,
      now,
      now,
    );

    const existing = this.ctx.storage.sql.exec(
      `SELECT group_id, group_name, created_by, created_at, updated_at
         FROM moderation_groups
        WHERE group_id = ?`,
      groupId,
    ).one();

    if (!existing) {
      return Response.json({ error: "Group registration failed" }, { status: 500 });
    }

    // Only the originally registered creator can rename this group.
    if (
      String(existing.created_by).toLowerCase() !== creator.toLowerCase()
    ) {
      return Response.json(
        { error: "Group is already registered to another creator" },
        { status: 409 },
      );
    }

    if (existing.group_name !== groupName) {
      this.ctx.storage.sql.exec(
        `UPDATE moderation_groups
            SET group_name = ?, updated_at = ?
          WHERE group_id = ? AND lower(created_by) = lower(?)`,
        groupName,
        now,
        groupId,
        creator,
      );
    }

    const group = this.ctx.storage.sql.exec(
      `SELECT group_id, group_name, created_by, created_at, updated_at
         FROM moderation_groups
        WHERE group_id = ?`,
      groupId,
    ).one();

    return Response.json({ ok: true, group }, { status: 200 });
  }

  async listAdminGroups(request) {
    const session = await this.authenticateModerationAdminSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    const url = new URL(request.url);
    const rawLimit = url.searchParams.get("limit");
    const rawOffset = url.searchParams.get("offset");
    const limit = rawLimit == null ? 50 : Number(rawLimit);
    const offset = rawOffset == null ? 0 : Number(rawOffset);
    const query = (url.searchParams.get("q") || "")
      .trim()
      .toLowerCase()
      .slice(0, 120);

    if (
      !Number.isSafeInteger(limit) || limit < 1 || limit > 100 ||
      !Number.isSafeInteger(offset) || offset < 0
    ) {
      return Response.json(
        { error: "Invalid pagination parameters" },
        { status: 400 },
      );
    }

    const registered = this.ctx.storage.sql.exec(
      `SELECT group_id, group_name, created_by, created_at, updated_at
         FROM moderation_groups
        ORDER BY updated_at DESC`,
    ).toArray();

    const now = Date.now();
    const discovered = this.ctx.storage.sql.exec(
      `SELECT DISTINCT substr(recipient, 7) AS group_id
         FROM moderation_messages
        WHERE expires_at > ?
          AND recipient LIKE 'group:%'
          AND length(substr(recipient, 7)) > 0
        ORDER BY group_id
        LIMIT 500`,
      now,
    ).toArray();


    const groupsById = new Map();
    for (const group of registered) {
      groupsById.set(group.group_id, {
        ...group,
        registered: true,
      });
    }

    for (const row of discovered) {
      if (!groupsById.has(row.group_id)) {
        groupsById.set(row.group_id, {
          group_id: row.group_id,
          group_name: row.group_id,
          created_by: "Unknown creator",
          created_at: null,
          updated_at: null,
          registered: false,
        });
      }
    }

    let groups = Array.from(groupsById.values());

    if (query) {
      groups = groups.filter((group) =>
        [group.group_id, group.group_name, group.created_by]
          .some((value) =>
            String(value || "").toLowerCase().includes(query)
          )
      );
    }

    for (const group of groups) {
      const stats = this.ctx.storage.sql.exec(
        `SELECT COUNT(*) AS message_count,
                MAX(created_at) AS last_message_at
           FROM moderation_messages
          WHERE expires_at > ?
            AND (chat_id = ? OR recipient = ?)`,
        now,
        group.group_id,
        `group:${group.group_id}`,
      ).one();

      group.message_count = Number(stats?.message_count || 0);
      group.last_message_at = stats?.last_message_at ?? null;
    }

    groups.sort((a, b) =>
      Number(b.last_message_at || b.updated_at || 0) -
      Number(a.last_message_at || a.updated_at || 0)
    );

    return Response.json({
      groups: groups.slice(offset, offset + limit),
      total: groups.length,
    });
  }

  async listAdminGroupMessages(request, groupId) {
    const session = await this.authenticateModerationAdminSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    if (
      typeof groupId !== "string" ||
      groupId.length === 0 ||
      groupId.length > 256
    ) {
      return Response.json({ error: "Invalid groupId" }, { status: 400 });
    }

    const url = new URL(request.url);
    const rawLimit = url.searchParams.get("limit");
    const rawOffset = url.searchParams.get("offset");
    const limit = rawLimit == null ? 100 : Number(rawLimit);
    const offset = rawOffset == null ? 0 : Number(rawOffset);

    if (
      !Number.isSafeInteger(limit) || limit < 1 || limit > 100 ||
      !Number.isSafeInteger(offset) || offset < 0
    ) {
      return Response.json(
        { error: "Invalid pagination parameters" },
        { status: 400 },
      );
    }

    return Response.json({ groupId, messages: [] });
  }

  async createBroadcast(request) {
    const session =
      await this.authenticateModerationAdminSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    let body;
    try {
      body = await request.json();
    } catch (_) {
      return Response.json({ error: "Invalid JSON" }, { status: 400 });
    }

    if (!body || typeof body !== "object" || Array.isArray(body)) {
      return Response.json(
        { error: "Request body must be a JSON object" },
        { status: 400 },
      );
    }

    if (
      typeof body.title !== "string" ||
      !body.title.trim() ||
      body.title.trim().length > 160
    ) {
      return Response.json({ error: "Invalid title" }, { status: 400 });
    }

    if (
      typeof body.message !== "string" ||
      !body.message.trim()
    ) {
      return Response.json({ error: "Invalid message" }, { status: 400 });
    }

    if (new TextEncoder().encode(body.message).byteLength > 256 * 1024) {
      return Response.json({ error: "Message too large" }, { status: 413 });
    }

    let mime = null;
    if (body.attachmentMimeType != null) {
      if (
        typeof body.attachmentMimeType !== "string" ||
        !body.attachmentMimeType.trim() ||
        body.attachmentMimeType.length > 128
      ) {
        return Response.json(
          { error: "Invalid attachment MIME type" },
          { status: 400 },
        );
      }
      mime = body.attachmentMimeType;
    }

    const createdBy =
      typeof session.username === "string" &&
      session.username.length > 0 &&
      session.username.length <= 128
        ? session.username
        : "admin";

    return this.storeBroadcast(body, mime, createdBy, Date.now());
  }

  publishDailyQuote(slot, index, now) {
    const { sql } = this.ctx.storage;
    const prefix = "Quote of the Day | ";
    const title = prefix + slot.day;
    const messageFor = (i) => "“" + dailyQuotes[i] + "”\n\n— Stellar" +
      "\n\nDownload the latest Android version with updates and bug fixes:\n" +
      "https://www.stellarecc.com/#download";

    // Keep the daily marker after the broadcast expires or is replaced.
    return this.ctx.storage.transactionSync(() => {
      sql.exec(`CREATE TABLE IF NOT EXISTS daily_quote_state (
        id INTEGER PRIMARY KEY CHECK (id = 1), day TEXT NOT NULL, last_index INTEGER
      )`);
      const last = sql.exec("SELECT day, last_index FROM daily_quote_state WHERE id = 1").toArray()[0];
      if (last && last.day >= slot.day) return "already-processed";
      const latest = sql.exec(
        "SELECT title, message, created_at FROM moderation_broadcasts ORDER BY created_at DESC LIMIT 1",
      ).toArray()[0];
      const mark = (value) => sql.exec(
        "INSERT OR REPLACE INTO daily_quote_state (id, day, last_index) VALUES (1, ?, ?)",
        slot.day, value,
      );
      if (latest && (latest.title === title || latest.created_at >= slot.due)) {
        mark(last?.last_index ?? null);
        return "existing-broadcast";
      }
      if (last?.last_index === index ||
          (latest?.title.startsWith(prefix) && latest.message === messageFor(index))) {
        index = (index + 1) % dailyQuotes.length;
      }
      this.storeBroadcast({ title, message: messageFor(index) }, null, "Stellar", now);
      mark(index);
      return "published";
    });
  }

  storeBroadcast(body, mime, createdBy, createdAt) {
    const id = crypto.randomUUID();
    const previousBroadcasts = this.ctx.storage.sql.exec(
      `SELECT broadcast_id FROM moderation_broadcasts`,
    ).toArray();

    this.ctx.storage.sql.exec(
      `INSERT INTO moderation_broadcasts
       (broadcast_id, title, message, created_at, created_by,
        attachment_mime_type, attachment_size)
       VALUES (?, ?, ?, ?, ?, ?, NULL)`,
      id,
      body.title.trim(),
      body.message,
      createdAt,
      createdBy,
      mime,
    );

    // Keep only the newest broadcast.
    this.ctx.storage.sql.exec(
      `DELETE FROM moderation_broadcasts WHERE broadcast_id != ?`,
      id,
    );

    // Remove attachments belonging to replaced broadcasts.
    this.ctx.waitUntil(
      Promise.all(
        previousBroadcasts
          .filter((item) => item.broadcast_id !== id)
          .map((item) =>
            this.env.MODERATION_ATTACHMENTS.delete(
              `broadcasts/${item.broadcast_id}/attachment`,
            ).catch(() => {}),
          ),
      ),
    );

    return Response.json(
      {
        ok: true,
        broadcast: {
          broadcast_id: id,
          title: body.title.trim(),
          message: body.message,
          created_at: createdAt,
          created_by: createdBy,
          attachment_mime_type: mime,
          attachment_size: null,
        },
      },
      { status: 201 },
    );
  }

  async listBroadcasts(request, adminOnly = false) {
    const session = adminOnly
      ? await this.authenticateModerationAdminSession(request)
      : await this.authenticateModerationSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    const url = new URL(request.url);
    const rawLimit = url.searchParams.get("limit");
    const rawOffset = url.searchParams.get("offset");
    const limit = rawLimit == null ? 50 : Number(rawLimit);
    const offset = rawOffset == null ? 0 : Number(rawOffset);

    if (
      !Number.isSafeInteger(limit) ||
      limit < 1 ||
      limit > 100 ||
      !Number.isSafeInteger(offset) ||
      offset < 0
    ) {
      return Response.json(
        { error: "Invalid pagination parameters" },
        { status: 400 },
      );
    }

    const expirationTime = Date.now() - 24 * 60 * 60 * 1000;

    const expiredBroadcasts = this.ctx.storage.sql.exec(
      `SELECT broadcast_id FROM moderation_broadcasts
        WHERE created_at <= ?`,
      expirationTime,
    ).toArray();

    this.ctx.storage.sql.exec(
      `DELETE FROM moderation_broadcasts WHERE created_at <= ?`,
      expirationTime,
    );

    // Remove expired broadcast attachments from R2.
    this.ctx.waitUntil(
      Promise.all(
        expiredBroadcasts.map((item) =>
          this.env.MODERATION_ATTACHMENTS.delete(
            `broadcasts/${item.broadcast_id}/attachment`,
          ).catch(() => {}),
        ),
      ),
    );

    const broadcasts = this.ctx.storage.sql.exec(
      `SELECT broadcast_id, title, message, created_at, created_by,
              attachment_mime_type, attachment_size
         FROM moderation_broadcasts
        WHERE created_at > ?
        ORDER BY created_at DESC
        LIMIT ? OFFSET ?`,
      expirationTime,
      limit,
      offset,
    ).toArray();

    return Response.json({ broadcasts });
  }

  async uploadBroadcastAttachment(request, broadcastId) {
    const session =
      await this.authenticateModerationAdminSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    if (
      typeof broadcastId !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(broadcastId)
    ) {
      return Response.json({ error: "Invalid broadcast ID" }, { status: 400 });
    }

    const row = this.ctx.storage.sql.exec(
      `SELECT broadcast_id, attachment_mime_type
         FROM moderation_broadcasts
        WHERE broadcast_id = ? AND created_at > ?`,
      broadcastId,
      Date.now() - 24 * 60 * 60 * 1000,
    ).one();

    if (!row) {
      return Response.json({ error: "Broadcast not found" }, { status: 404 });
    }

    if (
      typeof row.attachment_mime_type !== "string" ||
      !row.attachment_mime_type
    ) {
      return Response.json(
        { error: "Broadcast does not declare an attachment MIME type" },
        { status: 400 },
      );
    }

    const contentType = request.headers.get("Content-Type");
    if (contentType !== row.attachment_mime_type) {
      return Response.json(
        { error: "Attachment MIME type does not match metadata" },
        { status: 400 },
      );
    }

    const rawLength = request.headers.get("Content-Length");
    if (rawLength != null) {
      const declaredLength = Number(rawLength);
      if (
        !Number.isSafeInteger(declaredLength) ||
        declaredLength < 0 ||
        declaredLength > 8 * 1024 * 1024
      ) {
        return Response.json({ error: "Invalid attachment size" }, {
          status: declaredLength > 8 * 1024 * 1024 ? 413 : 400,
        });
      }
    }

    // Read the body incrementally so a missing Content-Length cannot
    // bypass the attachment limit before the complete body is buffered.
    const maxAttachmentBytes = 8 * 1024 * 1024;
    const reader = request.body?.getReader();

    if (!reader) {
      return Response.json({ error: "Empty attachment" }, { status: 400 });
    }

    const chunks = [];
    let totalBytes = 0;
    let tooLarge = false;

    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;

        totalBytes += value.byteLength;
        if (totalBytes > maxAttachmentBytes) {
          tooLarge = true;
          try {
            await reader.cancel();
          } catch (_) {
            // The request may already have closed.
          }
          break;
        }

        chunks.push(value);
      }
    } catch (_) {
      return Response.json(
        { error: "Unable to read attachment" },
        { status: 400 },
      );
    } finally {
      try {
        reader.releaseLock();
      } catch (_) {
        // The reader may already have released its lock.
      }
    }

    if (tooLarge) {
      return Response.json(
        { error: "Attachment too large" },

        { status: 413 },
      );
    }

    if (totalBytes === 0) {
      return Response.json({ error: "Empty attachment" }, { status: 400 });
    }

    const bytes = new Uint8Array(totalBytes);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }

    const key = `broadcasts/${broadcastId}/attachment`;
    await this.env.MODERATION_ATTACHMENTS.put(key, bytes, {
      httpMetadata: { contentType },
    });

    this.ctx.storage.sql.exec(
      `UPDATE moderation_broadcasts SET attachment_size = ?
        WHERE broadcast_id = ?`,
      bytes.byteLength,
      broadcastId,
    );

    return Response.json(
      { ok: true, stored: true, size: bytes.byteLength },
      { status: 201 },
    );
  }

  async getBroadcastAttachment(request, broadcastId) {
    const session = await this.authenticateModerationSession(request);

    if (!session) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }

    if (
      typeof broadcastId !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(broadcastId)
    ) {
      return Response.json({ error: "Invalid broadcast ID" }, { status: 400 });
    }

    const row = this.ctx.storage.sql.exec(
      `SELECT broadcast_id, attachment_mime_type, attachment_size
         FROM moderation_broadcasts
        WHERE broadcast_id = ? AND created_at > ?`,
      broadcastId,
      Date.now() - 24 * 60 * 60 * 1000,
    ).one();

    if (!row) {
      return Response.json({ error: "Broadcast not found" }, { status: 404 });
    }

    if (
      typeof row.attachment_mime_type !== "string" ||
      !row.attachment_mime_type
    ) {
      return Response.json({ error: "Attachment not found" }, { status: 404 });
    }

    const object = await this.env.MODERATION_ATTACHMENTS.get(
      `broadcasts/${broadcastId}/attachment`,
    );

    if (!object) {
      return Response.json({ error: "Attachment not found" }, { status: 404 });
    }

    return new Response(object.body, {
      status: 200,
      headers: {
        "Content-Type": row.attachment_mime_type,
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
      },
    });
  }

  async createStory(request) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });

    let body;
    try { body = await readJsonWithLimit(request, 512 * 1024); } catch (error) {
      return Response.json(
        { error: error?.message === "BODY_TOO_LARGE" ? "Story metadata is too large" : "Invalid JSON" },
        { status: error?.message === "BODY_TOO_LARGE" ? 413 : 400 },
      );
    }
    const storyId = typeof body?.storyId === "string" ? body.storyId : "";
    const mediaType = body?.mediaType;
    const durationMs = body?.durationMs;
    const videoExtension = body?.videoExtension;
    const mediaSize = body?.mediaSize;
    const audience = body?.audience;
    const ownerRecoveryEnvelope = body?.ownerRecoveryEnvelope ?? null;
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(storyId) ||
        !["image", "video"].includes(mediaType) ||
        !Number.isSafeInteger(durationMs) || durationMs < 0 ||
        (mediaType === "image" && durationMs !== 0) ||
        (mediaType === "video" && (durationMs < 1 || durationMs > 15000)) ||
        (mediaType === "image" && videoExtension !== "") ||
        (mediaType === "video" && !["mp4", "mov", "m4v", "3gp", "webm"].includes(videoExtension)) ||
        !Number.isSafeInteger(mediaSize) || mediaSize < 1 || mediaSize > 25 * 1024 * 1024 ||
        !Array.isArray(audience) || audience.length < 1 || audience.length > 100) {
      return Response.json({ error: "Invalid story metadata" }, { status: 400 });
    }
    if (ownerRecoveryEnvelope != null) {
      if (!isValidStoryRecoveryEnvelope(ownerRecoveryEnvelope)) {
        return Response.json({ error: "Invalid owner recovery envelope" }, { status: 400 });
      }
    }
    const owner = String(session.nickname || "").trim().toLowerCase();
    if (!/^[a-z0-9_.-]{1,64}$/.test(owner)) {
      return Response.json({ error: "Invalid session nickname" }, { status: 400 });
    }
    const normalizedAudience = new Map();
    for (const item of audience) {
      const nickname = typeof item?.nickname === "string"
        ? item.nickname.trim().toLowerCase() : "";
      const wrappedKey = typeof item?.wrappedKey === "string"
        ? item.wrappedKey : "";
      if (!/^[a-z0-9_.-]{1,64}$/.test(nickname) || nickname === owner ||
          wrappedKey.length < 24 || wrappedKey.length > 4096 ||
          normalizedAudience.has(nickname)) {
        return Response.json({ error: "Invalid story audience" }, { status: 400 });
      }
      let keyEnvelope;
      try { keyEnvelope = JSON.parse(wrappedKey); } catch (_) {
        return Response.json({ error: "Invalid story key envelope" }, { status: 400 });
      }
      if (![2, 3].includes(keyEnvelope?.type) ||
          typeof keyEnvelope?.ciphertext !== "string" ||
          !/^[A-Za-z0-9+/]+={0,2}$/.test(keyEnvelope.ciphertext)) {
        return Response.json({ error: "Invalid story key envelope" }, { status: 400 });
      }
      normalizedAudience.set(nickname, wrappedKey);
    }
    const now = Date.now();
    const activeCount = this.ctx.storage.sql.exec(
      `SELECT COUNT(*) AS count FROM stellar_stories WHERE owner = ? AND expires_at > ?`,
      owner, now,
    ).one()?.count ?? 0;
    if (Number(activeCount) >= 20) {
      return Response.json({ error: "Only 20 active Stories are allowed" }, { status: 429 });
    }
    this.ctx.storage.sql.exec(
      `INSERT INTO stellar_stories
       (story_id, owner, media_type, video_extension, duration_ms, created_at, expires_at, media_size,
        owner_recovery_envelope)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      storyId, owner, mediaType, videoExtension, durationMs, now, now + 24 * 60 * 60 * 1000,
      mediaSize, ownerRecoveryEnvelope,
    );
    for (const [nickname, wrappedKey] of normalizedAudience) {
      this.ctx.storage.sql.exec(
        `INSERT INTO stellar_story_audience (story_id, nickname, wrapped_key)
         VALUES (?, ?, ?)`, storyId, nickname, wrappedKey,
      );
    }
    await this.scheduleNextAlarm();
    return Response.json({ ok: true, storyId, createdAt: now, expiresAt: now + 86400000 }, { status: 201 });
  }

  async updateStoryRecoveryEnvelope(request, storyId) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const owner = String(session.nickname || "").trim().toLowerCase();
    let body;
    try { body = await readJsonWithLimit(request, 8192); } catch (error) {
      return Response.json(
        { error: error?.message === "BODY_TOO_LARGE" ? "Recovery envelope is too large" : "Invalid JSON" },
        { status: error?.message === "BODY_TOO_LARGE" ? 413 : 400 },
      );
    }
    if (!isValidStoryRecoveryEnvelope(body?.ownerRecoveryEnvelope)) {
      return Response.json({ error: "Invalid owner recovery envelope" }, { status: 400 });
    }
    const result = this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_stories
        WHERE story_id = ? AND owner = ? AND expires_at > ? AND media_uploaded = 1`,
      storyId, owner, Date.now(),
    ).one();
    if (!result) return Response.json({ error: "Story not found" }, { status: 404 });
    this.ctx.storage.sql.exec(
      `UPDATE stellar_stories SET owner_recovery_envelope = ? WHERE story_id = ? AND owner = ?`,
      body.ownerRecoveryEnvelope, storyId, owner,
    );
    return Response.json({ ok: true });
  }

  async uploadStoryMedia(request, storyId) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const owner = String(session.nickname || "").trim().toLowerCase();
    const row = this.ctx.storage.sql.exec(
      `SELECT media_size FROM stellar_stories WHERE story_id = ? AND owner = ? AND expires_at > ?`,
      storyId, owner, Date.now(),
    ).one();
    if (!row) return Response.json({ error: "Story not found" }, { status: 404 });
    const contentLength = request.headers.get("Content-Length");
    const length = contentLength == null ? null : Number(contentLength);
    if (length != null && (!Number.isSafeInteger(length) || length !== row.media_size)) {
      return Response.json({ error: "Story media size mismatch" }, { status: 400 });
    }
    if (!request.body) return Response.json({ error: "Story media is required" }, { status: 400 });
    const reader = request.body.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > 25 * 1024 * 1024 || total > row.media_size) {
          await reader.cancel();
          return Response.json({ error: "Story media is too large" }, { status: 413 });
        }
        chunks.push(value);
      }
    } catch (_) {
      return Response.json({ error: "Unable to read Story media" }, { status: 400 });
    } finally {
      try { reader.releaseLock(); } catch (_) {}
    }
    if (total !== row.media_size) {
      return Response.json({ error: "Story media size mismatch" }, { status: 400 });
    }
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
    await this.env.MODERATION_ATTACHMENTS.put(`stories/${storyId}/media`, bytes, {
      httpMetadata: { contentType: "application/octet-stream" },
    });
    this.ctx.storage.sql.exec(
      `UPDATE stellar_stories SET media_uploaded = 1 WHERE story_id = ? AND owner = ?`,
      storyId, owner,
    );
    return Response.json({ ok: true }, { status: 201 });
  }

  async listStories(request) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const nickname = String(session.nickname || "").trim().toLowerCase();
    const rows = this.ctx.storage.sql.exec(
      `SELECT s.story_id, s.owner, s.media_type, s.video_extension, s.duration_ms, s.created_at,
              s.expires_at, s.media_size, s.owner_recovery_envelope, a.wrapped_key
         FROM stellar_stories s
         LEFT JOIN stellar_story_audience a
           ON a.story_id = s.story_id AND a.nickname = ?
        WHERE s.expires_at > ? AND s.media_uploaded = 1
          AND (s.owner = ? OR a.nickname = ?)
        ORDER BY s.created_at DESC LIMIT 1000`,
      nickname, Date.now(), nickname, nickname,
    ).toArray();
    const stories = rows.map((row) => {
      const item = { ...row };
      if (item.owner === nickname) {
        item.reaction_counts = this.ctx.storage.sql.exec(
          `SELECT emoji, COUNT(*) AS count FROM stellar_story_reactions
            WHERE story_id = ? GROUP BY emoji`, item.story_id,
        ).toArray();
      } else {
        item.reaction_counts = [];
        delete item.owner_recovery_envelope;
      }
      return item;
    });
    return Response.json({ stories }, { headers: { "Cache-Control": "no-store" } });
  }

  async getStoryMedia(request, storyId) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const nickname = String(session.nickname || "").trim().toLowerCase();
    const row = this.ctx.storage.sql.exec(
      `SELECT owner FROM stellar_stories WHERE story_id = ? AND expires_at > ? AND media_uploaded = 1`,
      storyId, Date.now(),
    ).one();
    if (!row) return Response.json({ error: "Story not found" }, { status: 404 });
    const allowed = row.owner === nickname || this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_story_audience WHERE story_id = ? AND nickname = ?`,
      storyId, nickname,
    ).one();
    if (!allowed) return Response.json({ error: "Forbidden" }, { status: 403 });
    const object = await this.env.MODERATION_ATTACHMENTS.get(`stories/${storyId}/media`);
    if (!object) return Response.json({ error: "Story media not found" }, { status: 404 });
    return new Response(object.body, { headers: {
      "Content-Type": "application/octet-stream", "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    } });
  }

  async reactToStory(request, storyId) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const nickname = String(session.nickname || "").trim().toLowerCase();
    const story = this.ctx.storage.sql.exec(
      `SELECT owner FROM stellar_stories WHERE story_id = ? AND expires_at > ? AND media_uploaded = 1`,
      storyId, Date.now(),
    ).one();
    if (!story) return Response.json({ error: "Story not found" }, { status: 404 });
    const allowed = story.owner === nickname || this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_story_audience WHERE story_id = ? AND nickname = ?`,
      storyId, nickname,
    ).one();
    if (!allowed) return Response.json({ error: "Forbidden" }, { status: 403 });
    let body;
    try { body = await readJsonWithLimit(request, 1024); } catch (error) {
      return Response.json(
        { error: error?.message === "BODY_TOO_LARGE" ? "Reaction body is too large" : "Invalid JSON" },
        { status: error?.message === "BODY_TOO_LARGE" ? 413 : 400 },
      );
    }
    const emoji = body?.emoji;
    const reactions = new Set(["❤️", "😂", "😮", "😢", "👏", "🔥"]);
    if (typeof emoji !== "string" || !reactions.has(emoji)) {
      return Response.json({ error: "Unsupported reaction" }, { status: 400 });
    }
    if (story.owner === nickname) return Response.json({ error: "Cannot react to own story" }, { status: 400 });
    this.ctx.storage.sql.exec(
      `INSERT INTO stellar_story_reactions (story_id, nickname, emoji, updated_at)
       VALUES (?, ?, ?, ?) ON CONFLICT(story_id, nickname)
       DO UPDATE SET emoji = excluded.emoji, updated_at = excluded.updated_at`,
      storyId, nickname, emoji, Date.now(),
    );
    return Response.json({ ok: true });
  }

  async deleteStory(request, storyId) {
    const session = await this.authenticateModerationSession(request);
    if (!session) return Response.json({ error: "Unauthorized" }, { status: 401 });
    const owner = String(session.nickname || "").trim().toLowerCase();
    const result = this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_stories WHERE story_id = ? AND owner = ?`, storyId, owner,
    ).one();
    if (!result) return Response.json({ error: "Story not found" }, { status: 404 });
    this.ctx.storage.sql.exec(`DELETE FROM stellar_story_audience WHERE story_id = ?`, storyId);
    this.ctx.storage.sql.exec(`DELETE FROM stellar_story_reactions WHERE story_id = ?`, storyId);
    this.ctx.storage.sql.exec(`DELETE FROM stellar_stories WHERE story_id = ?`, storyId);
    this.ctx.waitUntil(this.env.MODERATION_ATTACHMENTS.delete(`stories/${storyId}/media`).catch(() => {}));
    return Response.json({ ok: true });
  }

  async deleteAccountData(request) {
    if (!accountDeletionSecretValid(this.env, request)) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }
    let body;
    try { body = await request.json(); } catch (_) {
      return Response.json({ error: "Invalid JSON" }, { status: 400 });
    }
    const nickname = String(body?.nickname || "").trim().toLowerCase();
    const requestId = body?.requestId;
    if (!validRelayPeer(nickname) || typeof requestId !== "string" ||
        !/^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(requestId)) {
      return Response.json({ error: "Invalid account deletion" }, { status: 400 });
    }

    this.ctx.storage.sql.exec("DELETE FROM moderator_presence WHERE nickname = ?", nickname);
    const ownedStories = this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_stories WHERE owner = ?`, nickname,
    ).toArray();
    const messages = this.ctx.storage.sql.exec(
      `SELECT message_id FROM moderation_messages
       WHERE sender = ? OR recipient = ?`, nickname, nickname,
    ).toArray();
    try {
      for (const row of ownedStories) {
        if (typeof row.story_id === "string") {
          await this.env.MODERATION_ATTACHMENTS.delete(`stories/${row.story_id}/media`);
        }
      }
      for (const row of messages) {
        if (typeof row.message_id === "string") {
          await this.env.MODERATION_ATTACHMENTS.delete(`messages/${row.message_id}/attachment`);
        }
      }
    } catch (_) {
      return Response.json({ error: "Account media cleanup is still pending" }, { status: 503 });
    }

    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_audience WHERE nickname = ?`, nickname,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_reactions WHERE nickname = ?`, nickname,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_audience WHERE story_id IN
       (SELECT story_id FROM stellar_stories WHERE owner = ?)`, nickname,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_reactions WHERE story_id IN
       (SELECT story_id FROM stellar_stories WHERE owner = ?)`, nickname,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_stories WHERE owner = ?`, nickname,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM moderation_messages WHERE sender = ? OR recipient = ?`,
      nickname, nickname,
    );
    // The submitter's reports are removed. Reports naming this account as
    // their target are retained for abuse-prevention and safety review.
    this.ctx.storage.sql.exec(
      `DELETE FROM moderation_reports WHERE reporter = ?`, nickname,
    );
    return Response.json({ ok: true, requestId });
  }

  async fetch(request) {
    const url = new URL(request.url);

    const result = await this.routeRequest(request, url);
    if (url.pathname.startsWith("/v1/moderation/admin/")) {
      const path = url.pathname.slice("/v1/moderation/admin/".length);
      const login = path === "login" || path === "verify";
      const action = login ? (result.ok ? "Sign in" : result.status === 429 ? "Login throttled" : "Sign in rejected")
        : path === "broadcasts" && request.method === "POST" ? "Publish broadcast"
        : path.startsWith("reports/") && path.endsWith("/status") ? "Update report"
        : path.startsWith("guard-cases/") && path.endsWith("/decision") ? "Guard decision"
        : path === "ai/review" ? "AI report review"
        : path.endsWith("/dossier") ? "View dossier" : null;
      if (action && (result.ok || (login && [401,429].includes(result.status)))) {
        try {
          const sql = this.ctx.storage.sql;
          const actor = result.ok ? (this.env.MODERATOR_USERNAME || "admin") : "Unverified";
          if (result.ok || !sql.exec("SELECT 1 FROM admin_events WHERE action=? AND at>? LIMIT 1",
              action,Date.now()-30000).toArray().length)
            sql.exec("INSERT INTO admin_events VALUES (?,?,?,?,?)", Date.now(),action,actor,result.status,login?1:0);
        } catch (_) { console.warn("ADMIN_ACTIVITY_UNAVAILABLE"); }
      }
    }
    return result;
  }

  async routeRequest(request, url) {
    if (ADMIN_OPS.has(url.pathname)) return adminOps(this, request, url);
    if (url.href === "https://moderation.internal/metric" && request.method === "POST") {
      const kind = await request.text();
      if (!["accepted","acknowledged","voice","video","groupInvite","ended"].includes(kind))
        return new Response(null,{status:400});
      this.ctx.storage.sql.exec(`INSERT INTO relay_counts VALUES (?,?,1)
        ON CONFLICT(minute,kind) DO UPDATE SET total=total+1`, Math.floor(Date.now()/60000),kind);
      return new Response(null,{status:204});
    }
    // This address is only reachable via the internal Durable Object binding.
    if (url.href === "https://moderation.internal/presence" && request.method === "POST") {
      const e = await request.json();
      if (!validRelayPeer(e.nickname) || !e.sid || !Number.isSafeInteger(e.at) ||
          Math.abs(Date.now() - e.at) > PRESENCE_TTL) return new Response(null, {status:400});
      const sql = this.ctx.storage.sql;
      sql.exec(`INSERT INTO moderator_presence
        (sid,nickname,reg,device,platform,version,started,seen,closed)
        VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(sid) DO UPDATE SET seen=excluded.seen,closed=excluded.closed
        WHERE closed=0 AND (excluded.seen > seen OR (excluded.seen = seen AND excluded.closed = 1))`,
        e.sid,e.nickname,e.registration,e.device,e.platform,e.version,e.started,e.at,e.closed ? 1 : 0);
      return new Response(null, {status:204});
    }

    // Only the scheduled handler calls this private Durable Object URL.
    if (url.href === "https://moderation.internal/daily-quote" && request.method === "POST") {
      const now = Date.now();
      this.ctx.storage.sql.exec("DELETE FROM moderator_presence WHERE seen < ?", now - 30 * 86400000);
      this.ctx.storage.sql.exec("DELETE FROM admin_events WHERE at < ?", now - 30 * 86400000);
      // Compact old reconnects without discarding overlapping live sessions.
      this.ctx.storage.sql.exec(`DELETE FROM moderator_presence WHERE seen < ?
        AND rowid IN (SELECT rowid FROM (
          SELECT rowid,ROW_NUMBER() OVER (PARTITION BY nickname,reg,device,platform ORDER BY seen DESC,rowid DESC) AS rn
          FROM moderator_presence) WHERE rn > 1)`,
        now - PRESENCE_TTL);
      this.ctx.storage.sql.exec("DELETE FROM relay_counts WHERE minute < ?", Math.floor(now / 60000) - 1440);
      const slot = quoteSlot(now);
      if (!slot) return Response.json({ result: "before-schedule" });
      const index = await quoteIndex(slot.day);
      return Response.json({ result: this.publishDailyQuote(slot, index, now) });
    }

    if (url.pathname === "/v1/internal/account-delete") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", { status: 405, headers: { Allow: "POST" } });
      }
      return this.deleteAccountData(request);
    }

    if (url.pathname === "/v1/stories") {
      if (request.method === "POST") return this.createStory(request);
      if (request.method === "GET") return this.listStories(request);
      return new Response("Method Not Allowed", { status: 405, headers: { Allow: "GET, POST" } });
    }
    const storyMediaMatch = url.pathname.match(/^\/v1\/stories\/([0-9a-f-]{36})\/media$/i);
    if (storyMediaMatch) {
      if (request.method === "POST") return this.uploadStoryMedia(request, storyMediaMatch[1]);
      if (request.method === "GET") return this.getStoryMedia(request, storyMediaMatch[1]);
      return new Response("Method Not Allowed", { status: 405, headers: { Allow: "GET, POST" } });
    }
    const storyRecoveryMatch = url.pathname.match(/^\/v1\/stories\/([0-9a-f-]{36})\/recovery$/i);
    if (storyRecoveryMatch) {
      if (request.method !== "PUT") {
        return new Response("Method Not Allowed", { status: 405, headers: { Allow: "PUT" } });
      }
      return this.updateStoryRecoveryEnvelope(request, storyRecoveryMatch[1]);
    }
    const storyReactionMatch = url.pathname.match(/^\/v1\/stories\/([0-9a-f-]{36})\/reactions$/i);
    if (storyReactionMatch) {
      if (request.method !== "POST") return new Response("Method Not Allowed", { status: 405, headers: { Allow: "POST" } });
      return this.reactToStory(request, storyReactionMatch[1]);
    }
    const storyDeleteMatch = url.pathname.match(/^\/v1\/stories\/([0-9a-f-]{36})$/i);
    if (storyDeleteMatch) {
      if (request.method !== "DELETE") return new Response("Method Not Allowed", { status: 405, headers: { Allow: "DELETE" } });
      return this.deleteStory(request, storyDeleteMatch[1]);
    }

    if (url.pathname === "/v1/moderation/wanted-mode") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "POST" },
        });
      }

      const session = await this.authenticateModerationSession(request);
      if (!session) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }

      let body;
      try {
        body = await request.json();
      } catch (_) {

        return Response.json({ error: "Invalid JSON body" }, { status: 400 });
      }

      if (!body || typeof body.enabled !== "boolean") {
        return Response.json({ error: "enabled must be boolean" }, { status: 400 });
      }

      const nickname = session.nickname.trim().toLowerCase();
      if (!/^[a-z0-9_.-]{1,64}$/.test(nickname)) {
        return Response.json({ error: "Invalid session nickname" }, { status: 400 });
      }

      if (body.enabled) {
        this.ctx.storage.sql.exec(
          `INSERT INTO moderation_wanted_users (nickname, updated_at)
           VALUES (?, ?)
           ON CONFLICT(nickname) DO UPDATE SET updated_at = excluded.updated_at`,
          nickname,
          Date.now(),
        );
      } else {
        this.ctx.storage.sql.exec(
          `DELETE FROM moderation_wanted_users WHERE nickname = ?`,
          nickname,
        );
      }

      return Response.json(
        { ok: true, enabled: body.enabled },
        { headers: { "Cache-Control": "no-store" } },
      );
    }

    // Moderator Guard decisions are proxied only after an authenticated admin
    // session; the privileged Directory secrets never reach the desktop app.
    const guardModerationRoute = url.pathname.match(
      /^\/v1\/moderation\/admin\/guard-cases(?:\/([a-f0-9-]{36})(?:\/(decision))?)?$/i,
    );
    if (guardModerationRoute) {
      if (!(await this.authenticateModerationAdminSession(request))) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }
      const isDecision = guardModerationRoute[2] === "decision";
      if ((isDecision && request.method !== "POST") ||
          (!isDecision && request.method !== "GET")) {
        return Response.json({ error: "Method Not Allowed" }, { status: 405 });
      }
      const secret = isDecision
        ? this.env.GUARD_MODERATOR_ACTION_SECRET
        : this.env.GUARD_REVIEW_SECRET;
      const otherSecret = isDecision
        ? this.env.GUARD_REVIEW_SECRET
        : this.env.GUARD_MODERATOR_ACTION_SECRET;
      if (!this.env.DIRECTORY_URL || typeof secret !== "string" ||
          secret.length < 32 || secret === otherSecret ||
          secret === this.env.RELAY_SHARED_SECRET) {
        return Response.json({ error: "Guard service not configured" }, { status: 503 });
      }
      const caseId = guardModerationRoute[1]?.toLowerCase();
      const suffix = caseId ? `/${caseId}${isDecision ? "/decision" : ""}` : "";
      const base = this.env.DIRECTORY_URL.replace(/\/+$/, "");
      const endpoint = `${base}/v1/internal/guard-cases${suffix}` +
        (isDecision ? "" : url.search);
      let body;
      if (isDecision) {
        try { body = await request.json(); } catch (_) {
          return Response.json({ error: "Invalid JSON" }, { status: 400 });
        }
        if (!body || !["approve", "reject"].includes(body.decision) ||
            typeof body.note !== "string" || body.note.trim().length < 5 ||
            body.note.length > 500) {
          return Response.json({ error: "Decision reason required" }, { status: 400 });
        }
      }
      try {
        const upstream = await fetch(endpoint, {
          method: request.method,
          headers: {
            Authorization: `Bearer ${secret}`,
            "Content-Type": "application/json",
            Accept: "application/json",
          },
          ...(isDecision ? { body: JSON.stringify({
            decision: body.decision, note: body.note,
          }) } : {}),
        });
        if (!isDecision || !upstream.ok || body.decision !== "approve") {
          return new Response(upstream.body, {
            status: upstream.status,
            headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
          });
        }
        const result = await upstream.json();
        if (result?.status !== "approved" ||
            typeof result.targetNickname !== "string" ||
            !validRelayPeer(result.targetNickname) || !this.env.RELAY) {
          return Response.json({ error: "Account revoked; relay cleanup needs retry" },
            { status: 502 });
        }
        const room = this.env.RELAY.get(this.env.RELAY.idFromName("global"));
        this.ctx.storage.sql.exec("DELETE FROM moderator_presence WHERE nickname = ?", result.targetNickname);
        const cleanup = await room.fetch(new Request(
          "https://relay.internal/v1/internal/guard-revoke", {
            method: "POST",
            headers: {
              Authorization: `Bearer ${secret}`,
              "Content-Type": "application/json",
            },
            body: JSON.stringify({ nickname: result.targetNickname }),
          },
        ));
        if (!cleanup.ok) {
          return Response.json({ error: "Account revoked; relay cleanup needs retry" },
            { status: 502 });
        }
        return Response.json(result, { headers: { "Cache-Control": "no-store" } });
      } catch (_) {
        return Response.json({ error: "Guard service unavailable" }, { status: 502 });
      }
    }

    if (url.pathname === "/v1/moderation/groups/register") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "POST" },
        });
      }
      return this.registerGroup(request);
    }

    if (url.pathname === "/v1/moderation/admin/groups") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "GET" },
        });
      }
      return this.listAdminGroups(request);
    }

    const adminGroupMessagesMatch = url.pathname.match(
      /^\/v1\/moderation\/admin\/groups\/([^/]+)\/messages$/,
    );
    if (adminGroupMessagesMatch) {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "GET" },
        });
      }

      let groupId;
      try {
        groupId = decodeURIComponent(adminGroupMessagesMatch[1]);
      } catch (_) {
        return Response.json({ error: "Invalid groupId encoding" }, { status: 400 });
      }

      return this.listAdminGroupMessages(request, groupId);
    }

    if (
      url.pathname === "/v1/moderation/admin/broadcasts" &&
      request.method === "POST"
    ) {
      return this.createBroadcast(request);
    }

    if (url.pathname === "/v1/moderation/admin/broadcasts") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "GET, POST" },
        });
      }
      return this.listBroadcasts(request, true);
    }

    if (url.pathname === "/v1/moderation/broadcasts") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "GET" },
        });
      }
      return this.listBroadcasts(request, false);
    }

    const adminBroadcastAttachmentMatch = url.pathname.match(
      /^\/v1\/moderation\/admin\/broadcasts\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\/attachment$/i,
    );
    if (adminBroadcastAttachmentMatch) {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "POST" },
        });
      }
      return this.uploadBroadcastAttachment(
        request,
        adminBroadcastAttachmentMatch[1],
      );
    }

    const broadcastAttachmentMatch = url.pathname.match(
      /^\/v1\/moderation\/broadcasts\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\/attachment$/i,
    );
    if (broadcastAttachmentMatch) {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: { Allow: "GET" },
        });
      }
      return this.getBroadcastAttachment(
        request,
        broadcastAttachmentMatch[1],
      );
    }

    const userDossierMatch = url.pathname.match(
      /^\/v1\/moderation\/admin\/users\/([^/]+)\/dossier$/,
    );
    if (request.method === "GET" && userDossierMatch) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }

      let nickname;
      try {
        nickname = decodeURIComponent(userDossierMatch[1]).trim();
      } catch (_) {
        return Response.json({ error: "Invalid nickname" }, { status: 400 });
      }

      if (!/^[a-zA-Z0-9_]{1,128}$/.test(nickname)) {
        return Response.json({ error: "Invalid nickname" }, { status: 400 });
      }

      const now = Date.now();

      const limitValue = Number(url.searchParams.get("limit"));
      const messagesLimit =
        Number.isInteger(limitValue) && limitValue > 0
          ? Math.min(limitValue, 100)
          : 100;

      const offsetValue = Number(url.searchParams.get("offset"));
      const messagesOffset =
        Number.isInteger(offsetValue) && offsetValue >= 0
          ? offsetValue
          : 0;

      // Preserve profile and pagination fields for existing Moderator clients.
      const hasMore = false;
      const stats = { messageCount: 0, lastMessageAt: null };

      let profilePhoto = null;
      const directoryUrl = this.env.DIRECTORY_URL;
      if (directoryUrl) {
        try {
          const photoResponse = await fetch(
            `${directoryUrl.replace(/\/+$/, "")}/v1/users/${encodeURIComponent(nickname)}/profile-photo`,
            { headers: { Accept: "application/json" } },
          );
          if (photoResponse.ok) {
            const photoData = await photoResponse.json();
            if (photoData && typeof photoData.photo === "string") {
              profilePhoto = {
                photo: photoData.photo,
                mimeType: photoData.mimeType || null,
                updatedAt: photoData.updatedAt || null,
              };
            }
          }
        } catch (_) {
          // A missing/unavailable profile photo must not break the dossier.
        }
      }

      return Response.json(
        {
          nickname,
          profilePhoto,
          stats: {
            messageCount: Number(stats?.messageCount || 0),
            lastMessageAt: stats?.lastMessageAt ?? null,
          },
          messages: [],
          messagesLimit,
          messagesOffset,
          hasMore,
        },
        { headers: { "Cache-Control": "no-store" } },
      );
    }

    if (
      request.method === "GET" &&
      url.pathname === "/v1/moderation/admin/users"
    ) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json(
          { error: "Unauthorized" },
          { status: 401 },
        );
      }

      const directoryUrl = this.env.DIRECTORY_URL;
      const sharedSecret = this.env.RELAY_SHARED_SECRET;

      if (!directoryUrl || !sharedSecret) {
        return Response.json(
          { error: "Directory service is not configured" },
          { status: 503 },
        );
      }

      let response;

      try {
        const endpoint =
          `${directoryUrl.replace(/\/+$/, "")}/v1/internal/moderation-users`;

        response = await fetch(endpoint, {
          method: "GET",
          headers: {
            Authorization: `Bearer ${sharedSecret}`,
            Accept: "application/json",
          },
        });
      } catch (_) {
        return Response.json(
          { error: "Directory service unavailable" },
          { status: 502 },
        );
      }

      if (!response.ok) {
        return Response.json(
          { error: "Directory service request failed" },
          { status: 502 },
        );
      }

      let data;

      try {
        data = await response.json();
      } catch (_) {
        return Response.json(
          { error: "Invalid Directory response" },
          { status: 502 },
        );
      }

      if (!data || !Array.isArray(data.users)) {

        return Response.json(
          { error: "Invalid Directory response" },
          { status: 502 },
        );
      }

      const users = data.users.filter(
        (nickname) =>
          typeof nickname === "string" &&
          nickname.length > 0 &&
          nickname.length <= 128,
      );

      await reconcileSessions(this, Date.now());
      const wantedModeUsers = this.ctx.storage.sql.exec(
        `SELECT nickname, updated_at
           FROM moderation_wanted_users
          ORDER BY updated_at DESC`,
      ).toArray().map((row) => ({
        nickname: row.nickname,
        updatedAt: row.updated_at,
      }));

      return Response.json(
        { users, wantedModeUsers,
          presence: presenceSnapshot(this.ctx.storage.sql, users, data.accounts, Date.now()) },
        { headers: { "Cache-Control": "no-store" } },
      );
    }

    if (
      request.method === "GET" &&
      url.pathname === "/v1/moderation/admin/dashboard"
    ) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json(
          { error: "Unauthorized" },
          { status: 401 },
        );
      }

      const now = Date.now();
      const dayAgo = now - 24 * 60 * 60 * 1000;

      const stats = this.ctx.storage.sql
        .exec(
          `SELECT
             COUNT(*) AS active_messages,
             COUNT(DISTINCT sender) AS unique_senders,
             COUNT(DISTINCT recipient) AS unique_recipients,
             COALESCE(SUM(
               CASE WHEN attachment_mime_type IS NOT NULL
                 AND attachment_mime_type != ''
                 THEN 1 ELSE 0 END
             ), 0) AS attachments,
             COALESCE(SUM(
               CASE WHEN created_at >= ? THEN 1 ELSE 0 END
             ), 0) AS messages_last_24h
           FROM moderation_messages
           WHERE expires_at > ?`,
          dayAgo,
          now,
        )
        .one();

      const sql = this.ctx.storage.sql;
      return Response.json({ stats: { ...stats, moderationBytes: sql.databaseSize ?? null,
        usage: Object.fromEntries(sql.exec(`SELECT kind, SUM(total) AS total FROM relay_counts
          WHERE minute > ? GROUP BY kind`, Math.floor(dayAgo/60000)).toArray().map(r=>[r.kind,r.total])),
        recentActions: sql.exec("SELECT action, at, actor, status FROM admin_events ORDER BY at DESC LIMIT 10").toArray(),
      } }, {headers: {"Cache-Control": "no-store"}});
    }

    if (
      request.method === "GET" &&
      url.pathname === "/v1/moderation/admin/reports"
    ) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }

      const reports = this.ctx.storage.sql.exec(
        `SELECT report_id, reporter, target, reason, description,
                status, created_at, updated_at
           FROM moderation_reports
          ORDER BY created_at DESC
          LIMIT 500`,
      ).toArray();

      return Response.json({ reports });
    }

    const reportStatusMatch = url.pathname.match(
      /^\/v1\/moderation\/admin\/reports\/([a-f0-9-]+)\/status$/i
    );

    if (request.method === "POST" && reportStatusMatch) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }

      let body;
      try {
        body = await request.json();
      } catch (_) {
        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }

      const allowedStatuses = [
        "open", "reviewing", "resolved", "dismissed"
      ];

      if (!body || !allowedStatuses.includes(body.status)) {
        return Response.json(
          { error: "Invalid report status" },
          { status: 400 },
        );
      }

      const reportId = reportStatusMatch[1];
      const updatedAt = Date.now();

      const result = this.ctx.storage.sql.exec(
        `UPDATE moderation_reports
            SET status = ?, updated_at = ?
          WHERE report_id = ?`,
        body.status,
        updatedAt,
        reportId,
      );

      if (result.rowsWritten === 0) {
        return Response.json(
          { error: "Report not found" },
          { status: 404 },
        );
      }

      return Response.json({
        ok: true,
        reportId,
        status: body.status,
        updatedAt,
      });
    }

    if (
      request.method === "GET" &&
      url.pathname === "/v1/moderation/admin/messages"
    ) {
      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json(
          { error: "Unauthorized" },
          { status: 401 },
        );
      }

      return Response.json({ messages: [] });
    }

    const adminAttachmentPrefix =
      "/v1/moderation/admin/messages/";
    const adminAttachmentSuffix = "/attachment";

    if (
      request.method === "GET" &&
      url.pathname.startsWith(adminAttachmentPrefix) &&
      url.pathname.endsWith(adminAttachmentSuffix)
    ) {
      const messageId = decodeURIComponent(
        url.pathname.slice(
          adminAttachmentPrefix.length,
          -adminAttachmentSuffix.length,
        ),
      );

      const session =
        await this.authenticateModerationAdminSession(request);

      if (!session) {
        return Response.json(
          { error: "Unauthorized" },
          { status: 401 },
        );
      }

      if (
        typeof messageId !== "string" ||
        messageId.length === 0 ||
        messageId.length > 256
      ) {
        return Response.json(
          { error: "Invalid messageId" },
          { status: 400 },
        );
      }

      return new Response(null, { status: 410 });
    }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/admin/login"
    ) {
      const expectedUsername = this.env.MODERATOR_USERNAME;
      const expectedPassword = this.env.MODERATOR_PASSWORD;

      if (
        typeof expectedUsername !== "string" ||
        expectedUsername.length === 0 ||
        typeof expectedPassword !== "string" ||
        expectedPassword.length === 0
      ) {
        return Response.json(
          { error: "Moderator login is not configured" },
          { status: 503 },
        );
      }

      let body;
      try {
        body = await request.json();
      } catch (_) {
        return Response.json(
          { error: "Invalid JSON" },
          { status: 400 },
        );
      }

      if (!body || typeof body !== "object" || Array.isArray(body)) {
        return Response.json(
          { error: "Request body must be a JSON object" },
          { status: 400 },
        );
      }

      const username =
        typeof body.username === "string" ? body.username : "";
      const password =
        typeof body.password === "string" ? body.password : "";

      if (
        username.length === 0 ||
        username.length > 128 ||
        password.length === 0 ||
        password.length > 1024
      ) {
        return Response.json(
          { error: "Invalid username or password" },
          { status: 401 },
        );
      }

      // Limit failed login attempts per client IP.
      const clientIp =
        request.headers.get("CF-Connecting-IP") || "unknown";
      const attemptKey =
        `moderation-admin-login-attempts:${clientIp}`;
      const now = Date.now();
      let attempts = await this.ctx.storage.get(attemptKey);

      if (
        !attempts ||
        typeof attempts.windowStartedAt !== "number" ||
        typeof attempts.count !== "number" ||
        attempts.windowStartedAt + 5 * 60 * 1000 <= now
      ) {
        attempts = { count: 0, windowStartedAt: now };
      }

      if (attempts.count >= 5) {
        return Response.json(
          { error: "Too many login attempts. Try again in a few minutes." },
          {
            status: 429,
            headers: { "Retry-After": "300" },
          },
        );
      }


      attempts.count += 1;
      await this.ctx.storage.put(attemptKey, attempts);

      const usernameValid = await constantTimeStringEqual(
        username,
        expectedUsername,
      );
      const passwordValid = await constantTimeStringEqual(
        password,
        expectedPassword,
      );

      if (!usernameValid || !passwordValid) {
        return Response.json(
          { error: "Invalid username or password" },
          { status: 401 },
        );
      }

      await this.ctx.storage.delete(attemptKey);

      const sessionToken = createModerationSessionToken();
      const expiresAt = Date.now() + MODERATION_ADMIN_SESSION_TTL_MS;

      await this.ctx.storage.put(
        `moderation-admin-session:${sessionToken}`,
        {
          role: "admin",
          expiresAt,
        },
      );

      return Response.json({
        token: sessionToken,
        expiresAt,
      });
    }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/admin/challenge"
    ) {
      const challenge = createModerationAdminChallenge();
      const expiresAt =
        Date.now() + MODERATION_AUTH_TTL_MS;

      await this.ctx.storage.put(
        `moderation-admin-auth-challenge:${challenge}`,
        {
          challenge,
          expiresAt,
        },
      );

      return Response.json({
        challenge,
        expiresAt,
      });
    }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/auth/challenge"
    ) {
      const challenge = createModerationChallenge();
      const expiresAt = Date.now() + MODERATION_AUTH_TTL_MS;

      await this.ctx.storage.put(
        `moderation-auth-challenge:${challenge}`,
        {
          challenge,
          expiresAt,
        },
      );

      return Response.json({
        challenge,
        expiresAt,
      });
    }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/admin/verify"
    ) {
      const adminSecret =
        this.env.MODERATION_ADMIN_SECRET;

      if (
        typeof adminSecret !== "string" ||
        adminSecret.length === 0
      ) {
        return Response.json(
          { error: "Moderation admin authentication unavailable" },
          { status: 503 },
        );
      }

      let body;

      try {
        body = await request.json();
      } catch (_) {
        return Response.json(
          { error: "Invalid JSON" },
          { status: 400 },
        );
      }

      if (
        !body ||
        typeof body !== "object" ||
        Array.isArray(body)
      ) {
        return Response.json(
          { error: "Request body must be a JSON object" },
          { status: 400 },
        );
      }

      const challenge =
        typeof body.challenge === "string"
          ? body.challenge
          : "";

      const proof =
        typeof body.proof === "string"
          ? body.proof
          : "";

      if (!challenge || !proof) {
        return Response.json(
          { error: "Invalid moderation admin auth request" },
          { status: 400 },
        );
      }

      const challengeKey =
        `moderation-admin-auth-challenge:${challenge}`;

      const challengeState =
        await this.ctx.storage.get(challengeKey);

      if (!challengeState) {
        return Response.json(
          { error: "Invalid or expired challenge" },
          { status: 401 },
        );
      }

        if (
          typeof challengeState.expiresAt !== "number" ||
          challengeState.expiresAt <= Date.now()
        ) {
          await this.ctx.storage.delete(challengeKey);

          return Response.json(
            { error: "Invalid or expired challenge" },
            { status: 401 },
          );
        }

        const validProof =
          await verifyModerationAdminProof({
            challenge,
            proof,
            secret: adminSecret,
          });

        if (!validProof) {
          return Response.json(
            { error: "Invalid moderation admin proof" },
            { status: 401 },
          );
        }

        await this.ctx.storage.delete(challengeKey);

        const sessionToken =
          createModerationSessionToken();

        const expiresAt =
          Date.now() + MODERATION_AUTH_TTL_MS;

        await this.ctx.storage.put(
          `moderation-admin-session:${sessionToken}`,
          {
            role: "admin",
            expiresAt,
          },
        );

        return Response.json({
          token: sessionToken,
          expiresAt,
        });
      }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/auth/verify"
    ) {
      const directoryUrl = this.env.DIRECTORY_URL;
      const sharedSecret = this.env.RELAY_SHARED_SECRET;

      if (!directoryUrl || !sharedSecret) {
        return Response.json(
          { error: "Moderation authentication unavailable" },
          { status: 503 },
        );
      }

      let body;

      try {
        body = await request.json();
      } catch (_) {
        return Response.json(
          { error: "Invalid JSON" },
          { status: 400 },
        );
      }

      if (
        !body ||
        typeof body !== "object" ||
        Array.isArray(body)
      ) {
        return Response.json(
          { error: "Request body must be a JSON object" },
          { status: 400 },
        );
      }

      const nickname =
        typeof body.nickname === "string"
          ? body.nickname.trim().toLowerCase()
          : "";

      const deviceId = Number(body.deviceId);
      const registrationId = Number(body.registrationId);

      const challenge =
        typeof body.challenge === "string"
          ? body.challenge
          : "";

      const signature =
        typeof body.signature === "string"
          ? body.signature
          : "";

      if (
        !/^[a-z0-9_.-]{1,64}$/.test(nickname) ||
        !Number.isInteger(deviceId) ||
        deviceId <= 0 ||
        !Number.isInteger(registrationId) ||
        registrationId <= 0 ||
        !challenge ||
        !signature
      ) {
        return Response.json(
          { error: "Invalid moderation auth request" },
          { status: 400 },
        );
      }

      const challengeKey =
        `moderation-auth-challenge:${challenge}`;

      const challengeState =
        await this.ctx.storage.get(challengeKey);

      if (!challengeState) {
        return Response.json(
          { error: "Invalid or expired challenge" },
          { status: 401 },
        );
      }

      if (
        typeof challengeState.expiresAt !== "number" ||
        challengeState.expiresAt <= Date.now()
      ) {
        await this.ctx.storage.delete(challengeKey);

        return Response.json(
          { error: "Invalid or expired challenge" },
          { status: 401 },
        );
      }

      if (challengeState.challenge !== challenge) {
        return Response.json(
          { error: "Invalid challenge" },
          { status: 401 },
        );
      }

      let verificationResponse;

      try {
        verificationResponse = await fetch(
          `${directoryUrl}/v1/internal/moderation-auth`,
          {
            method: "POST",
            headers: {
              Authorization: `Bearer ${sharedSecret}`,
              "Content-Type": "application/json",
            },
            body: JSON.stringify({
              nickname,
              deviceId,
              registrationId,
              challenge,
              signature,
            }),
          },
        );
      } catch (_) {
        return Response.json(
          { error: "Moderation identity verification unavailable" },
          { status: 503 },
        );
      }

      if (!verificationResponse.ok) {
        const bodyText =
          await verificationResponse.text();

        return Response.json(
          {
            error:
              bodyText || "Moderation identity verification failed",
          },
          { status: verificationResponse.status },
        );
      }

      await this.ctx.storage.delete(challengeKey);

      const sessionToken =
        createModerationSessionToken();

      const sessionExpiresAt =
        Date.now() + MODERATION_AUTH_TTL_MS;

      await this.ctx.storage.put(
        `moderation-session:${sessionToken}`,
        {
          nickname,
          deviceId,
          registrationId,
          expiresAt: sessionExpiresAt,
        },
      );

      return Response.json({
        ok: true,
        token: sessionToken,
        expiresAt: sessionExpiresAt,
      });
    }

    if (
      request.method === "POST" &&
      url.pathname === "/v1/moderation/reports"
    ) {
      const session =
        await this.authenticateModerationSession(request);

      if (!session) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }

      let body;
      try {
        body = await request.json();
      } catch (_) {
        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }

      if (!body || typeof body !== "object" || Array.isArray(body)) {
        return Response.json(
          { error: "Request body must be a JSON object" },
          { status: 400 },
        );
      }

      const target =
        typeof body.target === "string"
          ? body.target.trim().toLowerCase()
          : "";

      const reason =
        typeof body.reason === "string" ? body.reason.trim() : "";

      const description =
        typeof body.description === "string"
          ? body.description.trim()

          : "";

      if (
        !target ||
        target.length > 128 ||
        target === String(session.nickname).trim().toLowerCase()
      ) {
        return Response.json(
          { error: "Invalid report target" },
          { status: 400 },
        );
      }

      const allowedReasons = [
        "Spam",
        "Harassment or abuse",
        "Impersonation",
        "Inappropriate profile",
        "Scam or fraud",
        "Other",
      ];

      if (!allowedReasons.includes(reason)) {
        return Response.json(
          { error: "Invalid report reason" },
          { status: 400 },
        );
      }

      if (description.length > 2000) {
        return Response.json(
          { error: "Description too long" },
          { status: 400 },
        );
      }

      const now = Date.now();
      const reportId = crypto.randomUUID();

      this.ctx.storage.sql.exec(
        `INSERT INTO moderation_reports
          (report_id, reporter, target, reason, description,
           status, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, 'open', ?, ?)`,
        reportId,
        session.nickname,
        target,
        reason,
        description,
        now,
        now,
      );

      return Response.json(
        { ok: true, reportId, status: "open" },
        { status: 201 },
      );
    }

    // No generic POST fallback: only the explicit report endpoint above can
    // accept user reports. Retain alarm/deletion handling for legacy records.
    return new Response("Not Found", { status: 404 });
  }

  async scheduleNextAlarm() {
    const next = this.ctx.storage.sql
      .exec(
        `SELECT MIN(expires_at) AS next_expires_at FROM (
           SELECT expires_at FROM moderation_messages WHERE expires_at > ?
           UNION ALL
           SELECT expires_at FROM stellar_stories WHERE expires_at > ?
         )`,
        Date.now(),
        Date.now(),
      )
      .one();

    if (
      !next ||
      next.next_expires_at == null
    ) {
      return;
    }

    const nextExpiresAt = Number(next.next_expires_at);
    const currentAlarm = await this.ctx.storage.getAlarm();

    if (
      currentAlarm == null ||
      nextExpiresAt < currentAlarm
    ) {
      await this.ctx.storage.setAlarm(nextExpiresAt);
    }
  }

  async alarm() {
    const now = Date.now();

    const expired = this.ctx.storage.sql
      .exec(
        `SELECT message_id
         FROM moderation_messages
         WHERE expires_at <= ?`,
        now,
      )
      .toArray();

    for (const row of expired) {
      const messageId = row.message_id;

      if (
        typeof messageId === "string" &&
        messageId.length > 0
      ) {
        await this.env.MODERATION_ATTACHMENTS.delete(
          `messages/${messageId}/attachment`,
        );
      }
    }

    this.ctx.storage.sql.exec(
      `DELETE FROM moderation_messages
       WHERE expires_at <= ?`,
      now,
    );

    const expiredStories = this.ctx.storage.sql.exec(
      `SELECT story_id FROM stellar_stories WHERE expires_at <= ?`, now,
    ).toArray();
    for (const row of expiredStories) {
      if (typeof row.story_id === "string") {
        await this.env.MODERATION_ATTACHMENTS.delete(`stories/${row.story_id}/media`).catch(() => {});
      }
    }
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_audience WHERE story_id IN
       (SELECT story_id FROM stellar_stories WHERE expires_at <= ?)`, now,
    );
    this.ctx.storage.sql.exec(
      `DELETE FROM stellar_story_reactions WHERE story_id IN
       (SELECT story_id FROM stellar_stories WHERE expires_at <= ?)`, now,
    );
    this.ctx.storage.sql.exec(`DELETE FROM stellar_stories WHERE expires_at <= ?`, now);

    await this.scheduleNextAlarm();
  }
}

export default {
  async scheduled(controller, env) {
    if (!quoteSlot(controller.scheduledTime)) return;
    const room = env.MODERATION.get(env.MODERATION.idFromName("global"));
    const response = await room.fetch("https://moderation.internal/daily-quote", { method: "POST" });
    if (!response.ok) throw new Error("Daily quote failed: " + response.status);
    await response.body?.cancel().catch(() => {});
  },

  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname === "/health") {
      return relayHealth(url, env);
    }

    if (url.pathname === "/v1/internal/account-delete") {
      if (request.method !== "POST") {
        return Response.json({ error: "Method Not Allowed" }, { status: 405 });
      }
      if (!accountDeletionSecretValid(env, request)) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }
      let body;
      try { body = await request.json(); } catch (_) {
        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }
      const nickname = String(body?.nickname || "").trim().toLowerCase();
      const requestId = body?.requestId;
      if (!validRelayPeer(nickname) || typeof requestId !== "string" ||
          !/^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(requestId)) {
        return Response.json({ error: "Invalid account deletion" }, { status: 400 });
      }
      if (!env.RELAY || !env.MODERATION) {
        return Response.json({ error: "Account cleanup service unavailable" }, { status: 503 });
      }
      const headers = {
        Authorization: request.headers.get("Authorization"),
        "Content-Type": "application/json",
      };
      const relayRoom = env.RELAY.get(env.RELAY.idFromName("global"));
      const relayResult = await relayRoom.fetch(new Request(
        "https://relay.internal/v1/internal/account-delete",
        { method: "POST", headers, body: JSON.stringify({ nickname, requestId }) },
      ));
      if (!relayResult.ok) {
        return Response.json({ error: "Relay cleanup is still pending" }, { status: 503 });
      }
      const moderationRoom = env.MODERATION.get(env.MODERATION.idFromName("global"));
      const moderationResult = await moderationRoom.fetch(new Request(
        "https://moderation.internal/v1/internal/account-delete",
        { method: "POST", headers, body: JSON.stringify({ nickname, requestId }) },
      ));
      if (!moderationResult.ok) {
        return Response.json({ error: "Moderation cleanup is still pending" }, { status: 503 });
      }
      return Response.json({ ok: true, requestId });
    }

    // Authenticated Directory-to-Relay automation. The secret never reaches
    // ECC clients or the Moderator desktop application.
    const isTheftReady = url.pathname === "/v1/internal/guard-theft-ready";
    const isTheftCleanup = url.pathname === "/v1/internal/guard-theft-cleanup";
    if (isTheftReady || isTheftCleanup) {
      if (request.method !== (isTheftReady ? "GET" : "POST")) {
        return Response.json({ error: "Method Not Allowed" }, { status: 405 });
      }
      const secret = env.GUARD_MODERATOR_ACTION_SECRET;
      if (typeof secret !== "string" || secret.length < 32 ||
          secret === env.GUARD_REVIEW_SECRET ||
          secret === env.RELAY_SHARED_SECRET ||
          request.headers.get("Authorization") !== `Bearer ${secret}`) {
        return Response.json({ error: "Unauthorized" }, { status: 401 });
      }
      if (!env.RELAY) {
        return Response.json({ error: "Relay unavailable" }, { status: 503 });
      }
      if (isTheftReady) return Response.json({ ready: true });
      let body;
      try { body = await request.json(); } catch (_) {

        return Response.json({ error: "Invalid JSON" }, { status: 400 });
      }
      if (!validRelayPeer(body?.nickname) ||
          typeof body?.caseId !== "string" ||
          !/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(body.caseId)) {
        return Response.json({ error: "Invalid Guard cleanup" }, { status: 400 });
      }
      const room = env.RELAY.get(env.RELAY.idFromName("global"));
      return room.fetch(new Request(
        "https://relay.internal/v1/internal/guard-revoke", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${secret}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ nickname: body.nickname }),
        },
      ));
    }

    const isModerationAttachment =
      url.pathname.startsWith("/v1/messages/") &&
      url.pathname.endsWith("/attachment");

    const isModerationReceivedMessages =
      url.pathname === "/v1/moderation/received-messages";

    const isModerationReceivedAttachment =
      url.pathname.startsWith(
        "/v1/moderation/received-messages/",
      ) &&
      url.pathname.endsWith("/attachment");

    // Discard legacy automatic copies before routing to a Durable Object.
    // A 204 allows installed pre-52 clients to stop retrying these uploads.
    if (url.pathname === "/v1/messages" || isModerationAttachment ||
        isModerationReceivedMessages || isModerationReceivedAttachment) {
      return new Response(null, { status: request.method === "POST" ? 204 : 410 });
    }

    if (ADMIN_OPS.has(url.pathname)) {
      if (request.method !== ADMIN_OPS.get(url.pathname)) return adminJson({error:"Invalid method"},405);
      return env.MODERATION.get(env.MODERATION.idFromName("global")).fetch(request);
    }
    const isModerationAdminBroadcasts =
      url.pathname === "/v1/moderation/admin/broadcasts";

    const isModerationBroadcasts =
      url.pathname === "/v1/moderation/broadcasts";

    const isModerationAdminBroadcastAttachment =
      url.pathname.startsWith("/v1/moderation/admin/broadcasts/") &&
      url.pathname.endsWith("/attachment");

    const isModerationBroadcastAttachment =
      url.pathname.startsWith("/v1/moderation/broadcasts/") &&
      url.pathname.endsWith("/attachment");

    const isModerationAdminDashboard =
      url.pathname === "/v1/moderation/admin/dashboard";

    const isModerationWantedMode =
      url.pathname === "/v1/moderation/wanted-mode";

    const isModerationAdminUsers =
      url.pathname === "/v1/moderation/admin/users";

    const isModerationAdminUserDossier =
      /^\/v1\/moderation\/admin\/users\/[^/]+\/dossier$/.test(url.pathname);

    const isModerationAdminMessages =
      url.pathname === "/v1/moderation/admin/messages";

    const isModerationGroupRegistration =
      url.pathname === "/v1/moderation/groups/register";

    const isModerationAdminGroups =
      url.pathname === "/v1/moderation/admin/groups";

    const isModerationAdminGroupMessages =
      /^\/v1\/moderation\/admin\/groups\/[^/]+\/messages$/.test(url.pathname);

    const isModerationReports =
      url.pathname === "/v1/moderation/reports";

    const isModerationAdminReports =
      url.pathname === "/v1/moderation/admin/reports";

    const isModerationAdminGuardCases =
      /^\/v1\/moderation\/admin\/guard-cases(?:\/[a-f0-9-]{36}(?:\/decision)?)?$/i
        .test(url.pathname);

    const isModerationAdminReportStatus =
      /^\/v1\/moderation\/admin\/reports\/[a-f0-9-]+\/status$/i
        .test(url.pathname);

    const isModerationAdminAttachment =
      url.pathname.startsWith(
        "/v1/moderation/admin/messages/",
      ) &&
      url.pathname.endsWith("/attachment");

    const isStoryCollection = url.pathname === "/v1/stories";
    const isStoryMedia = /^\/v1\/stories\/[0-9a-f-]{36}\/media$/i.test(url.pathname);
    const isStoryReactions = /^\/v1\/stories\/[0-9a-f-]{36}\/reactions$/i.test(url.pathname);
    const isStoryRecovery = /^\/v1\/stories\/[0-9a-f-]{36}\/recovery$/i.test(url.pathname);
    const isStoryItem = /^\/v1\/stories\/[0-9a-f-]{36}$/i.test(url.pathname);
    const isStoryRoute = isStoryCollection || isStoryMedia || isStoryReactions ||
      isStoryRecovery || isStoryItem;

    if (
      url.pathname === "/v1/messages" ||
      url.pathname === "/v1/moderation/auth/challenge" ||
      url.pathname === "/v1/moderation/auth/verify" ||
      url.pathname === "/v1/moderation/admin/login" ||
      url.pathname === "/v1/moderation/admin/challenge" ||
      url.pathname === "/v1/moderation/admin/verify" ||
      isModerationAttachment ||
      isModerationReceivedMessages ||
      isModerationReceivedAttachment ||
      isModerationReports ||
      isModerationAdminDashboard ||
      isModerationAdminBroadcasts ||
      isModerationBroadcasts ||
      isModerationAdminBroadcastAttachment ||
      isModerationBroadcastAttachment ||
      isModerationAdminReports ||
      isModerationAdminGuardCases ||
      isModerationAdminReportStatus ||
      isModerationAdminUsers ||
      isModerationWantedMode ||
      isModerationAdminUserDossier ||
      isModerationAdminMessages ||
      isModerationGroupRegistration ||
      isModerationAdminGroups ||
      isModerationAdminGroupMessages ||
      isModerationAdminAttachment ||
      isStoryRoute
    ) {
      const isAdminDashboardGet =
        isModerationAdminDashboard &&
        request.method === "GET";

      const isAdminBroadcastsGet =
        isModerationAdminBroadcasts &&
        request.method === "GET";

      const isBroadcastsGet =
        isModerationBroadcasts &&
        request.method === "GET";

      const isBroadcastAttachmentGet =
        isModerationBroadcastAttachment &&
        request.method === "GET";

      const isAdminUsersGet =
        isModerationAdminUsers &&
        request.method === "GET";

      const isAdminUserDossierGet =
        isModerationAdminUserDossier &&
        request.method === "GET";

      const isAdminReportsGet =
        isModerationAdminReports &&
        request.method === "GET";

      const isAdminGuardCasesGet =
        isModerationAdminGuardCases && request.method === "GET";

      const isAdminMessagesGet =
        isModerationAdminMessages &&
        request.method === "GET";

      const isAdminGroupsGet =
        (isModerationAdminGroups || isModerationAdminGroupMessages) &&
        request.method === "GET";

      const isAdminAttachmentGet =
        isModerationAdminAttachment &&
        request.method === "GET";

      const isStoryGet = (isStoryCollection || isStoryMedia) && request.method === "GET";
      const isStoryPost = (isStoryCollection || isStoryMedia || isStoryReactions) &&
        request.method === "POST";
      const isStoryRecoveryPut = isStoryRecovery && request.method === "PUT";
      const isStoryDelete = isStoryItem && request.method === "DELETE";

      if (
        !isAdminDashboardGet &&
        !isAdminBroadcastsGet &&
        !isBroadcastsGet &&
        !isBroadcastAttachmentGet &&
        !isAdminUsersGet &&
        !isAdminUserDossierGet &&
        !isAdminReportsGet &&
        !isAdminGuardCasesGet &&
        !isAdminMessagesGet &&
        !isAdminGroupsGet &&
        !isAdminAttachmentGet &&
        !isStoryGet &&
        !isStoryPost &&
        !isStoryRecoveryPut &&
        !isStoryDelete &&
        request.method !== "POST"
      ) {
        return new Response("Method Not Allowed", {
          status: 405,
          headers: {
            Allow: isStoryRoute
              ? (isStoryRecovery ? "PUT" :
                  isStoryCollection || isStoryMedia ? "GET, POST" :
                  isStoryReactions ? "POST" : "DELETE")
              : isModerationAdminBroadcasts
              ? "GET, POST"
              : (
                  isModerationAdminDashboard ||
                  isModerationBroadcasts ||
                  isModerationBroadcastAttachment ||
                  isModerationAdminUsers ||
                  isModerationAdminUserDossier ||
                  isModerationAdminReports ||
                  isModerationAdminGuardCases ||
                  isModerationAdminMessages ||
                  isModerationAdminGroups ||
                  isModerationAdminGroupMessages ||
                  isModerationAdminAttachment ||
                  isStoryRoute
                )
                ? "GET"
                : "POST",
          },
        });
      }

      const id = env.MODERATION.idFromName("global");
      const stub = env.MODERATION.get(id);

      return stub.fetch(request);
    }

    if (url.pathname !== "/v1/connect") {
      return new Response("Not Found", {
        status: 404,
      });
    }

    const peer = (url.searchParams.get("peer") || "").trim().toLowerCase();
    if (!validRelayPeer(peer)) return new Response("Invalid peer",{status:400});
    const stub = peerRoom(env, peer);

    return stub.fetch(request);
  },
};
