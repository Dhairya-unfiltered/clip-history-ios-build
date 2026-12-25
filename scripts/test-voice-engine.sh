#!/usr/bin/env bash
# Run on macOS with the public framework and model already verified by prepare-voice-assets.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
framework="$(find VoiceAssets/whisper.xcframework -path '*/macos*/*' -type d -name whisper.framework | head -n 1)"
[ -n "$framework" ]
parent="$(cd "$(dirname "$framework")" && pwd)"
xcrun lipo -archs "$framework/whisper"
swiftc -F "$parent" -framework whisper -Xlinker -rpath -Xlinker "$parent" \
  ClipboardHistoryApp/VoiceSpeechEngine.swift Tests/VoiceEngineSmoke.swift -o "$tmp/voice-test"
otool -L "$tmp/voice-test"
# Synthetic, non-musical speech; no user recordings or online services are used.
say -o "$tmp/sample.aiff" "Please send the blue report tomorrow."
afconvert -f WAVE -d LEI16@16000 -c 1 "$tmp/sample.aiff" "$tmp/speech.wav"
python3 - "$tmp/silence.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as wav:
    wav.setnchannels(1)
    wav.setsampwidth(2)
    wav.setframerate(16000)
    wav.writeframes(b"\x00\x00" * 16000)
PY
"$tmp/voice-test" VoiceAssets/ggml-small-q5_1.bin "$tmp/speech.wav" "$tmp/silence.wav"
/usr/bin/time -l "$tmp/voice-test" VoiceAssets/ggml-tiny-q5_1.bin "$tmp/speech.wav" "$tmp/silence.wav"
swiftc Shared/VoiceTransfer.swift Tests/VoiceTransferTests.swift -o "$tmp/voice-transfer"
"$tmp/voice-transfer"
