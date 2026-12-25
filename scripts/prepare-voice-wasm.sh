#!/usr/bin/env bash
# Build once in CI; the phone receives all runtime/model assets and never downloads them.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
mkdir -p VoiceAssets VoiceWASMAssets
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Emscripten SDK pinned by version. Override EMSDK only to use an installed matching SDK.
if [ -z "${EMSDK:-}" ]; then
  git clone --depth 1 --branch 3.1.73 https://github.com/emscripten-core/emsdk.git "$tmp/emsdk"
  "$tmp/emsdk/emsdk" install 3.1.73
  "$tmp/emsdk/emsdk" activate 3.1.73
  source "$tmp/emsdk/emsdk_env.sh"
fi
emcc --version | head -n 1
# Pull exact upstream commit, verify selected revision before compiling.
git init "$tmp/whisper"
git -C "$tmp/whisper" fetch --depth 1 https://github.com/ggml-org/whisper.cpp.git 51c6961c7b64b406833f4b6a4a20e67142f69225
git -C "$tmp/whisper" checkout --detach FETCH_HEAD
test "$(git -C "$tmp/whisper" rev-parse HEAD)" = "51c6961c7b64b406833f4b6a4a20e67142f69225"
# Upstream browser sample forces pthreads; no SharedArrayBuffer in inline WebKit capture.
# Only remove the two known compiler flag lines. Build explicitly with single-thread n_threads=1.
python3 - "$tmp/whisper/CMakeLists.txt" <<'PY'
import sys
p=sys.argv[1]
s=open(p).read()
lines=s.splitlines(keepends=True)
matches=[l for l in lines if 'set(CMAKE_C_FLAGS' in l and '-pthread' in l or 'set(CMAKE_CXX_FLAGS' in l and '-pthread' in l]
assert len(matches)==2, matches
s=''.join(l for l in lines if l not in matches)
open(p,'w').write(s)
PY
cp VoiceWASM/voice.cpp "$tmp/whisper/voice.cpp"
cat VoiceWASM/CMakeAppend.txt >> "$tmp/whisper/CMakeLists.txt"
emcmake cmake -S "$tmp/whisper" -B "$tmp/build" \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
  -DWHISPER_CCACHE=OFF -DGGML_CCACHE=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_METAL=OFF
cmake --build "$tmp/build" --target clip_voice -j 4
engine="$(find "$tmp/build" -name clip-voice.js -type f | head -n 1)"
test -s "$engine"
cp "$engine" VoiceWASMAssets/clip-voice.js
# Check the engine did not accidentally compile pthread/shared memory support.
if grep -q 'new SharedArrayBuffer' VoiceWASMAssets/clip-voice.js; then echo "Unexpected SharedArrayBuffer dependency"; exit 1; fi
model=VoiceAssets/ggml-tiny-q5_1.bin
sha=818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7
if ! printf '%s  %s\n' "$sha" "$model" | shasum -a 256 -c -; then
  curl --fail --location --retry 3 https://huggingface.co/ggerganov/whisper.cpp/resolve/c521a4b02f422512d734391fdf08bb08c0862f68/ggml-tiny-q5_1.bin -o "$tmp/model"
  printf '%s  %s\n' "$sha" "$tmp/model" | shasum -a 256 -c -
  mv "$tmp/model" "$model"
fi
python3 - "$model" VoiceWASMAssets/clip-model.js <<'PY'
import sys,base64,os
with open(sys.argv[1],'rb') as model,open(sys.argv[2],'w') as out:
    out.write('globalThis.clipModelByteCount = '+str(os.path.getsize(sys.argv[1]))+';\n')
    out.write('globalThis.clipModelChunks = [\n')
    while True:
        chunk=model.read(192*1024)
        if not chunk: break
        out.write('"'+base64.b64encode(chunk).decode('ascii')+'",\n')
    out.write('];\n')
PY
cp VoiceWASM/index.html VoiceWASM/infer.js VoiceWASMAssets/
echo "Local WASM voice assets ready; bundled JS model and engine."
du -h VoiceWASMAssets/*
