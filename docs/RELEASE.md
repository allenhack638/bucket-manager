# Release Guide

## Prerequisites

- Xcode command line tools with Swift 6.
- A **Developer ID Application** certificate in the login Keychain.
- A notarytool keychain profile:

```bash
xcrun notarytool store-credentials "bucket-manager-notary" \
  --apple-id "you@example.com" \
  --team-id "TEAMID" \
  --password "app-specific-password"
```

## Build and sign

```bash
VERSION=1.0.0 BUILD_NUMBER=60 \
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
./make-app.sh release
```

The script signs the bundle with the hardened runtime and a secure timestamp,
then runs `codesign --verify --strict`. Local builds use ad-hoc signing with the
same Hardened Runtime when `CODESIGN_IDENTITY` is omitted.

## Notarize

```bash
ditto -c -k --keepParent "build/Bucket Manager.app" "build/BucketManager.zip"
xcrun notarytool submit "build/BucketManager.zip" \
  --keychain-profile "bucket-manager-notary" \
  --wait
xcrun stapler staple "build/Bucket Manager.app"
spctl -a -vv "build/Bucket Manager.app"
```

Distribute the stapled `.app` or a DMG created from it. Keep the version in
`CHANGELOG.md` aligned with `CFBundleShortVersionString`.


## GitHub release

The tag-driven `Release` workflow (push a `macos-vX.Y.Z` tag) builds the app,
signs it with the project's self-made certificate and Hardened Runtime, and
attaches a DMG plus SHA-256 checksum to the GitHub release. The DMG is not
notarized, so after each download users must allow the app in **System
Settings → Privacy & Security** or remove its quarantine attribute.

The certificate is not trusted by Gatekeeper; its job is to give every release
the same code identity. A Keychain item's access rule names the app by its
bundle ID and certificate, so a later build signed with the same certificate
reads saved secrets without asking for the login password (macOS adds the new
build to the item's partition list silently). An ad-hoc signature changes with
every build, which made macOS ask once per saved secret after each update.

The first release signed this way still asks once per saved secret, because
items saved by earlier ad-hoc builds name the old identity. Click **Always
Allow**; later updates do not ask.

### Signing certificate

The workflow reads two repository secrets and fails without them:

- `MACOS_SIGNING_P12`: the certificate and private key as a base64 `.p12`.
- `MACOS_SIGNING_PASSWORD`: the `.p12` export password.

To create them (once; OpenSSL 3 or later):

```bash
mkdir -m 700 ~/bucket-manager-signing && cd ~/bucket-manager-signing
openssl req -x509 -newkey rsa:3072 -nodes -keyout key.pem -out cert.pem \
  -days 7300 -subj "/CN=Bucket Manager Release" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false"
openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem -out signing.p12
rm key.pem
base64 -i signing.p12 | gh secret set MACOS_SIGNING_P12
gh secret set MACOS_SIGNING_PASSWORD
```

`openssl pkcs12` asks for the export password; give the same one to the last
command. `-legacy` keeps the `.p12` in the format `security import` reads.

Back up `signing.p12` and its password somewhere safe, such as a password
manager. A new certificate changes the app's identity, and every user is asked
for the Keychain password once more after the next update. The certificate is
valid for 20 years; `codesign` refuses an expired one.

To build a release-identical app locally, import `signing.p12` into a keychain
and pass the certificate's SHA-1 fingerprint (from
`security find-identity -p codesigning`) as `CODESIGN_IDENTITY`. An untrusted
certificate is only accepted by fingerprint, not by name.

To create an ad-hoc DMG locally:

```bash
./make-app.sh release
./scripts/make-dmg.sh "build/Bucket Manager.app" "build/BucketManager-1.0.0-$(uname -m).dmg"
```
