# Stellar Android Play Store release

Google Play release packages are built by the manually triggered
`Play Store Android Release` workflow. It produces a signed Android App Bundle
(`.aab`) for Play Console and a signed APK for direct installation. The release
keystore is never committed to the repository or uploaded as a build artifact.

## Signing key

Use the existing upload keystore if Stellar already has a Play Console listing.
For a first Play Store release, create and securely back up a new upload
keystore. Losing the upload key can block future updates unless the upload key
is reset in Play Console. Never commit the keystore or put its passwords in
source files.

Create a JKS upload key on a trusted computer:

```sh
keytool -genkeypair -v \
  -keystore stellar-upload-keystore.jks \
  -storetype JKS \
  -alias stellar_ecc \
  -keyalg RSA \
  -keysize 2048 \
  -validity 10000
```

Add these repository secrets under **Settings → Secrets and variables →
Actions**:

| Secret | Value |
| --- | --- |
| `STELLAR_RELEASE_KEYSTORE_BASE64` | Base64-encoded JKS keystore file |
| `STELLAR_RELEASE_STORE_PASSWORD` | Keystore password |
| `STELLAR_RELEASE_KEY_ALIAS` | `stellar_ecc` (or the existing key alias) |
| `STELLAR_RELEASE_KEY_PASSWORD` | Private-key password |

Encode the file as one line on Linux/macOS with:

```sh
base64 -w 0 stellar-upload-keystore.jks
```

On macOS, use `base64 < stellar-upload-keystore.jks | tr -d '\n'` instead.

Then open **Actions → Play Store Android Release → Run workflow**. The run
checks tests, builds the signed `.aab` and `.apk`, verifies both signatures,
and publishes them as the `stellar-playstore-release` workflow artifact.

The current Android package id is `ecc.stellar.app`, target API is 36, and
the app version is `0.1.4+32` (version code `32`, from `pubspec.yaml`). Increase
the version code before each subsequent Play Store submission. The first
release should enroll in Play App Signing and use this keystore as the upload
key.
