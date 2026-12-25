#!/usr/bin/env bash
# Fetch public, pinned build-time assets. The installed app performs no download.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p VoiceAssets
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fetch() {
  local url="$1" sha="$2" dest="$3"
  if [ -f "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | shasum -a 256 -c - >/dev/null 2>&1; then return; fi
  curl --fail --location --retry 3 --connect-timeout 30 "$url" -o "$tmp/download"
  printf '%s  %s\n' "$sha" "$tmp/download" | shasum -a 256 -c -
  mv "$tmp/download" "$dest"
}
fetch 'https://huggingface.co/ggerganov/whisper.cpp/resolve/c521a4b02f422512d734391fdf08bb08c0862f68/ggml-small-q5_1.bin' \
  'ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb' VoiceAssets/ggml-small-q5_1.bin
fetch 'https://huggingface.co/ggerganov/whisper.cpp/resolve/c521a4b02f422512d734391fdf08bb08c0862f68/ggml-tiny-q5_1.bin' \
  '818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7' VoiceAssets/ggml-tiny-q5_1.bin
fetch 'https://github.com/ggml-org/whisper.cpp/releases/download/v1.7.5/whisper-v1.7.5-xcframework.zip' \
  'c7faeb328620d6012e130f3d705c51a6ea6c995605f2df50f6e1ad68c59c6c4a' "$tmp/whisper.zip"
ditto -x -k "$tmp/whisper.zip" "$tmp/extracted"
framework="$(find "$tmp/extracted" -name whisper.xcframework -type d | head -n 1)"
[ -n "$framework" ]
[ -f "$framework/Info.plist" ]
rm -rf VoiceAssets/whisper.xcframework
ditto "$framework" VoiceAssets/whisper.xcframework
# Include upstream notices with the packaged app.
{
  echo 'whisper.cpp v1.7.5 — https://github.com/ggml-org/whisper.cpp'
  curl --fail --location --retry 3 'https://raw.githubusercontent.com/ggml-org/whisper.cpp/v1.7.5/LICENSE'
  echo
  echo 'OpenAI Whisper multilingual small and tiny models; Q5_1 conversion by ggml-org / ggerganov'
  echo 'https://huggingface.co/ggerganov/whisper.cpp/blob/c521a4b02f422512d734391fdf08bb08c0862f68/ggml-small-q5_1.bin'
  echo 'https://huggingface.co/ggerganov/whisper.cpp/blob/c521a4b02f422512d734391fdf08bb08c0862f68/ggml-tiny-q5_1.bin'
  curl --fail --location --retry 3 'https://raw.githubusercontent.com/openai/whisper/v20240930/LICENSE'
} > VoiceAssets/VOICE-LICENSES.txt
test -s VoiceAssets/VOICE-LICENSES.txt
echo 'Offline voice model and inference engine ready.'
