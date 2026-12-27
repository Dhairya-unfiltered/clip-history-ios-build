const fs=require('fs'),vm=require('vm'),assert=require('assert');
const source=fs.readFileSync('KeyboardExtension/KeyboardVoiceSession.swift','utf8');
const config=fs.readFileSync('KeyboardExtension/SarvamVoiceStream.swift','utf8');
const cap=Number(config.match(/static let maxCaptureSeconds = (\d+)/)[1]);
assert(cap>=300,'Native duration cap must be at least five minutes');
const code=source.match(/<script>\s*([\s\S]*?)<\/script>/)[1]
    .split(String.raw`\(SarvamEnvelope.maxCaptureSeconds * 1000)`).join(String(cap*1000));
let events=[],processor,stops=0,timers=[],button={hidden:true},status={};
class MockContext {
 constructor(){this.state='suspended';this.sampleRate=48000}
 resume(){this.state='running';return Promise.resolve()}
 createMediaStreamSource(){return {connect(){},disconnect(){}}}
 createScriptProcessor(){return processor={connect(){},disconnect(){}}}
 createGain(){return {gain:{value:1},connect(){},disconnect(){}}}
 close(){return Promise.resolve()}
}
const track={stop(){stops++}},window={AudioContext:MockContext,addEventListener(){},webkit:{messageHandlers:{clipVoice:{postMessage(x){events.push(x)}}}}};
const ctx={window,navigator:{mediaDevices:{getUserMedia:async()=>({getTracks:()=>[track]})}},document:{getElementById:id=>id==='resume'?button:status,addEventListener(){}},performance:{now:()=>50},setTimeout:(f,ms)=>(timers.push({f,ms}),timers.length),clearTimeout(){},setInterval:()=>1,clearInterval(){},btoa:s=>Buffer.from(s,'binary').toString('base64')};
vm.runInNewContext(code,ctx);
(async()=>{
 await window.clipStart('test');
 assert(!events.some(x=>x.type==='started'),'Must not indicate recording before actual PCM');
 processor.onaudioprocess({inputBuffer:{getChannelData:()=>new Float32Array(1024).fill(.05)}});
 assert.deepStrictEqual(events.map(x=>x.type),['started','pcm']);
 processor.onaudioprocess({inputBuffer:{getChannelData:()=>new Float32Array(1024)}});
 assert.equal(events.filter(x=>x.type==='started').length,1,'Only one ready cue');
 window.clipStop('test',true);
 assert.equal(stops,1);assert.equal(events.at(-1).type,'done');
 await window.clipStart('cancelled');window.clipStop('cancelled',false);
 assert.equal(stops,2);assert.equal(events.filter(x=>x.type==='done').length,1);
 await window.clipStart('limit');
 processor.onaudioprocess({inputBuffer:{getChannelData:()=>new Float32Array(1024).fill(.05)}});
 const hardStop=timers.at(-1);
 assert.equal(hardStop.ms,cap*1000);
 hardStop.f();
 assert.equal(stops,3);
 assert.equal(events.at(-1).type,'done');
 assert.equal(events.at(-1).data,'limit');
 window.clipStop('limit',true);
 assert.equal(stops,3,'Timed completion must be exactly once');
 console.log('PASS: PCM readiness, Stop/Cancel and five-minute graceful auto-stop');
})().catch(e=>{console.error(e);process.exit(1)});
