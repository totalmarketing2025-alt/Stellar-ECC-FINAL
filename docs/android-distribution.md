# Android distribution

The direct release uses package `ecc.stellar.app`, Android 8.0+ and the original Stellar ECC signing certificate. The certificate SHA-256 is `0149d51958c64c81acd1cf35e4ef62f17fbf9bfabb98cf90d3dd45d369c1a665`. Keep private key material in the existing release secrets.

## Findings on 28 December 2026

* The published 0.1.16+56 APK is 134,186,402 bytes. SHA-256 is `233038fe5cd82fe5f93837d5ae40d021fefa877a36a58f621da346fcde519e94`. The signed GitHub release, its checksum file and the website agree. A byte range request returned 206 and the exact bytes. GitHub supplies the final APK MIME type and attachment filename.
* Official versions +51, +55 and +56 share the same signer. A separate debug build with the same package ID had another signer. Android rejects updates between such builds. Future debug builds display **Stellar TEST**. Reserve them for clean test devices. Keep them out of the release channel.
* [Emulator results](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52302221466) cover clean installation, launcher process checks, and +55 to +56 replacement without changing the UID on API 29, 30, 31, 33, 34, 35 and 36. No user conversations were used. This does not test message migration, account recovery, browser downloads, Play Protect decisions, or manufacturer restrictions.
* The direct APK keeps the optional overlay for edge lighting and full-screen intents for calls. Play builds remove the overlay. No broad READ_MEDIA permissions were present. No specific Google block was reproduced.

## Release process

1. Update pubspec.yaml with a new versionCode above the highest published Android build. Review the release on main. Run **Play Store Android Release** with the exact version. Leave publish off for a rehearsal. A push never signs or publishes an Android release.
2. The workflow validates the previous release and tests the checkout before accessing the original key. The APK validator checks its identity, v2 signature, permission list, ABI payloads and native alignment. It generates android-release.json from the verified file. Unexpected permissions stop publication for review.
3. The installation matrix uses disposable GitHub-hosted emulators with read-only access and no signing secrets. Publication requires all seven jobs, unchanged baseline, a new tag and explicit publish input. The workflow publishes the APK, checksum and release metadata to GitHub. It never submits the AAB to Google Play.
4. The website consumes verified Android release metadata. Check the public download page, APK checksum and an HTTP byte range after rollout. Also confirm Play App Signing uses the intended app signing certificate before treating Play and direct builds as interchangeable.

## Support

For a failed update, keep the installed app and its data. Record Android version, device model, source, old and new app versions and the exact error without personal data. A different signing identity needs an explicit migration or recovery plan. Do not advise uninstalling, disabling Play Protect or bypassing an administrator restriction. For an explicit harmful-app classification, verify the exact APK digest and use the official Google review channel.
