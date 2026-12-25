#!/usr/bin/env bash
# Build-time only: all dictation assets are packaged; no network at runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p VoiceAssets VoiceWASMAssets
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fetch() {
  local url="$1" sha="$2" dest="$3"
  if [ -s "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | shasum -a 256 -c - >/dev/null 2>&1; then return; fi
  curl --fail --location --retry 3 --connect-timeout 30 "$url" -o "$tmp/download"
  printf '%s  %s\n' "$sha" "$tmp/download" | shasum -a 256 -c -
  mv "$tmp/download" "$dest"
}
# Published checksums at https://github.com/udgamlabs/shruti/blob/main/SHA256SUMS
fetch 'https://raw.githubusercontent.com/udgamlabs/shruti/main/examples/browser/needle/needle.js' 'a675c66f506a1b6f922d852c0cc0b82a843ce9d0fab6a80a408106f516df126f' VoiceWASMAssets/needle.js
fetch 'https://raw.githubusercontent.com/udgamlabs/shruti/main/examples/browser/needle/needle.wasm' 'a6f87da3e7a9e83c13982979f115cf0afa4b1a63641e58f31aa87dec8afd13d2' "$tmp/needle.wasm"
fetch 'https://huggingface.co/udgamlabs/Shruti/resolve/main/shruti.cact' 'b189e954aaed4a9fd41acbad3ac05e486381e96325b22a4c695b9ea5153d7065' VoiceAssets/shruti-hi.cact
fetch 'https://huggingface.co/udgamlabs/shruti-gujarati/resolve/main/shruti-gujarati.cact' '23fd52c8edb36b24383c70b82d6dd21bfa7b070ca1606b15510e75bbf3822e1f' VoiceAssets/shruti-gu.cact
# Pass the engine and model bytes explicitly; file:// WKWebView may not allow fetch.
python3 - "$tmp/needle.wasm" VoiceAssets/shruti-hi.cact VoiceAssets/shruti-gu.cact <<'PY'
import sys,os,base64
for key,src in zip(('wasm','hi','gu'),sys.argv[1:]):
    with open(src,'rb') as f,open('VoiceWASMAssets/shruti-'+key+'-bytes.js','w') as out:
        out.write('globalThis.shrutiBytes ??= {};\n')
        out.write('globalThis.shrutiBytes["'+key+'"]={size:'+str(os.path.getsize(src))+',chunks:[\n')
        while True:
            chunk=f.read(192*1024)
            if not chunk: break
            out.write('"'+base64.b64encode(chunk).decode('ascii')+'",\n')
        out.write(']};\n')
PY
# Preserve all upstream attribution and the Apache 2.0 license with each bundle.
{
  echo 'Shruti Hindi/English and Shruti Gujarati/English — Udgam Labs'
  echo 'https://huggingface.co/udgamlabs/Shruti'
  echo 'https://huggingface.co/udgamlabs/shruti-gujarati'
  echo 'https://github.com/udgamlabs/shruti'
  echo 'Needle offline WASM engine — Cactus Compute'
  echo 'https://huggingface.co/Cactus-Compute/needle3'
  curl --fail --location --retry 3 'https://raw.githubusercontent.com/udgamlabs/shruti/main/LICENSE'
  echo
  curl --fail --location --retry 3 'https://raw.githubusercontent.com/udgamlabs/shruti/main/examples/browser/needle/NOTICE.txt'
} > VoiceAssets/SHRUTI-LICENSES.txt
cp VoiceAssets/SHRUTI-LICENSES.txt VoiceWASMAssets/
cp VoiceWASM/index.html VoiceWASM/shruti.js VoiceWASMAssets/
echo 'Fully offline Shruti Hindi, Gujarati and English model assets ready.'
