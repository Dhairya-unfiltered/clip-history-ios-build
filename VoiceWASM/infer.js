(() => {
  'use strict';
  let busy = false;
  let modelPromise = null;
  const send = (id,type,text) => { try { window.webkit.messageHandlers.clipWasm.postMessage({id,type,text}); } catch(_){} };
  const label = x => { document.getElementById("status").textContent = x; };

  // Load and initialize the bundled model while the person is speaking.
  // The PCM is supplied only on Stop. Both Prepare and Run share one promise.
  function prepareModel() {
    if (modelPromise) return modelPromise;
    modelPromise = (async () => {
      label("Preparing offline voice…");
      const module = await createClipVoice({print:()=>{},printErr:()=>{}});
      if (!(module.FS && module.ccall && module._malloc)) throw new Error("Offline voice engine unavailable.");
      const stream = module.FS.open("/voice.bin","w");
      let offset = 0;
      try {
        for (const chunk of globalThis.clipModelChunks) {
          const part = atob(chunk);
          const bytes = new Uint8Array(part.length);
          for (let j=0;j<part.length;j++) bytes[j] = part.charCodeAt(j);
          module.FS.write(stream,bytes,0,bytes.length,offset);
          offset += bytes.length;
        }
      } finally { module.FS.close(stream); }
      if (offset !== globalThis.clipModelByteCount || offset < 30000000 || offset > 35000000) throw new Error("Offline voice model missing or incomplete.");
      const status = module.ccall("clip_prepare","number",[],[]);
      if (status !== 0) throw new Error(module.ccall("clip_error","string",[],[]));
      // The C++ context now owns the model; free the duplicate JS/FS buffers.
      globalThis.clipModelChunks = [];
      module.FS.unlink("/voice.bin");
      return module;
    })();
    return modelPromise;
  }

  window.clipWasmPrepare = async id => {
    try {
      await prepareModel();
      label("Offline voice ready");
      send(id,"ready","");
      return true;
    } catch (error) {
      label("Voice unavailable");
      send(id,"error",String(error.message||"Local voice preparation failed."));
      return false;
    }
  };

  window.clipWasmRun = async (id, encodedPCM, language = "auto") => {
    if (busy) return;
    busy = true;
    try {
      label("Transcribing offline…");
      const raw = atob(encodedPCM);
      if (raw.length < 11200 || raw.length > 960000 || raw.length%2) throw new Error("No clear speech detected.");
      const module = await prepareModel();
      label("Transcribing offline…");
      const ptr = module._malloc(raw.length);
      if (!ptr) throw new Error("Not enough memory to transcribe.");
      for (let i=0;i<raw.length;i++) module.HEAPU8[ptr+i] = raw.charCodeAt(i);
      let status;
      try { status = module.ccall("clip_transcribe","number",["number","number","string"],[ptr,raw.length/2,language]); }
      finally { module._free(ptr); }
      if (status !== 0) throw new Error(module.ccall("clip_error","string",[],[]));
      const text = module.ccall("clip_result","string",[],[]).trim();
      if (!text) throw new Error("No clear speech detected.");
      label("Voice ready");
      send(id,"result",text);
    } catch (error) {
      label("Voice unavailable");
      send(id,"error",String(error.message||"Local voice failed."));
    } finally { busy = false; }
  };
})();