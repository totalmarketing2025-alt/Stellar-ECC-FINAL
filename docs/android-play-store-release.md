# Stellar Android release procedure

For new builds follow [Android distribution](android-distribution.md). The one-time push trigger for +56 has been retired. The production workflow now accepts only a manual run on main with a fresh versionCode.

## Published baseline

The signed direct-install release is `ecc.stellar.app` version `0.1.16+56`, minimum SDK 26 and target SDK 36. The original +55 integration checks are in the [integration audit](stellar-vulcan-audit-0.1.16.md). The [seven Android test jobs](https://github.com/totalmarketing2025-alt/Stellar-ECC-FINAL/actions/runs/52302317198) verified clean installation and a +55 to +56 update. The separate manual **Signed APK install and upgrade** test replays this historical pair. Runs called by the release workflow use the latest published build and the exact new artifact.

## Subsequent releases

Use **Actions → Play Store Android Release → Run workflow** on main with the exact pubspec.yaml version including its build number. Keep **publish** off for testing. Signed APK and checksum files are archived with verified android-release.json under **stellar-playstore-release**. The Play AAB is checked and archived separately under **stellar-play-bundle**. A successful manual publish creates a new GitHub release only after all installation jobs pass.

The [website sync](https://github.com/totalmarketing2025-alt/Stellar-ecc-website/actions/workflows/sync-android.yml) independently checks the public release daily at 04:23 UTC or on manual dispatch. It verifies the release job, package, signature, version, SDK, byte count, alignment and checksums before updating all six locales. The [download center](https://www.stellarecc.com/download) also lists the signing fingerprint and supports local checksum comparison. The [stable APK link](https://www.stellarecc.com/android/stellar.apk) redirects to the current version on GitHub Releases. Never store a temporary signed asset URL. Google Play submission and identity verification are separate account operations.

Use the existing four GitHub Actions secrets STELLAR_RELEASE_KEYSTORE_BASE64, STELLAR_RELEASE_STORE_PASSWORD, STELLAR_RELEASE_KEY_ALIAS and STELLAR_RELEASE_KEY_PASSWORD. Never put values in a PR, console log or chat. Stop on any signing mismatch. Do not generate a new production key. The reference certificate here belongs to the direct APK. Confirm the Play app signing certificate separately in Play Console for Play-installed updates.

If a candidate fails, withhold distribution and keep the last published build. Fix forward using a higher version code for devices already upgraded. Never replace the existing APK under the same public tag.
