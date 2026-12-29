# Stellar 0.2.0+57 security pilot

Use isolated test accounts on this branch. Existing public builds use a different call format. Use the pilot on **both ends** and on **every member** of a group call. There is no automatic fallback to unencrypted signaling. An old client may display a wake notification without completing a call. Plan a coordinated migration and explicit version messaging before release. Keep existing installs and backups intact.

## Contact verification

Open Security Center and select a direct conversation, or open a contact profile and choose the safety number. Compare all 60 digits in person or via an independently trusted channel. Android can scan the other person's QR. Windows uses manual comparison. A check applies locally. To verify both ends, perform the comparison on both devices.

The number and directional QR use the Dart Signal library and both public identity keys, canonical Stellar nicknames and device IDs. There is no cross-app interoperability claim. Checking a current key is an explicit Directory lookup and checks the signed prekey. A directory result alone never earns verified status. First use still relies on local pinning. There is no independently auditable key directory or proactive polling for changes.

An observed mismatch records a candidate separately, clears the verification mark and pauses new pairwise sends, pending relay submissions to that contact and new call signaling. Recompare the new code via a trusted channel. Confirmation rejects a stale snapshot and clears the old pairwise session on key replacement. Old ciphertext cannot be re-encrypted by the relay. Data already delivered or in flight cannot be recalled. Group membership, Sender Keys, history sharing and backup policy are separate.

## Calls and metadata

V2 carries the signed call payload inside a pairwise Signal message, including offers, answers, ICE and group mesh control messages. The clients check signatures against their local pins. An Android background worker can hand a verified group invitation to the foreground through SQLCipher. Access expires after 45 seconds and cleanup runs on open and during sweeping.

Security Center has an optional TURN-only mode for new calls. It requires authenticated TURN endpoints and rejects non-relay candidates. Test a Wi-Fi/mobile switch, reconnect and TURN failure before relying on it. A relay operator still observes network addresses. Enabling this mode may increase latency or prevent a call.

The separate push wake omits the chat ID. The relay still processes sender and recipient, call ID, kind, event, timing and group wake information. Routing metadata, traffic size and timing remain observable. This is not Sealed Sender. App diagnostics use debug-only fixed event codes. Android provides redacted public call notifications and hides the caller on the native locked incoming screen. Check OS settings, Telecom, Flutter lock-screen behavior and third-party SDK diagnostics independently. Review ML Kit data disclosures before release. Scanning is optional and does not submit a QR for a server-side comparison.

## Required checks before wider use

- Test an upgrade from +56, database migration, restart, lock and account reset. Preserve the installed signing identity. Never uninstall a production app to install a debug build.
- Use two phones and Windows for QR, manual comparison, wrong contact, camera denial, changed identity, suspended send and re-verification. Verify old queued traffic after replacement.
- Test voice/video, group invitation and upgrade with three or four devices, including locked, killed and background app states. Exercise out-of-order delivery, concurrent foreground and background messages and reconnection.
- Confirm TURN-only behavior on real Android and Windows networks with relay selected, missing credentials and TURN loss. Review redaction of notifications and production logs.
- Review native dependency alignment, camera permission, SDK disclosures and distribution signatures. Arrange independent review of the clients and deployed services before a security parity claim.

Run the local suite described in [TESTING.md](../TESTING.md). The live registration test writes to production and is excluded from routine checks.
