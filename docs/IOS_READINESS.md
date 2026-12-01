# Stellar ECC iOS readiness

## Current status

The Flutter application shares its Dart UI, Signal protocol, relay, and local
data layer across Android and iOS. The repository contains selected iOS Runner
resources, but not a complete checked-in Xcode project. The
`feature/ios-platform` branch generates the missing project files during its
macOS CI build. The latest recorded simulator build and SQLCipher startup
smoke test passed; no physical-iPhone validation or signed release is recorded.

## Shared capabilities to validate on iPhone

- Onboarding, encrypted 1:1 chats, attachment transfers, delivery/read states,
  and expiry behavior.
- Voice recording and media picking through the existing Flutter plugins.
- Foreground 1:1 and group audio/video using WebRTC.
- Face ID app lock, Keychain storage, app-switcher privacy blur, and local wipe.

The iOS client now has a generic, localized local-notification fallback for
message wake-ups. It does not expose sender names or message text. Tapping the
alert opens the inbox and routes through the app PIN when the app is locked.
Expired message/media cleanup is also run immediately when the app resumes.
Outgoing ringback and foreground incoming-call ringing use a local audio
fallback. These code paths still need a physical-device check.

Incoming direct and group calls now have native PushKit/CallKit handling. The
relay can send signed APNs VoIP pushes alongside the existing FCM wake path;
VoIP tokens are bound to the same Signal identity proof used for FCM tokens.
The iOS share extension stages files and links in the shared App Group for the
existing encrypted conversation picker. The CI setup generates and embeds the
extension target after CocoaPods setup.

The iOS Runner already declares camera, microphone, photo library, Face ID,
and contacts usage descriptions. These do not replace runtime permission and
device testing.

## External setup and remaining validation

1. Register bundle ID `ecc.stellar.app` in the Firebase project and replace the
   placeholder values in `lib/app/firebase_options.dart` and
   `ios/Runner/GoogleService-Info.plist`. Configure the Xcode Push Notifications
   capability and APNs credentials before testing FCM on a real device. Without
   that Firebase/APNs setup, remote notification
   delivery cannot be validated. iOS background wake delivery is controlled by
   APNs and may be delayed or omitted by the operating system.
2. Register both bundle identifiers in Apple Developer: `ecc.stellar.app` and
   `ecc.stellar.app.share`. Enable Push Notifications for the app and create
   the `group.ecc.stellar.app` App Group for both targets. The share extension
   uses that group to pass staged files and links into Stellar. The app and
   extension provisioning profiles must include the matching capabilities.
3. Configure the relay Worker secrets `APNS_TEAM_ID`, `APNS_KEY_ID`,
   `APNS_AUTH_KEY` (the APNs `.p8` private key), and `IOS_BUNDLE_ID` set to
   `ecc.stellar.app`. APNs VoIP delivery uses the sandbox host for Debug token
   registrations and production for Release/TestFlight tokens. FCM remains the
   fallback and Android push path. No production key is stored in this repo.
4. The native PushKit/CallKit and share-extension code has not yet been built
   on macOS or exercised on an iPhone. A simulator cannot validate delivery
   from Apple Push or real CallKit lock-screen presentation.
5. iOS runs expiry cleanup at startup and on app resume. There is no iOS
   `BGTaskScheduler` registration, so secure filesystem cleanup cannot be
   guaranteed while the app is suspended. UI and read paths must continue to
   treat expired content as unavailable.
6. Wanted Mode on iOS is a limited protected-data lock response. When enabled,
   UIKit's `protectedDataWillBecomeUnavailable` notification records a local
   pending challenge. On the next app activation, Stellar keeps its privacy
   blur in place until it routes to the app PIN screen; the valid PIN clears
   that marker. Enabling requires an iPhone device passcode. iOS does not
   provide continuous USB, Wi-Fi, Bluetooth, or battery monitoring, nor a
   reliable background countdown or unattended wipe while the app is
   suspended. The iOS UI must state these limits and label any erase control as
   an explicit, user-triggered local wipe.
7. The SQLCipher smoke test passed on the iOS simulator. Confirm
   `PRAGMA cipher_version` on a physical iPhone as well. Debug and Release
   xcconfigs select the SQLCipher framework because Firebase Messaging may
   also link regular SQLite.

## Build and verification

On macOS with Xcode and Flutter 3.27.4:

```sh
bash tool/prepare_ios_project.sh
flutter pub get
flutter gen-l10n
cd ios && pod install
cd .. && ruby tool/configure_ios_share_extension.rb
flutter analyze
flutter test
flutter build ios --simulator --no-codesign
flutter test integration_test/ios_sqlcipher_smoke_test.dart -d <iPhone-simulator-id>
```

GitHub Actions also builds the iOS simulator app and runs the SQLCipher smoke
test on macOS. Android APK and Windows release builds remain separate CI checks
on this branch so shared Dart changes are covered before any merge.

## Release prerequisites

- A valid Apple Developer Team, signing certificate, provisioning profile, and
  App Store Connect record for `ecc.stellar.app` and
  `ecc.stellar.app.share`, with Push Notifications and App Group enabled.
- Production APNs `.p8` key and Firebase registration for the iOS app, plus the
  four relay Worker APNs variables listed above.
- Physical-device checks for permission denial/recovery, audio route changes,
  foreground/background/locked call behavior, push delivery, attachment sizes,
  SQLCipher startup, local wipe, and VoiceOver/layout behavior.
