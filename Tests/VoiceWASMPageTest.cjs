// Run the exact packaged page JavaScript in Node with WebKit message contract stubs.
// No network or SharedArrayBuffer is available; the engine is single-file and model is embedded.
const fs = require('fs');
const assert = require('assert');
globalThis.fetch = () => { throw new Error("Unexpected fetch attempt in local-only voice"); };
globalThis.SharedArrayBuffer = undefined;
globalThis.window = globalThis;
globalThis.document = {getElementById: () => ({textContent:""})};
let messages = [];
globalThis.webkit = {messageHandlers:{clipWasm:{postMessage: m=>messages.push(m)}}};
globalThis.createClipVoice = require("../VoiceWASMAssets/clip-voice.js");
require("../VoiceWASMAssets/clip-model.js");
require("../VoiceWASMAssets/infer.js");
(async()=>{
 const pcm = fs.readFileSync(process.argv[2]).toString("base64");
 const ready = await globalThis.clipWasmPrepare("test");
 assert.strictEqual(ready,true);
 assert.strictEqual(messages.length,1);
 assert.strictEqual(messages[0].type,"ready");
 messages = [];
 const start = Date.now();
 await globalThis.clipWasmRun("test", pcm, "auto");
 console.log("Warm automatic WebKit inference ms:",Date.now()-start);
 assert.strictEqual(messages.length,1);
 assert.strictEqual(messages[0].id,"test");
 assert.strictEqual(messages[0].type,"result");
 console.log("Local page result:",messages[0].text);
 assert.strictEqual(messages[0].text.toLowerCase().replace(/[.!?]+$/,''),'please send the blue report tomorrow');
 console.log("PASS: packaged local model chunks, JS bridge, actual engine, no fetch and no SharedArrayBuffer");
})().catch(error=>{console.error(error,messages);process.exit(1);});
