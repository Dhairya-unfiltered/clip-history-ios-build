#!/usr/bin/env python3
"""Build-time only: public pinned assets, no credentials, no executable model code."""
import hashlib,json,pathlib,sys,urllib.request,urllib.parse
REPO="simple-voice/indic-transcribe-flex-coreml"
REV="9fd3d003b999fad572aeb1d54c5f954118d9c63d"
DIRS={"Preprocessor.mlmodelc","EncoderInt4.mlmodelc","DecoderKV.mlmodelc"}
FILES={"vocab.json","metadata.json","NOTICE.md","Indic_Open_Model_License.md"}
OUT=pathlib.Path(sys.argv[1] if len(sys.argv)>1 else "ClipboardHistoryApp/IndicFlexResources")
OUT.mkdir(parents=True,exist_ok=True)
def get(url): return urllib.request.urlopen(urllib.request.Request(url,headers={"User-Agent":"ClipHistory-build/1.0"}),timeout=120)
url=f"https://huggingface.co/api/models/{REPO}/tree/{REV}?recursive=true&expand=false"
entries=[]
while url:
    with get(url) as response:
        entries += json.load(response)
        link=response.headers.get("Link","")
        url=next((s.split(";")[0].strip()[1:-1] for s in link.split(",") if 'rel="next"' in s),None)
selected=[x for x in entries if x["type"]=="file" and (x["path"] in FILES or x["path"].split("/")[0] in DIRS)]
assert FILES <= {x["path"] for x in selected}
assert DIRS <= {x["path"].split("/")[0] for x in selected}
manifest=[]
for e in sorted(selected,key=lambda e:e["path"]):
    p=e["path"]; size=e["size"]
    assert 0<size<800_000_000 and all(x not in ("",".","..") for x in p.split("/"))
    sha=hashlib.sha256(); got=0; notice=bytearray()
    with get(f"https://huggingface.co/{REPO}/resolve/{REV}/{urllib.parse.quote(p,safe='/')}") as response:
        while chunk:=response.read(1024*1024):
            got+=len(chunk); assert got<=size
            sha.update(chunk)
            if p.endswith(".md"): notice.extend(chunk)
    digest=sha.hexdigest()
    assert got==size,(p,got,size)
    if e.get("lfs",{}).get("oid"): assert e["lfs"]["oid"]==digest
    if p.endswith(".md"): (OUT/p).write_bytes(notice)
    manifest.append({"path":p,"size":size,"sha256":digest})
    print(p,size,digest,flush=True)
assert 500_000_000 < sum(x["size"] for x in manifest) < 800_000_000
(OUT/"IndicFlexManifest.json").write_text(json.dumps({"repository":REPO,"revision":REV,"files":manifest},indent=2)+"\n")
print("TOTAL",sum(x["size"] for x in manifest), "FILES",len(manifest))
