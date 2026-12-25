(() => {
 'use strict';
 let modelsPromise=null, busy=false, used=false, fallbackPromise=null;
 const send=(id,type,text)=>{try{window.webkit.messageHandlers.clipWasm.postMessage({id,type,text});}catch(_){}};
 const label=x=>{const s=document.getElementById("status");if(s)s.textContent=x;};
 function copyChunks(bundle,bytes,offset=0) {
   if(!bundle||!Number.isInteger(bundle.size)||!Array.isArray(bundle.chunks))throw Error("Offline model asset missing.");
   let n=0;
   for(const chunk of bundle.chunks) {
     const raw=atob(chunk);
     if(n+raw.length>bundle.size)throw Error("Offline model asset invalid.");
     for(let j=0;j<raw.length;j++)bytes[offset+n+j]=raw.charCodeAt(j);
     n+=raw.length;
   }
   if(n!==bundle.size)throw Error("Offline model asset incomplete.");
 }
 async function createModel(wasm,lang) {
   const M=await createNeedle({wasmBinary:wasm,print:()=>{},printErr:()=>{}});
   const bundle=globalThis.shrutiBytes[lang];
   if(!bundle||bundle.size<29000000||bundle.size>31000000)throw Error("Offline language model not bundled.");
   const ptr=M._malloc(bundle.size);
   if(!ptr)throw Error("Not enough memory for offline voice.");
   try {
     copyChunks(bundle,M.HEAPU8,ptr);
     if(M._needle_load(ptr,BigInt(bundle.size))<0)throw Error(M.UTF8ToString(M._needle_last_error()));
     if(!(M._needle_models()&2))throw Error("Offline speech model unavailable.");
   }finally { M._free(ptr); }
   delete globalThis.shrutiBytes[lang];
   return {M,lang};
 }
 function prepareModels() {
   if(modelsPromise)return modelsPromise;
   modelsPromise=(async()=>{
     label("Preparing offline voice…");
     const bundle=globalThis.shrutiBytes.wasm;
     if(!bundle||bundle.size>8000000||bundle.size<50000)throw Error("Offline inference engine not bundled.");
     const wasm=new Uint8Array(bundle.size);
     copyChunks(bundle,wasm);
     delete globalThis.shrutiBytes.wasm;
     // The two language models have separate in-memory contexts.
     return [await createModel(wasm,"hi"),await createModel(wasm,"gu")];
   })();
   return modelsPromise;
 }
 function parsePCM(encoded) {
   const raw=atob(encoded);
   if(raw.length<11200||raw.length>960000||raw.length%2)throw Error("No clear speech detected.");
   const pcm=new Float32Array(raw.length/2);
   let peak=0,sum=0,first=-1,last=-1;
   // Conservative no-speech check: reject actual silence, but avoid deleting quiet speech.
   const block=160;
   for(let i=0;i<pcm.length;i++){
     let v=raw.charCodeAt(i*2)|(raw.charCodeAt(i*2+1)<<8);
     if(v&32768)v-=65536;
     pcm[i]=v/32768;peak=Math.max(peak,Math.abs(pcm[i]));sum+=pcm[i]*pcm[i];
   }
   if(peak<0.006||Math.sqrt(sum/pcm.length)<0.0007)throw Error("No clear speech detected.");
   for(let i=0;i<pcm.length;i+=block){
     let sum=0,n=Math.min(block,pcm.length-i);
     for(let j=0;j<n;j++)sum+=pcm[i+j]*pcm[i+j];
     if(Math.sqrt(sum/n)>=Math.max(0.0015,peak*0.025)){if(first<0)first=i;last=i+n;}
   }
   if(first<0||last-first<1600)throw Error("No clear speech detected.");
   // Trim long leading/trailing silence, preserve a 100 ms pad around speech.
   const edge=0.4*16000;
   const start=pcm.length>=32000&&first>edge?Math.max(0,first-3200):0;
   const end=pcm.length>=32000&&pcm.length-last>edge?Math.min(pcm.length,last+3200):pcm.length;
   let trimmed=pcm.subarray(start,end);
   // Needle's encoder has a minimum useful frame count. Preserve original
   // context on very short recordings and zero pad to a safe 1.5 s input.
   if(trimmed.length<24000){
     const padded=new Float32Array(24000);
     padded.set(trimmed,Math.floor((24000-trimmed.length)/2));
     trimmed=padded;
   }
   return {pcm:trimmed,activeDuration:(last-first)/16000};
 }
 // A long recording may switch between Gujarati and Hindi in separate
 // clauses. Split only on a genuine pause, not within a fluent sentence.
 function segments(pcm,activeDuration) {
   if(pcm.length<15*16000)return [{pcm,activeDuration}];
   const block=160,minPause=0.65*16000,minPart=2*16000;
   let peak=0;for(const x of pcm)peak=Math.max(peak,Math.abs(x));
   const threshold=Math.max(0.0015,peak*0.025);
   let cursor=0,quiet=-1;
   const parts=[];
   for(let i=0;i<pcm.length;i+=block) {
     let e=0,n=Math.min(block,pcm.length-i);
     for(let j=0;j<n;j++)e+=pcm[i+j]*pcm[i+j];
     if(Math.sqrt(e/n)<threshold){if(quiet<0)quiet=i;continue;}
     if(quiet>=0&&i-quiet>=minPause&&quiet-cursor>=minPart&&pcm.length-i>=minPart){
       const end=Math.min(pcm.length,quiet+1600);
       parts.push({pcm:pcm.slice(cursor,end),activeDuration:(quiet-cursor)/16000});
       cursor=Math.max(0,i-1600);
       if(parts.length>=3)break;
     }
     quiet=-1;
   }
   if(!parts.length)return [{pcm,activeDuration}];
   parts.push({pcm:pcm.slice(cursor),activeDuration:(pcm.length-cursor)/16000});
   return parts;
 }
 function runModel(model,pcm) {
   const {M,lang}=model, cap=Math.max(65536,Math.ceil(pcm.length/16000)*4096+16384);
   const p=M._malloc(pcm.byteLength), out=M._malloc(cap);
   try {
     if(!p||!out)throw Error("Not enough memory to transcribe.");
     // Copy only this view, not the entire source backing buffer after trim.
     M.HEAPU8.set(new Uint8Array(pcm.buffer,pcm.byteOffset,pcm.byteLength),p);
     const n=M._needle_transcribe(p,pcm.length,0,0,1,out,cap);
     if(n<0)throw Error(M.UTF8ToString(M._needle_last_error()));
     if(n===0||n>=cap)throw Error("Offline voice response incomplete.");
     const r=JSON.parse(M.UTF8ToString(out,n));
     if(typeof r.text!=="string"||!Array.isArray(r.words)||!r.words.length)return null;
     const words=r.words.filter(w=>typeof w.word==="string"&&Number.isFinite(w.probability)&&Number.isFinite(w.end)&&Number.isFinite(w.start));
     if(words.length!==r.words.length)return null;
     const score=words.reduce((s,w)=>s+Math.log(Math.min(1,Math.max(0.001,w.probability))),0)/words.length;
     const coverage=words[words.length-1].end-words[0].start;
     const text=r.text.trim();
     if(!text)return null;
     return {lang,language:r.language,text,score,coverage,words};
   }finally{if(p)M._free(p);if(out)M._free(out);}
 }
 function choose(results,activeDuration) {
   const valid=results.filter(Boolean).sort((a,b)=>b.score-a.score);
   if(!valid.length)throw Error("No clear speech detected. Try again.");
   const a=valid[0],b=valid[1];
   // Real Gujarati and Hindi clips were routed by mean log word probability.
   // Near-equal conflicting outputs are not trustworthy; no language picker.
   // Identical output (typical shared English) is not ambiguous.
   const normalized=x=>x.toLowerCase().replace(/[\s.,!?]+/g,"");
   const same=b&&normalized(a.text)===normalized(b.text);
   // Close-confidence alternatives differing only in equivalent English
   // discourse words (yes/yeah, um/uh) do not require a whole new recording.
   // Never normalize negation, quantities, names, or substantive content.
   const filler=x=>normalized(x.replace(/\byeah\b/gi,"yes").replace(/\b(?:um|uh|ahh)\b/gi,""));
   const equivalent=b&&a.language==="en"&&b.language==="en"&&
     a.words.length>=8&&b.words.length>=8&&
     a.score>Math.log(0.8)&&b.score>Math.log(0.8)&&
     a.coverage>=activeDuration*0.65&&b.coverage>=activeDuration*0.65&&
     filler(a.text)===filler(b.text);
   // Short ambiguous conflicting scripts are particularly unreliable: our
   // 1.5 s Indian-English test misrouted to Gujarati with a .089 score gap.
   const margin=activeDuration<1.8&&b&&a.language!==b.language?0.12:0.08;
   if(b&&!same&&!equivalent&&a.score-b.score<margin)
     throw Error("Could not confidently recognize the language. Try speaking again.");
   // Avoid silently inserting a partial or distinctly uncertain transcript.
   if(a.score<Math.log(0.55)||a.coverage<Math.max(0.06,activeDuration*0.65))
     throw Error("Speech was unclear or incomplete. Try speaking again.");
   // Both bilingual engines may split a familiar English compound into two tokens.
   return a.text.replace(/\bto morrow\b/gi,"tomorrow");
 }
 // Only attempt the previous offline Whisper engine if the new runtime could
 // not initialize at all. Do not rerun long inference for ordinary uncertainty.
 function loadFallback() {
   if(fallbackPromise)return fallbackPromise;
   fallbackPromise=(async()=>{
     for(const src of ["clip-voice.js","clip-model.js","infer.js"])await new Promise((resolve,reject)=>{
       const s=document.createElement("script");s.src=src;s.onload=resolve;s.onerror=()=>reject(Error("Offline voice fallback unavailable."));document.head.appendChild(s);
     });
     const fallback={prepare:window.clipWasmPrepare,run:window.clipWasmRun};
     // Keep the outer one-session guard even after loading the legacy script.
     window.clipWasmPrepare=prepare;window.clipWasmRun=run;
     return fallback;
   })();
   return fallbackPromise;
 }
 const prepare=async id=>{
   try{await prepareModels();label("Offline voice ready");send(id,"ready","");return true;}
   catch(error){
     try{const f=await loadFallback();return await f.prepare(id);}
     catch(_){label("Voice unavailable");send(id,"error","Offline voice models could not load.");return false;}
   }
 };
 const run=async(id,encodedPCM,language="auto")=>{
   if(busy||used)return;
   used=true;busy=true;
   try{
     label("Transcribing offline…");
     const {pcm,activeDuration}=parsePCM(encodedPCM);
     let models;
     try{models=await prepareModels();}
     catch(error){const f=await loadFallback();return await f.run(id,encodedPCM,"auto");}
     const text=segments(pcm,activeDuration).map(part=>{
       const rs=models.map(model=>runModel(model,part.pcm));
       return choose(rs,part.activeDuration);
     }).join(" ");
     label("Voice ready");send(id,"result",text);
   }catch(error){label("Voice unavailable");send(id,"error",String(error.message||"Offline voice failed."));}
   finally{busy=false;}
 };
 window.clipWasmPrepare=prepare;
 window.clipWasmRun=run;
})();