# Play bundle review notes

Use the release bundle from a separate `flutter build appbundle --release` invocation.
For debug QA use `ORG_GRADLE_PROJECT_stellarPlay=true flutter build apk --debug`.
The separately assembled website APK retains optional Edge Lighting.

## Suggested Play Console text

**Full-screen intent — incoming voice and video calls**

Stellar is a messaging and calling app. When a call arrives while the device is locked, the user can answer or decline immediately. If full-screen access is unavailable, the app uses a standard call notification subject to notification settings. Full-screen access is optional and can be managed from Settings → Calls. This permission is not used for chats, stories, ads or announcements.

**Foreground service — special use, Wanted Mode**

The user explicitly enables local device protection. While enabled, a persistent notification indicates monitoring. USB, Bluetooth, network and power changes can initiate a time-limited PIN challenge. Missing the deadline can erase local Stellar data when alerts are allowed. Delaying or interrupting this service could miss the event or prevent a timely warning. This feature does not pair with or transfer data to an external accessory. The user can turn monitoring off in the app.

Record the actual Play build on a disposable test profile. Demonstrate enabling monitoring, the persistent notification, an event, completing the PIN prompt in time and disabling monitoring. Hide the PIN. Provide the video link and explanation for review, and verify the full-screen declaration separately. These notes do not submit either form or guarantee approval.

## Acceptance checks

- Inspect the merged Play artifact for absence of READ_MEDIA_IMAGES, READ_MEDIA_VIDEO, READ_MEDIA_AUDIO, SYSTEM_ALERT_WINDOW and FOREGROUND_SERVICE_CONNECTED_DEVICE. Verify SPECIAL_USE and the Wanted service subtype. Test picking a photo, video and audio file with no library permission.
- On Android 14+, deny full-screen access and verify a standard call notification. Enable access explicitly and receive a locked-screen call. No outgoing call should open special access settings.
- From a direct chat open the other profile, block it, restart and check Settings → Blocked users. Verify no new direct messages, rings (including cold start), stories or new story audience selection. Unblock and send a fresh message. Existing history remains. Blocks are local to the account on this installation. Shared groups are not removed.
- Long-press a received message or tap the flag on another user's story. Cancel first, then submit a test report with a reason. Verify the target, item ID and notes in the existing report queue. The report action attaches no message body or media.
