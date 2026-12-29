# Stellar 0.2.0+57 security pilot

Use isolated test accounts. Keep production installs and existing backups intact.

## Encrypted call compatibility

Only clients that understand encrypted V2 signaling can exchange calls. The installed 0.1.16 client cannot process V2. To keep calling, update and open Stellar at each endpoint, including all members of a group call. A contact with a legacy app can still use ordinary chat. No caller sends a V1 offer as a fallback, and an incoming V1 frame cannot start a session.

The existing directory bundle carries a Signal identity signature covering the normalized account, device, registration, identity, V2 support and UTC day. The statement expires after 30 UTC days, with one day of forward clock tolerance. Registration, startup and prekey updates publish the statement. The foreground app retries missed publication after reconnect and renews during long sessions. A dormant client may need to reopen the app. A recent statement is evidence of compatibility, not proof of live reachability. It does not grant verified status. Directory lookups and the coarse issue day are visible to the directory service.

Before ringback, microphone or camera capture, call history or invitations, the initiating client checks each peer's signed statement and identity pin, even when a chat session already exists. Missing support prompts an update. A malformed, expired or unavailable result stops the attempt with retry guidance. A key change requires manual re-verification. Adding a participant checks compatibility before creating the new group. A changed roster aborts setup.

### Rollout order

1. Validate and deploy the backward-compatible Relay Worker first. It forwards an optional V2 wake marker for Android. Older clients still receive the prior wake shape for legacy traffic. The marker only controls native presentation. Flutter requires the encrypted, signed offer before a call can be answered.
2. Verify a real Android background call after that change. An old relay omits the marker, preventing the new direct-call push from ringing on a sleeping device. On Windows and in the foreground the encrypted offer remains authoritative.
3. Distribute signed updates together for Android and Windows. Test new-to-new, old-to-new, new-to-old and mixed groups. Old callers cannot be given a new explanatory screen without updating their installed code and may experience a timeout. A prior debug build labeled +57 without compatibility checks should also be replaced.
4. For rollback keep the compatible relay deployed. Stop distribution of the affected client and issue a corrective update. Never enable plaintext fallback.

### Verify the active Relay

For the production Worker, keep the Cloudflare production branch set to
`main`. The command for other branches must only upload a version
(`npx wrangler versions upload`). Using `wrangler deploy` for a test branch
replaces the Worker serving all users. Keep the production command separate.

1. Read the Worker version ID and Git tag in the successful Relay Deploy job.
   Check that the latest deployment routes 100% to that exact ID.
2. Under `backend/cloudflare-relay`, run
   `node scripts/verify-relay.mjs health "$VERSION" "$TAG"` with those values.
   It requires four fresh replies, numeric V2, the expected Worker ID and tag,
   and all wake configuration flags. HTTP 200 alone is insufficient.
3. After pushing a test branch, check the Cloudflare build and repeat step 2.
   A preview upload must leave the active ID unchanged. A mismatch blocks
   rollout until the production version and deployment history are reconciled.
4. Confirm a signed invite wakes a locked Android test phone. A health check
   cannot establish push delivery, successful TURN media or device permissions.

## Contact verification

Open Security Center and select a direct conversation, or open a contact profile and choose the safety number. Compare all 60 digits in person or via an independently trusted channel. Android can scan the other person's QR. Windows uses manual comparison. A check applies locally. To verify both ends, perform the comparison on both devices.

The number and directional QR use the Dart Signal library and both public identity keys, canonical Stellar nicknames and device IDs. There is no cross-app interoperability claim. Checking a current key is an explicit Directory lookup and checks the signed prekey. A directory result alone never earns verified status. First use still relies on local pinning. There is no independently auditable key directory or proactive polling for changes.

An observed mismatch records a candidate separately, clears the verification mark and pauses new pairwise sends, pending relay submissions to that contact and new call signaling. Recompare the new code via a trusted channel. Confirmation rejects a stale snapshot and clears the old pairwise session on key replacement. Old ciphertext cannot be re-encrypted by the relay. Data already delivered or in flight cannot be recalled. Group membership, Sender Keys, history sharing and backup policy are separate.

## Calls and metadata

V2 carries the signed call payload inside a pairwise Signal message, including offers, answers, ICE and group mesh control messages. The clients check signatures against their local pins. An Android background worker can hand a verified group invitation to the foreground through SQLCipher. Access expires after 45 seconds and cleanup runs on open and during sweeping.

Security Center has an optional TURN-only mode for new calls. It requires authenticated TURN endpoints and rejects non-relay candidates. Test a Wi-Fi/mobile switch, reconnect and TURN failure before relying on it. A relay operator still observes network addresses. Enabling this mode may increase latency or prevent a call.

The separate push wake omits the chat ID. The relay still processes sender and recipient, call ID, kind, event, timing and group wake information. Routing metadata, traffic size and timing remain observable. This is not Sealed Sender. App diagnostics use debug-only fixed event codes. Android provides redacted public call notifications and hides the caller on the native locked incoming screen. Check OS settings, Telecom, Flutter lock-screen behavior and third-party SDK diagnostics independently. Review ML Kit data disclosures before release. Scanning is optional and does not submit a QR for a server-side comparison.

## Blocking and queued messages

Block a contact while offline and again during an attachment upload. A pending
direct envelope must stay local while blocked, including after reconnection.
Unblocking permits a retry within the original deadline. Confirming a replacement
key retires the previous queue and requires an explicit resend. Check that a
group call with any blocked participant or unresolved key change is rejected.
Existing group chat membership is preserved.

## Required checks before wider use

- Test an upgrade from +56, database migration, restart, lock and account reset. Preserve the installed signing identity. Never uninstall a production app to install a debug build.
- Use two phones and Windows for QR, manual comparison, wrong contact, camera denial, changed identity, suspended send and re-verification. Verify old queued traffic after replacement.
- Test voice/video, group invitation and upgrade with three or four devices, including locked, killed and background app states. Exercise out-of-order delivery, concurrent foreground and background messages and reconnection.
- Confirm TURN-only behavior on real Android and Windows networks with relay selected, missing credentials and TURN loss. Review redaction of notifications and production logs.
- Review native dependency alignment, camera permission, SDK disclosures and distribution signatures. Arrange independent review of the clients and deployed services before a security parity claim.

Run the local suite described in [TESTING.md](../TESTING.md). The live registration test writes to production and is excluded from routine checks.
