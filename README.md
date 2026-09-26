# Vault

Vault is an offline iOS 26+ app for storing encrypted copies of documents, files, photos, and videos in a folder you choose.

## Security Model

- No servers, accounts, analytics, or network SDKs.
- Files are encrypted on device before being written to the selected folder.
- A random 256-bit master key encrypts everything. On the iPhone it lives in
  the Keychain behind Face ID (`biometryCurrentSet`, this device only), and
  every launch requires Face ID.
- The only copy stored with the vault files is wrapped by a 100-bit recovery
  code (PBKDF2-HMAC-SHA512, 650,000 iterations), so copying the folder gives an
  attacker nothing practical to brute-force. Older vaults also held a copy
  wrapped by a 6-digit PIN; it is deleted once the user types their recovery
  code back.
- File contents use AES-256-GCM with per-file HKDF subkeys. Streaming blobs
  (VLT6) compress each 4 MB chunk with LZFSE when that helps, and every blob is
  padded (Padmé) so stored sizes do not fingerprint known files.
- File names, content types, sizes, and import dates are stored in the encrypted manifest.
- The selected folder contains only `vault.config.json`, `manifest.vault`, and encrypted blobs under `objects/`.

Keep the recovery code. It is the only way in after reinstalling, on a new
device, on the Mac, or after Face ID is re-enrolled.

## Storage Behavior

- `Use App Storage` writes inside the app container. iOS deletes that data if the app is deleted.
- `Choose Folder` lets iOS grant access to a folder in Files, including iCloud Drive or On My iPhone. A folder outside the app container should not be deleted just because the app is deleted.

## Anonymous Diagnostics

Crashes and failures are recorded in a fully anonymous on-device log (`Shared/VaultPrivacyLog.swift`) so problems stay debuggable without identifiers:

- Every entry is redacted before it is written: URLs, IP addresses (v4/v6), hostnames, emails, account handles, UUIDs, long hex/base64 blobs (hashes, keys, tokens), and file names are replaced with per-session random tokens such as `<url https h-a1b2c3>`, `<file f-4d5e6f.jpg>`, or `<address ip-9f8e7d>`. Only error kinds, codes, counts, timestamps (UTC), operation stages, and stack traces (stripped to source base names) survive.
- Tokens are random, never derived from data, so nothing in a log is hashable back to the original value. The real→token map exists only in memory for the running process.
- Log and crash files carry randomized names, live in the shared app group container under `Diagnostics/`, are excluded from backups, and are pruned automatically (size and count caps).
- Crash capture covers uncaught NSExceptions and fatal signals (`SIGABRT`, `SIGSEGV`, …). Signal entries record the signal number and raw frame addresses only; symbols resolve offline against the build's dSYM.

## Build

```bash
cd Context
xcodegen generate
open VaultApp.xcodeproj
```

The app bundle id is `com.bryce.vault`.

The minimum deployment target is iOS 26.0. The project currently builds with the installed iOS 26.2 SDK and is expected to run on iOS 27 as a forward-compatible app when an iOS 27 runtime/SDK is available.

## Jailbreak IPA

```bash
cd Context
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
