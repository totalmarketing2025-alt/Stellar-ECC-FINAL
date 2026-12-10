# STELLAR Guard — server-side theft automation and deletion checks

## Automatic theft processing

When `GUARD_THEFT_AUTO_APPROVAL=true`, the Directory handles a valid signed theft submission itself; the Windows Moderator app does not need to be open.

1. The requester proves the report with the registered Signal identity key and passes the existing Guard rate limits and validation.
2. Directory verifies the new case audit and confirms that the exact nine-digit code still maps to the same active target identity.
3. In one transaction, Directory records the automatic approval, writes the revocation tombstone, removes the target profile/photo/push registration, and creates an idempotent Relay-cleanup outbox item.
4. Directory calls Relay to remove queued messages and send receipts, close the active socket, and deny further sends. If Relay is unavailable, a Durable Object alarm retries the same cleanup with backoff; a retry does not re-approve the case or append another audit event.
5. The target device signs a one-time status challenge with its old Signal identity; when Directory confirms revocation, the client wipes local messages, keys and identity and returns to the welcome screen. Offline devices retry on resume and while the application is running.
6. Unknown codes and cases whose audit or target identity cannot be verified remain pending for Moderator review. Non-theft reports keep the existing review flow.

A nine-digit Guard code identifies an account; it is not evidence that theft occurred. A matching signed report is therefore an irreversible automatic action, and tests must use disposable identities.

## Required configuration — never put secrets in an APK

- Keep `GUARD_THEFT_AUTO_APPROVAL=true` in the Directory Worker configuration.
- Keep the existing `GUARD_RELAY` service binding pointing to the Relay Worker.
- Set the same `GUARD_MODERATOR_ACTION_SECRET` (at least 32 characters) in both Directory and Relay Workers. It must differ from `GUARD_REVIEW_SECRET`, `RELAY_SHARED_SECRET`, and `GUARD_MIGRATION_SECRET`.
- Keep `GUARD_REVIEW_SECRET` configured for Moderator case listing/details and `DIRECTORY_URL` configured in the Relay Worker.
- Put secrets in Cloudflare Worker secret storage, not in `wrangler.jsonc`, git or Flutter environment variables. If Relay cleanup configuration is missing, Directory still revokes the profile and keeps cleanup in the retry outbox.
- Do not rerun the secret activation workflow casually; it rotates both action secrets.

## Test and launch order

1. Review the Directory, Relay and Flutter CI results before merging. Never test profile removal against a real account.
2. Confirm the automation flag and existing Worker secrets/bindings are present in the production deployment.
3. On disposable identities, submit a matching theft report with the Moderator closed. Confirm Directory immediately revokes the profile, stores exactly one automatic decision audit event, and Relay cleanup completes.
4. Simulate Relay unavailability. Confirm the profile stays revoked and Relay cleanup retries after the Durable Object alarm; repeated submissions must not duplicate deletion or audit events.
5. Submit an unknown code, an inactive/changed target, and other report reasons. Unknown or unverifiable theft cases must remain for Moderator review; other reasons must follow their existing review flow.
6. Confirm a revoked device reconciles after reconnecting. Network errors must never cause a local wipe.

## Scope and retention

Automatic deletion removes the active Directory profile, profile photo and push registrations; Relay cleanup removes queued messages/receipts and closes the connection. Guard case and immutable audit history remain for accountable moderation. Messages or media already delivered to other devices cannot be remotely erased.

Revoked nicknames and Guard codes stay reserved so an old identity cannot be silently recreated or assigned to another user. A return to the welcome screen starts a new identity; the prior nickname cannot be reclaimed by an automatic registration retry.
