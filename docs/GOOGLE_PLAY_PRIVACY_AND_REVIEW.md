# Stellar ECC — Google Play privacy and review preparation

Internal preparation document for the account-deletion and privacy-policy work.
It is not a submitted Play Console declaration. The developer must confirm the
production configuration and complete the Play Console forms before release.

## Data inventory from the current repository

| Data area | Evidence in the code/service | Play Console review needed |
| --- | --- | --- |
| Presence and operations | Authenticated server connection times, device/registration IDs, client platform and version, registration date, plus aggregate delivery and call outcome counts | Disclose moderator access and heartbeat behavior. Review retention (30 days for presence and moderator actions, 24 hours of aggregate client metrics plus hourly cleanup) and account deletion. Registration date stays with the account. |
| Account identifiers | Nickname and public Signal identity/pre-key bundle in Directory | Select the closest account identifier / other user ID category; confirm whether nickname is treated as personal data in the app’s regions. |
| Profile media | Optional profile photo stored by Directory; local encrypted profile-photo cache | Confirm the photo data type, purpose, and whether profile photos are considered public/shared. |
| Messages and attachments | Local encrypted app database; relay stores temporary encrypted envelopes; moderator inbox stores report/moderation messages and attachment metadata | Inspect every message/attachment path and SDK behavior; distinguish local-only chat content from content intentionally sent in reports. |
| Stories | Story media in R2, expiry, owner, audience, wrapped keys and reactions in the moderation Durable Object | Confirm exact collected/shared categories and deletion/expiry configuration. |
| Push notifications | Firebase Cloud Messaging token is registered against the account; push payload is a wake-up event | Confirm the Firebase project configuration and provider declarations; include the token/device identifier as required by the current form. |
| Calls and networking | Relay signaling and call setup use account identifiers and network services | Inspect production TURN/WebRTC configuration and provider logs before answering location, diagnostics, or device identifiers. |
| Optional local checks | After opt-in the device requests two fixed signed lists from the Vulcan Worker. Domain and file hash comparisons run locally. | Review network metadata, hosting logs and retention with the operator. No message, clicked URL, conversation ID or file hash is submitted to the list service. |
| Security and moderation | Guard cases/audit data and reports may remain for safety review | Confirm retention, access, lawful basis, and the exact duration used in production. |

Before submitting Data safety, verify the release APK/AAB’s complete SDK list,
Firebase configuration, Android permissions, Cloudflare logging settings, TURN
provider, R2 lifecycle, and production TTLs. The repository alone cannot confirm
all provider-side collection or retention. Do not select “no data collected” or
“no data shared” solely because message contents are encrypted.

## Privacy notice for review before distribution

You can turn on local checks in Security Center. Stellar periodically downloads signed lists from Vulcan and I-WORKS Cyber Intelligence Lab while the app is in use. The service can observe network information such as your IP address and request time. Comparisons use the lists stored on your device. Turning checks off stops new list requests. Public lists may remain cached until you reset the identity or clear app data. Opening a link contacts the destination through your browser. Reporting content to moderators is a separate action.

Confirm this notice in the published policy and review the actual hosting configuration before public distribution.

## Deletion answers to prepare

- Account deletion is available from **Settings → Delete account**.
- The public request resource is `https://stellarecc.com/delete-account.html`.
- The deletion request mechanism covers account data; it cannot erase messages
  already delivered to other users’ devices.
- A minimal one-way hash of the former public identity is retained while
  Stellar operates so an old recovery identity cannot silently recreate the
  deleted account. It is not the private key and cannot derive it; it is retained only as a
  one-way identifier to block re-registration. Reports naming the account as a target may
  remain for safety and abuse review.
- Other offline devices clear their local account data only after they reconnect
  and verify the deletion; a physically offline device cannot be remotely
  wiped. Copies already delivered to other people’s devices are outside
  Stellar’s control.
- One-time web request code: expires after 15 minutes, limited to five attempts,
  and removed after use or expiry.
- Set the account-deletion web URL in the corresponding Play Console field and
  answer the Data safety deletion questions only after confirming production
  behavior.

## Age and content rating

Google Play generates the IARC content rating from the developer’s answers to
the Play Console questionnaire. Do not assign a numeric rating from this source
file. The owner should answer using the current production build, including
messaging, user-generated Stories, reports/moderation, calls, and any content
that users can share. Review the target-audience selection separately; selecting
children as a target audience can trigger additional Families requirements.

## Google reviewer guide

1. Install the current review build and create a test account with a new
   nickname; Stellar does not use email/password sign-in.
2. Start with text chat. Grant contacts, notifications, camera or microphone
   access only when testing the feature that requests it.
3. Check one-to-one and group chat, profile photo, voice/video calls, Stories,
   notification behavior, Settings → Privacy Policy, and Settings → Delete
   account.
4. For deletion, create the website code in Settings and submit its request ID
   and one-time code at the public deletion URL. The code expires after
   15 minutes. A successful result should show a completion confirmation.
5. If account creation or network service is unavailable in the review region,
   contact `support@stellarecc.com` and provide the current review build details.

Do not put real user credentials, private identity keys, recovery passphrases,
Cloudflare secrets, or moderator credentials in this document or the APK.

## Production prerequisites

Before deploying the backend, configure the same fresh random
`ACCOUNT_DELETION_SECRET` (at least 32 characters) in the Directory and Relay
Cloudflare Workers’ secret stores. Do not put it in `wrangler.jsonc`, the app,
the website, or GitHub. The Directory Worker has a service binding named
`ACCOUNT_DELETION_RELAY`; deployment workflows must deploy the Directory and
Relay implementations together. Verify the service binding and secret in a
staging environment before enabling the public page.

Google references:

- [Account deletion requirements](https://support.google.com/googleplay/android-developer/answer/13327111)
- [User Data policy](https://support.google.com/googleplay/android-developer/answer/10144311)
- [Data safety form](https://support.google.com/googleplay/android-developer/answer/10787469)
- [Content ratings](https://support.google.com/googleplay/android-developer/answer/9898843)
