#!/usr/bin/env bash
# Official Cactus static runtime release recommended by Shruti's own example.
# Fetch immutable pinned manifest + verify every library/header before packaging.
set -euo pipefail
cd "$(dirname "$0")/.."
revision=4e822c9036be2eb0e47ef556df32a818bb1572ef
base="https://huggingface.co/Cactus-Compute/cactus/resolve/$revision/releases/4.1.0"
mkdir -p NativeVoiceAssets VoiceAssets
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fL --retry 3 "$base/manifest.json" -o "$tmp/manifest.json"
python3 - "$tmp/manifest.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
assert d['version']=='4.1.0' and d['api']=='cactus',d
PY
fetch_verified() {
  local name="$1" destination="$2" sha
  sha="$(python3 - "$tmp/manifest.json" "$name" <<'PY'
import json,sys
print(json.load(open(sys.argv[1]))['files'][sys.argv[2]]['sha256'])
PY
)"
  mkdir -p "$(dirname "$destination")"
  if [ -f "$destination" ] && printf '%s  %s\n' "$sha" "$destination" | shasum -a 256 -c - >/dev/null 2>&1; then return; fi
  curl -fL --retry 3 "$base/$name" -o "$tmp/download"
  printf '%s  %s\n' "$sha" "$tmp/download" | shasum -a 256 -c -
  mv "$tmp/download" "$destination"
}
for platform in ios-arm64 ios-sim-arm64 macos-arm64; do
  fetch_verified "$platform/libcactus.a" "NativeVoiceAssets/$platform/libcactus.a"
  fetch_verified "$platform/cactus.h" "NativeVoiceAssets/$platform/include/cactus.h"
  printf 'module CactusNative { header "cactus.h" export * }\n' > "NativeVoiceAssets/$platform/include/module.modulemap"
done
fetch_verified LICENSE NativeVoiceAssets/CACTUS-LICENSE.txt
rm -rf NativeVoiceAssets/CactusNative.xcframework
xcodebuild -create-xcframework \
  -library NativeVoiceAssets/ios-arm64/libcactus.a -headers NativeVoiceAssets/ios-arm64/include \
  -library NativeVoiceAssets/ios-sim-arm64/libcactus.a -headers NativeVoiceAssets/ios-sim-arm64/include \
  -library NativeVoiceAssets/macos-arm64/libcactus.a -headers NativeVoiceAssets/macos-arm64/include \
  -output NativeVoiceAssets/CactusNative.xcframework
echo "Verified Cactus native API:"
cat NativeVoiceAssets/ios-arm64/include/cactus.h
echo "Native Cactus static XCFramework ready"
