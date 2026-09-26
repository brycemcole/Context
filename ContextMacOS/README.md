# Context for macOS

A native macOS SwiftUI companion for the Context encrypted vault. It opens the
same encrypted folders the iPhone app writes, so you can browse, import, and
export files from your desktop while keeping the vault format compatible between
the two apps.

## What it opens

The app looks for a Context vault at the iCloud container
iCloud.com.bryce.vault under Documents/Vault first (the same folder the
iPhone app uses). If that is not reachable (for example an unsigned local
build), it falls back to the on-disk Mobile Documents path:

    ~/Library/Mobile Documents/iCloud~com~bryce~vault/Documents/Vault

You can also pick any folder that contains a vault.config.json.

## Features

- Open and unlock an existing Context vault.
- Add a passphrase to create a new vault in a chosen folder.
- Browse items by All Items, Favorites, or top-level folders.
- Import files into the vault (encrypts them into objects/*.vaultblob).
- Export a decrypted copy of an item to a chosen location.
- Lock the vault.
- Refresh to pick up items the iPhone app added via iCloud sync.

## Build

```bash
cd ContextMacOS
xcodegen generate
open ContextMacOS.xcodeproj
```

The target is named ContextMacOS, product name Context, bundle id
com.bryce.context.mac, and deployment target macOS 15.0. It reuses the iOS
VaultModels.swift and VaultCrypto.swift sources so the on-disk format is
identical.

## Notes

- A signed build uses the iCloud entitlements in
  ContextMacOS/ContextMacOS.entitlements. When running unsigned locally, the
  on-disk Mobile Documents path is still readable.
- The app unlocks with the vault's passphrase or, for vaults whose PIN was
  retired on the iPhone, the recovery code; no credentials are stored or
  transmitted.

