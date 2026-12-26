(() => {
 'use strict';
 let modelsPromise=null, busy=false, used=false;
 const send=(id,type,text,reason=null)=>{try{window.webkit.messageHandlers.clipWasm.postMessage({id,type,text,reason});}catch(_){}};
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
 // Assess actual voiced blocks in each final input, not elapsed wall time including pauses
 // and padding. Model timestamps are seconds relative to that input. Ignore short gaps
 // and allow modest alignment error at the first/last word; bad metadata always needs review.
 function speechCoverage(pcm,words) {
   let peak=0;for(const x of pcm)peak=Math.max(peak,Math.abs(x));
   const threshold=Math.max(0.0015,peak*0.025);
   const start=words.length?Math.min(...words.map(w=>w.start))-0.15:Infinity;
   const end=words.length?Math.max(...words.map(w=>w.end))+0.15:-Infinity;
   let voiced=0,covered=0;
   for(let i=0;i<pcm.length;i+=160){
     let e=0,n=Math.min(160,pcm.length-i);
     for(let j=0;j<n;j++)e+=pcm[i+j]*pcm[i+j];
     if(Math.sqrt(e/n)>=threshold){
       voiced+=n;
       if((i+n/2)/16000>=start&&(i+n/2)/16000<=end)covered+=n;
     }
   }
   return voiced?covered/voiced:0;
 }
 function runModel(model,pcm,forcedLanguage=null) {
   const {M,lang}=model, cap=Math.max(65536,Math.ceil(pcm.length/16000)*4096+16384);
   const p=M._malloc(pcm.byteLength), out=M._malloc(cap), lp=forcedLanguage?M._malloc(3):0;
   try {
     if(!p||!out||(forcedLanguage&&!lp))throw Error("Not enough memory to transcribe.");
     // Copy only this view, not the entire source backing buffer after trim.
     M.HEAPU8.set(new Uint8Array(pcm.buffer,pcm.byteOffset,pcm.byteLength),p);
     // The C return value is status/count, not reliably the JSON byte length.
     // Read only the actual NUL-terminated result within our allocated buffer.
     M.HEAPU8.fill(0,out,out+cap);
     if(lp){M.HEAPU8[lp]=forcedLanguage.charCodeAt(0);M.HEAPU8[lp+1]=forcedLanguage.charCodeAt(1);M.HEAPU8[lp+2]=0;}
     const n=M._needle_transcribe(p,pcm.length,lp,0,1,out,cap);
     if(n<0)throw Error("Offline voice failed.");
     if(out+cap>M.HEAPU8.length)throw Error("Offline voice response incomplete.");
     const end=M.HEAPU8.subarray(out,out+cap).indexOf(0);
     if(end<=0)throw Error("Offline voice response incomplete.");
     const r=JSON.parse(M.UTF8ToString(out,end));
     const text=typeof r.text==="string"?r.text.trim():"";
     if(!text)return null;
     const rawWords=Array.isArray(r.words)?r.words:[];
     const words=rawWords.filter(w=>w&&typeof w.word==="string"&&Number.isFinite(w.probability)&&Number.isFinite(w.end)&&Number.isFinite(w.start)&&w.start>=0&&w.end>=w.start&&w.end<=pcm.length/16000+0.2);
     const reliableMetadata=words.length>0&&words.length===rawWords.length;
     const score=reliableMetadata?words.reduce((s,w)=>s+Math.log(Math.min(1,Math.max(0.001,w.probability))),0)/words.length:-Infinity;
     const coverage=speechCoverage(pcm,words);
     return {lang,language:r.language,text,score,coverage,words,reliableMetadata};
   }finally{if(p)M._free(p);if(out)M._free(out);if(lp)M._free(lp);}
 }
 function choose(results,activeDuration,modelFailure) {
   const valid=results.filter(Boolean).sort((a,b)=>b.score-a.score);
   if(!valid.length)return null;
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
     a.coverage>=0.65&&b.coverage>=0.65&&
     filler(a.text)===filler(b.text);
   // Short ambiguous conflicting scripts are particularly unreliable: our
   // 1.5 s Indian-English test misrouted to Gujarati with a .089 score gap.
   const margin=activeDuration<1.8&&b&&a.language!==b.language?0.12:0.08;
   let reason=null;
   if(modelFailure||!b||!a.reliableMetadata||!b.reliableMetadata)
     reason="Only a partial confidence check was possible. Review before inserting.";
   else if(!same&&!equivalent&&a.score-b.score<margin)
     reason="Language was uncertain. Review before inserting.";
   else if(a.score<Math.log(0.55)||a.coverage<0.65)
     reason="Some words may be inaccurate or missing. Review before inserting.";
   // Uncertain speech is useful to the user, but never silently insert it.
   return {text:a.text.replace(/\bto morrow\b/gi,"tomorrow"),reason};
 }
 const prepare=async id=>{
   try{await prepareModels();label("Offline voice ready");send(id,"ready","");return true;}
   catch(error){label("Voice unavailable");send(id,"error","Offline voice models could not load.");return false;}
 };
 const run=async(id,encodedPCM,language="auto")=>{
   if(busy||used)return;
   used=true;busy=true;
   try{
     label("Transcribing offline…");
     const {pcm,activeDuration}=parsePCM(encodedPCM);
     let models;
     try{models=await prepareModels();}
     catch(error){throw Error("Offline voice models could not load.");}
     const transcripts=[];
     let hadEngineError=false,missingPart=false,reason=null;
     for(const part of segments(pcm,activeDuration)){
       let modelFailure=false;
       const rs=models.map(model=>{
         try{return runModel(model,part.pcm);}
         catch(_){modelFailure=true;hadEngineError=true;return null;}
       });
       let chosen=choose(rs,part.activeDuration,modelFailure);
       // Both bilingual ASRs occasionally classify clear Indian-accent English
       // as an Indic script. Decode an English-only alternative only when
       // the automatic pair hasn't agreed on English.
       const autos=rs.filter(Boolean).sort((a,b)=>b.score-a.score);
       if(autos.length===2&&autos.some(r=>r.language!=="en")){
         try{
           const en=runModel(models.find(m=>m.lang==="hi"),part.pcm,"en");
           const strongest=autos[0];
           if(en&&en.language==="en"&&en.reliableMetadata&&en.coverage>=0.75&&
              en.score>=Math.log(0.78)&&en.score-strongest.score>=0.12&&
              !/[\u0900-\u097f\u0a80-\u0aff]/.test(en.text)){
             chosen={text:en.text.replace(/\bto morrow\b/gi,"tomorrow"),reason:null};
           }
         }catch(_){hadEngineError=true;}
       }
       if(!chosen){missingPart=true;continue;}
       transcripts.push(chosen.text);
       if(chosen.reason)reason=chosen.reason;
     }
     const text=transcripts.join(" ");
     if(!text)throw Error(hadEngineError?"Offline voice failed.":"No speech could be transcribed. Try again.");
     if(missingPart)reason="Some of the recording could not be transcribed. Review before inserting.";
     label("Voice ready");send(id,reason?"review":"result",text,reason);
   }catch(error){label("Voice unavailable");send(id,"error",String(error.message||"Offline voice failed."));}
   finally{busy=false;}
 };
 window.clipWasmPrepare=prepare;
 window.clipWasmRun=run;
})();