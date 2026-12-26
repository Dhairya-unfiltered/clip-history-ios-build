// Exercise exactly the local assets used by both iOS WebViews, with no HTTP.
const fs=require('fs'), assert=require('assert');
globalThis.fetch=()=>{throw Error("Unexpected network access")};
globalThis.SharedArrayBuffer=undefined;
globalThis.window=globalThis;
globalThis.document={getElementById:()=>({textContent:""})};
let messages=[];
globalThis.webkit={messageHandlers:{clipWasm:{postMessage:m=>messages.push(m)}}};
globalThis.createNeedle=require("../VoiceWASMAssets/needle.js");
async function freshSession(){
 // Exactly as in production: one fresh content process / JS context per session.
 for(const name of ["wasm","hi","gu"]){
   const p=require.resolve("../VoiceWASMAssets/shruti-"+name+"-bytes.js");
   delete require.cache[p];require(p);
 }
 const p=require.resolve("../VoiceWASMAssets/shruti.js");
 delete require.cache[p];require(p);
 messages=[];
 const start=Date.now();
 assert.strictEqual(await clipWasmPrepare("prepare"),true);
 assert.equal(messages.length,1);assert.equal(messages[0].type,"ready");
 console.log("SHRUTI PAGE COLD",Date.now()-start);
 messages=[];
}
function words(text){return text.toLowerCase().replace(/[^\p{L}\p{N}' ]/gu," ").trim().split(/\s+/).filter(Boolean);}
function wer(ref,hyp){
 const a=words(ref),b=words(hyp);
 let d=Array.from({length:b.length+1},(_,i)=>i);
 for(let i=1;i<=a.length;i++){
   const next=[i];
   for(let j=1;j<=b.length;j++)next[j]=Math.min(d[j]+1,next[j-1]+1,d[j-1]+(a[i-1]!==b[j-1]?1:0));
   d=next;
 }
 return d[b.length]/Math.max(1,a.length);
}
async function main(){
 const cases=[
  ["english","result",/please send (?:the|a) blue report tomorrow/i],
  ["mixed-hi","result",/office meeting/],
  ["mixed-gu","review",/office meeting/i],
  ["real-gu0","review",/\S/],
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
   await freshSession();const start=Date.now();
   await clipWasmRun(name,pcm.toString("base64"),"auto");
   const elapsed=Date.now()-start;
   assert.equal(messages.length,1);
   console.log("SHRUTI PAGE",name,elapsed,"ms",JSON.stringify(messages[0]));
   assert.equal(messages[0].id,name);
   assert.equal(messages[0].type,type);
   assert.match(messages[0].text,expected);
   if(type==="review")assert.match(messages[0].reason,/Review before inserting/);
   assert.ok(elapsed<2000,"Short utterance exceeds CI target");
   if(name==="english")console.log("SHRUTI ENGLISH WER",wer("please send the blue report tomorrow",messages[0].text));
   await clipWasmRun(name,pcm.toString("base64"),"auto");
   assert.equal(messages.length,1,"One session must never emit a second result");
 }

 // Additional real Indian-English test rows are intentionally observational:
 // lexical accuracy may differ; recording evidence is not an accuracy pass.
 for(const name of ["real-en0","real-en2","real-en3","real-en4"]){
   const p=(process.argv[2]||"benchmark")+"/"+name+".pcm";
   if(!fs.existsSync(p))continue;
   await freshSession();const start=Date.now();
   await clipWasmRun(name,fs.readFileSync(p).toString("base64"),"auto");
   console.log("SHRUTI PAGE OBSERVATION",name,Date.now()-start,"ms",JSON.stringify(messages[0]),"reference",fs.readFileSync(p.replace(".pcm",".txt"),"utf8"));
   assert.equal(messages.length,1);assert.ok(["result","review"].includes(messages[0].type));
   assert.ok(messages[0].text.trim().length>0);
   assert.doesNotMatch(messages[0].text,/memory access out of bounds/);
   if(name==="real-en0"){
     assert.equal(messages[0].type,"result");
     assert.equal(messages[0].text,"no experience");
   }
   if(name==="real-en3"){
     assert.equal(messages[0].type,"result");
     assert.equal(messages[0].text,"they have a multiple product of the same catalogue");
   }
   if(name==="real-en4"){
     assert.equal(messages[0].type,"result");
     assert.match(messages[0].text,/food trucks are always more better option than restaurants/);
   }
 }
 const dir=(process.argv[2]||"benchmark");
 const four=["real-hi1","real-gu2","real-hi3","real-gu3"].map(name=>dir+"/"+name+".pcm");
 if(four.every(f=>fs.existsSync(f))){
   const pause=Buffer.alloc(32000);
   const pcm=Buffer.concat([fs.readFileSync(four[0]),pause,fs.readFileSync(four[1]),pause,fs.readFileSync(four[2]),pause,fs.readFileSync(four[3])]);
   await freshSession();const start=Date.now();
   await clipWasmRun("long-switch",pcm.toString("base64"),"auto");
   console.log("SHRUTI PAGE LONG SWITCH",pcm.length/32000,"seconds audio",Date.now()-start,"ms",JSON.stringify(messages[0]));
   assert.equal(messages.length,1);
   assert.ok(["review","result"].includes(messages[0].type));
   assert.ok(messages[0].text.trim().length>0);
   if(messages[0].type==="review")assert.match(messages[0].reason,/Review before inserting/);
   // This alternating recording is a stress case, not a guarantee of exact transcription.
   // An incomplete clause marks review; a poor segment must not discard other speech.
 }
 // Silence and real recordings are not interchangeable. Test a long English paragraph
 // in the ordinary build workflow, as well as the trimmed short fixture.
 const paragraph=dir+"/english-long.pcm";
 if(fs.existsSync(paragraph)){
   await freshSession();const start=Date.now();
   await clipWasmRun("english-long",fs.readFileSync(paragraph).toString("base64"),"auto");
   console.log("SHRUTI PAGE ENGLISH LONG",Date.now()-start,"ms",JSON.stringify(messages[0]));
   assert.equal(messages.length,1);
   assert.ok(["result","review"].includes(messages[0].type));
   assert.ok(words(messages[0].text).length>=8,"Paragraph must yield meaningful text");
   if(messages[0].type==="review")assert.match(messages[0].reason,/Review before inserting/);
 }
 console.log("PASS: bundled inference, offline bridge, review rather than discarded speech, and silence rejection.");
}
main().catch(e=>{console.error(e,messages);process.exit(1)});
