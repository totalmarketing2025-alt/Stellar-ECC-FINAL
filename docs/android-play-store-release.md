# Stellar Android release procedure

The direct-install candidate is `ecc.stellar.app` version `0.1.16+56`, min SDK 26, target SDK 36. The source of truth is `pubspec.yaml`. The +55 reference APK and acceptance checks are recorded in the [integration audit](stellar-vulcan-audit-0.1.16.md).

## Approved Android candidate

- Only the reviewed push to main changing pubspec.yaml from the exact pre-merge base with the explicit +56 signing marker can start the automated signing job. Use the latest green PR head and recheck the base. Any change of base requires a new review.
- That path signs the direct APK only. The workflow runs tests again, checks Play debug permissions and native libraries, runs Android policy tests, verifies the upload certificate, builds the release and checks its APK signature, application ID, version and digest.
- Download the **stellar-playstore-release** artifact from this exact run of **Play Store Android Release**. It contains app-release.apk and app-release.apk.sha256 for seven days. Actions artifacts can be downloaded by users with access to the run. Never include secrets, test identities or the keystore.
- Verify the hash using `sha256sum -c app-release.apk.sha256` and verify the embedded certificate using `apksigner verify --verbose --print-certs app-release.apk`. Compare it with the public certificate in the audit. Verify metadata with `aapt2 dump badging app-release.apk`. Keep the main SHA, run URL, APK SHA-256, version and result together.
- Test a clean install and a signed upgrade from +55 on disposable profiles before public distribution. Do not uninstall an existing user installation to work around a failed upgrade.

## Subsequent releases

Use **Actions → Play Store Android Release → Run workflow** on main with the exact version including its build number. Keep **publish** off for testing. Manual dispatch additionally builds the Play AAB, checks the bundle and archives it separately under **stellar-play-bundle**. Explicit publication creates a new GitHub release for the APK and checksum. It must never overwrite a version already distributed. There is no Play Console submission or website update in this workflow.

Use the existing four GitHub Actions secrets STELLAR_RELEASE_KEYSTORE_BASE64, STELLAR_RELEASE_STORE_PASSWORD, STELLAR_RELEASE_KEY_ALIAS and STELLAR_RELEASE_KEY_PASSWORD. Never put values in a PR, console log or chat. Stop on any signing mismatch. Do not generate a new production key. The reference certificate here belongs to the direct APK. Confirm the Play app signing certificate separately in Play Console for Play-installed updates.

If a candidate fails, withhold distribution and keep the last published build. Fix forward using a higher version code for devices already upgraded. Never replace the existing APK under the same public tag.
