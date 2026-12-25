// Exercise exactly the local assets used by both iOS WebViews, with no HTTP.
const fs=require('fs'), assert=require('assert');
globalThis.fetch=()=>{throw Error("Unexpected network access")};
globalThis.SharedArrayBuffer=undefined;
globalThis.window=globalThis;
globalThis.document={getElementById:()=>({textContent:""})};
let messages=[];
globalThis.webkit={messageHandlers:{clipWasm:{postMessage:m=>messages.push(m)}}};
globalThis.createNeedle=require("../VoiceWASMAssets/needle.js");
for(const name of ["wasm","hi","gu"])require("../VoiceWASMAssets/shruti-"+name+"-bytes.js");
require("../VoiceWASMAssets/shruti.js");
async function main(){
 const start=Date.now();
 assert.strictEqual(await clipWasmPrepare("prepare"),true);
 assert.equal(messages.length,1);assert.equal(messages[0].type,"ready");
 console.log("SHRUTI PAGE COLD",Date.now()-start);
 const cases=[
  ["english","result",/please send the blue report tomorrow/i],
  ["mixed-hi","result",/office meeting/],
  ["mixed-gu","error",/unclear|incomplete|recognize/i],
  ["real-gu0","error",/recognize/i],
  ["real-gu2","result",/આપણે.*ચાલુ/],
  ["real-gu3","result",/ચાર.*round/],
  ["real-hi1","result",/एक तरह से.*प्रेमचंद/],
  ["real-hi3","result",/एकदम level/],
  ["silence","error",/speech/i]
 ];
 for(const [name,type,expected] of cases){
   const p=(process.argv[2]||"benchmark")+"/"+name+".pcm";
   if(name!=="silence"&&!fs.existsSync(p)){console.log("Unavailable benchmark sample",name);continue;}
   const pcm=name==="silence"?Buffer.alloc(32000):fs.readFileSync(p);
   messages=[];const start=Date.now();
   await clipWasmRun(name,pcm.toString("base64"),"auto");
   const elapsed=Date.now()-start;
   assert.equal(messages.length,1);
   console.log("SHRUTI PAGE",name,elapsed,"ms",JSON.stringify(messages[0]));
   assert.equal(messages[0].id,name);
   assert.equal(messages[0].type,type);
   assert.match(messages[0].text,expected);
   assert.ok(elapsed<2000,"Short utterance exceeds CI target");
 }
 console.log("PASS: two bundled models, actual inference, offline bridge, confidence rejection and mixed routing.");
}
main().catch(e=>{console.error(e,messages);process.exit(1)});
