# Vault

Vault is an offline iOS 26+ app for storing encrypted copies of documents, files, photos, and videos in a folder you choose.

## Security Model

- No servers, accounts, analytics, or network SDKs.
- Files are encrypted on device before being written to the selected folder.
- The passphrase derives a vault key using PBKDF2-HMAC-SHA256.
- File contents use AES-GCM.
- File names, content types, sizes, and import dates are stored in the encrypted manifest.
- The selected folder contains only `vault.config.json`, `manifest.vault`, and encrypted blobs under `objects/`.

The passphrase is required to decrypt data. If the app is deleted, the encrypted iCloud/on-device folder can remain, but the passphrase must be remembered.

## Storage Behavior

- `Use App Storage` writes inside the app container. iOS deletes that data if the app is deleted.
- `Choose Folder` lets iOS grant access to a folder in Files, including iCloud Drive or On My iPhone. A folder outside the app container should not be deleted just because the app is deleted.

## Build

```bash
cd /Users/bryce/VaultApp
xcodegen generate
open VaultApp.xcodeproj
```

The app bundle id is `com.bryce.vault`.

The minimum deployment target is iOS 26.0. The project currently builds with the installed iOS 26.2 SDK and is expected to run on iOS 27 as a forward-compatible app when an iOS 27 runtime/SDK is available.

## Jailbreak IPA

```bash
cd /Users/bryce/VaultApp
scripts/package-jailbreak-ipa.sh
```

The script writes `dist/Vault-1.0-jailbreak.ipa`.

## Verified Locally

- iPhone 17 Pro simulator on iOS 26.2: build passed.
- iPhone 17 Pro simulator on iOS 26.2: 3 unit tests passed.
- Packaged app metadata: `MinimumOSVersion=26.0`.
- Packaged binary metadata: `minos 26.0`, `sdk 26.2`.
- Device `iphoneos` build: passed with signing disabled.
- Jailbreak IPA package: created with `ldid`.
- Direct Apple-signed install to the paired iPhone 17 Pro is blocked until Xcode has an account/provisioning profile for `com.bryce.vault`.
