#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="VaultApp"
IPA_NAME="Vault-1.0-jailbreak.ipa"
DERIVED_DATA="$ROOT_DIR/build/DerivedData"
APP_PATH="$DERIVED_DATA/Build/Products/Release-iphoneos/$APP_NAME.app"
DIST_DIR="$ROOT_DIR/dist"
PAYLOAD_DIR="$DIST_DIR/Payload"

cd "$ROOT_DIR"

xcodebuild \
  -project VaultApp.xcodeproj \
  -scheme VaultApp \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  build

rm -rf "$PAYLOAD_DIR" "$DIST_DIR/$IPA_NAME"
mkdir -p "$PAYLOAD_DIR"
ditto "$APP_PATH" "$PAYLOAD_DIR/$APP_NAME.app"
ldid -S "$PAYLOAD_DIR/$APP_NAME.app/$APP_NAME"

cd "$DIST_DIR"
/usr/bin/zip -qry "$IPA_NAME" Payload

echo "$DIST_DIR/$IPA_NAME"
