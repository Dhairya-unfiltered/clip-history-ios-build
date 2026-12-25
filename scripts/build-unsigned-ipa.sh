#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
PROJECT_PATH="$ROOT_DIR/ClipboardHistory.xcodeproj"
APP_PATH="$BUILD_DIR/Build/Products/Release-iphoneos/ClipboardHistory.app"
IPA_STAGE="$BUILD_DIR/ipa"
IPA_PATH="$BUILD_DIR/ClipboardHistory-unsigned.ipa"

cd "$ROOT_DIR"

bash scripts/test-clipboard-core.sh
if [ ! -s VoiceWASMAssets/shruti-hi-bytes.js ] || [ ! -s VoiceWASMAssets/shruti-gu-bytes.js ] || [ ! -s VoiceWASMAssets/needle.js ]; then bash scripts/prepare-shruti-assets.sh; fi
# Purge stale generated generic-model assets from older development builds.
rm -f VoiceWASMAssets/clip-voice.js VoiceWASMAssets/clip-model.js VoiceWASMAssets/infer.js

rm -rf "$BUILD_DIR"
swift scripts/generate-app-icon.swift ClipboardHistoryApp/Assets.xcassets/AppIcon.appiconset/AppIcon.png
xcodegen generate --spec "$ROOT_DIR/project.yml"

xcodebuild \
  -project "$PROJECT_PATH" \
  -scheme ClipboardHistory \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$BUILD_DIR" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

test -d "$APP_PATH"
test -d "$APP_PATH/PlugIns/ClipboardHistoryKeyboard.appex"
test -s "$APP_PATH/EmojiCatalog.json"
test -s "$APP_PATH/Assets.car"
test ! -e "$APP_PATH/ggml-small-q5_1.bin"
test ! -e "$APP_PATH/Frameworks/whisper.framework"
test ! -e "$APP_PATH/PlugIns/ClipboardHistoryKeyboard.appex/ggml-tiny-q5_1.bin"
test ! -e "$APP_PATH/PlugIns/ClipboardHistoryKeyboard.appex/VoiceWASMAssets/clip-model.js"
for asset in index.html needle.js shruti-wasm-bytes.js shruti-hi-bytes.js shruti-gu-bytes.js shruti.js SHRUTI-LICENSES.txt; do
  test -s "$APP_PATH/PlugIns/ClipboardHistoryKeyboard.appex/VoiceWASMAssets/$asset"
done
test -s "$APP_PATH/PlugIns/ClipboardHistoryKeyboard.appex/EmojiCatalog.json"

rm -rf "$IPA_STAGE"
mkdir -p "$IPA_STAGE/Payload"
ditto "$APP_PATH" "$IPA_STAGE/Payload/ClipboardHistory.app"

cd "$IPA_STAGE"
/usr/bin/zip -qry "$IPA_PATH" Payload

echo "Built $IPA_PATH"

