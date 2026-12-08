import Foundation

/// LAN browser receiver, one page with two decoders.
///
/// - **WebCodecs** (HTTPS secure context): each access unit is decoded as it arrives and drawn to
///   the canvas as soon as it is decoded. When the oldest undecoded frame has waited longer than
///   the performance mode allows, the page drops to the next keyframe and asks the iPhone for one.
///   (A fixed "queue over 2 frames" rule fired constantly on head-unit hardware decoders, which
///   normally hold 3–5 frames, and made HTTPS stutter more than HTTP.) In automatic mode, repeated
///   skips switch this page to MSE for the rest of the browser session. Binary packets: 1 byte (1 = keyframe),
///   8 bytes big-endian arrival time in CarWithin' monotonic µs, then the AVCC/HVCC sample.
/// - **MSE** (HTTP fallback): fMP4 over WebSocket. Binary messages start with one byte:
///   2 = init segment, 1 = keyframe fragment, 0 = dependent fragment. The SourceBuffer is only
///   trimmed up to a keyframe it still holds (removing the only IDR froze H.264), latency is kept
///   down with playbackRate, and stalls or decode errors request a keyframe.
///
/// Touch is sent as the full list of held fingers (`touches`), so pinch and rotate work.
/// Errors and, with `?debug=1`, stats are reported back to the iPhone log.
/// The page reports its pixel size, refresh rate and H.265 support (`display`) so CarWithin can
/// follow the head unit's screen, and `struggling` when playback keeps hitching.
enum BrowserReceiverPage {
    /// Sent with hello/format. An open page from an older app build reloads itself,
    /// because its in-page reconnect would otherwise keep running the old script.
    static var version: String { "1.0.19-" + (CarWithinLanguage.isEnglish ? "en" : "zh") }
    static var html: Data {
        if CarWithinLanguage.isEnglish,
           let url = Bundle.main.url(forResource: "Receiver.en", withExtension: "html"),
           let page = try? String(contentsOf: url, encoding: .utf8) {
            return Data(page.replacingOccurrences(of: "\\#(version)", with: version).utf8)
        }
        return chineseHTML
    }
    private static let chineseHTML = Data(#"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<link rel="icon" href="data:,">
<title>CarWithin</title>
<style>
:root{color-scheme:dark}*{box-sizing:border-box}html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#05070b;color:#fff;font-family:-apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}
main{position:relative;width:100%;height:100%}video,canvas{position:absolute;inset:0;width:100%;height:100%;object-fit:contain;background:#000;pointer-events:none}
#testPreview{z-index:2;pointer-events:none}#touch{position:absolute;inset:0;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none}
#startPlayback{position:fixed;z-index:5;top:50%;left:50%;transform:translate(-50%,-50%);background:#0a84ff;font-size:17px;padding:12px 20px}
#top{position:fixed;z-index:3;left:16px;right:16px;top:14px;left:max(16px,env(safe-area-inset-left));right:max(16px,env(safe-area-inset-right));top:max(14px,env(safe-area-inset-top));display:flex;justify-content:space-between;align-items:flex-start;gap:10px;pointer-events:none}
.badge{padding:9px 13px;border-radius:14px;background:rgba(18,24,36,.82);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);font-size:14px}.dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:#ff9f0a;margin-right:8px}.ok .dot{background:#30d158}.bad .dot{background:#ff453a}
.toolbar{display:flex;flex-direction:column;align-items:flex-end;gap:8px}.actions{display:flex;gap:8px;align-items:center;justify-content:flex-end;flex-wrap:wrap}.actions>*{white-space:nowrap}button,a.chip{pointer-events:auto;border:0;border-radius:13px;padding:9px 13px;background:rgba(18,24,36,.82);color:#fff;font:inherit;font-size:14px;backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);cursor:pointer;text-decoration:none}
#stats{position:fixed;z-index:3;left:max(16px,env(safe-area-inset-left));top:calc(max(14px,env(safe-area-inset-top)) + 46px);font:12px/1.5 ui-monospace,Menlo,monospace;color:#d1d1d6;white-space:pre}
.tp{position:fixed;z-index:4;width:44px;height:44px;margin:-22px 0 0 -22px;border-radius:50%;border:3px solid rgba(255,255,255,.9);background:rgba(10,132,255,.35);pointer-events:none}
#status,#fast,#statsButton,#full{transition:opacity .3s,visibility .3s}
.idle #top:not(:focus-within) :is(#status,#fast,#statsButton,#full){opacity:0;visibility:hidden}
.fullscreen :is(#status,.actions,#stats,#startPlayback){display:none}
.fullscreen #top{justify-content:flex-end}
[hidden]{display:none!important}
</style>
</head>
<body><main><video id="video" muted autoplay playsinline disablepictureinpicture disableremoteplayback></video><canvas id="view" hidden></canvas><canvas id="hold" hidden></canvas><canvas id="testPreview" hidden></canvas><div id="touch"></div></main>
<div id="top"><div id="status" class="badge"><span class="dot"></span><span>正在连接 CarWithin…</span></div><div class="toolbar">
  <div class="actions"><a id="fast" class="chip" hidden>配置 HTTPS</a><button id="testPatternButton" type="button">测试画面</button><button id="statsButton">统计</button><button id="full">全屏</button></div>
  <button id="enableAudio" hidden>开启声音</button>
</div></div>
<div id="stats" class="badge" hidden></div>
<button id="startPlayback" hidden>开始播放</button>
<script>
/* This early check uses ES5 so even a restricted WebView can explain why playback cannot start. */
(function () {
  var label = document.getElementById('status').getElementsByTagName('span')[1];
  window.setTimeout(function () {
    if (!window.carWithinPlayerBooted) {
      label.textContent = '播放器未能启动。请更新车机浏览器或 Android System WebView，再打开本页。';
      document.getElementById('status').className = 'badge bad';
    }
  }, 1500);
}());
</script>
<script>
'use strict';
const PAGE_VERSION='\#(version)';
const connectionProtocol=location.protocol==='https:'?'HTTPS':'HTTP';
const $=s=>document.querySelector(s);
const video=$('#video'),view=$('#view'),hold=$('#hold'),testPreview=$('#testPreview'),testPatternButton=$('#testPatternButton'),touchLayer=$('#touch'),statusEl=$('#status'),label=statusEl.querySelector('span:last-child'),statsEl=$('#stats'),fastLink=$('#fast');
const MS=(/iPhone|iPad|iPod/.test(navigator.userAgent)&&window.ManagedMediaSource)||window.MediaSource||window.ManagedMediaSource;
const managedMSE=!!MS&&MS===window.ManagedMediaSource;
const startPlayback=$('#startPlayback'),enableAudio=$('#enableAudio');
function preference(storage,key,value){
 try{const store=window[storage];if(value===undefined)return store.getItem(key);store.setItem(key,value)}catch(e){}
 return null
}
const canMSE=!!MS&&typeof MS.isTypeSupported==='function';
const canWebCodecs=window.isSecureContext&&typeof VideoDecoder==='function'&&typeof VideoDecoder.isConfigSupported==='function'&&typeof EncodedVideoChunk==='function';
// iOS 16.x WebKit can expose WebCodecs but fail while decoding AVC samples with an avcC
// description. Use Annex-B with in-band SPS/PPS on iPhone/iPad; desktop keeps the AVCC path.
// ?avcc=1 forces the canonical AVC length-prefixed + avcC description path on iOS.
const forceAVCC=/[?&]avcc=1(?:&|$)/.test(location.search);
const useAnnexBWebCodecs=/iPhone|iPad|iPod/.test(navigator.userAgent)&&!forceAVCC;
// ?mse=1 forces the compatibility decoder (troubleshooting).
// Automatic mode remembers, for this browser session, that WebCodecs kept hitching here.
let useWebCodecs=canWebCodecs&&!/[?&]mse=1/.test(location.search)&&preference('sessionStorage','carwithin.mse')!=='1';
let nativeHLS=false,hlsStarting=false;
// Performance modes (set on the iPhone): how long a frame may wait for the decoder before the page
// skips to the next keyframe, and how far MSE may lag before it speeds up or jumps.
const PERF={
 auto:{lagMs:250,queue:12,fast:0.3,faster:0.8,jump:2},
 quality:{lagMs:700,queue:40,fast:0.8,faster:1.6,jump:4},
 speed:{lagMs:100,queue:5,fast:0.15,faster:0.4,jump:1}
};
let perfMode='auto',P=PERF.auto,showTouches=false;
// Hitches: skips to a keyframe or stall recoveries, newest last (ms timestamps).
let hitches=[],lastStruggle=0;
function hitch(reason){
 const now=performance.now();hitches.push(now);hitches=hitches.filter(t=>now-t<30000);
 if(useWebCodecs&&fmt&&perfMode==='auto'&&hitches.filter(t=>now-t<10000).length>=4&&
    tryMSE(fmt,'低延迟播放反复跳帧（'+reason+'）')){
  preference('sessionStorage','carwithin.mse','1');hitches=[];return}
 if(hitches.length>=5&&now-lastStruggle>60000){lastStruggle=now;send({type:'struggling',reason,count:hitches.length,decoder:useWebCodecs?'webcodecs':'mse'})}
}
const debug=/[?&]debug=1/.test(location.search);let debugTick=0,received=0;
let ws=null,fmt=null,shown=false,receiverReady=false,attempt=0,retryTimer=0,firstFrameTimer=0,lastKeyRequest=0,idleTimer=0,bytesIn=0;
// Clock sync with CarWithin (µs): offset = server − client, best of the lowest-RTT samples.
let clockOffset=null,bestRtt=Infinity,bestAt=0,latencies=[];
const nowUs=()=>performance.now()*1000;
const isIOSBrowser=/iPhone|iPad|iPod/.test(navigator.userAgent);
// iOS 16.x Safari: WebCodecs may be missing, or present but presenting only the first picture,
// and iPhone Safari has no MediaSource before iOS 17. Native HLS (<video src=.m3u8>) always works.
// iOS 16 therefore starts with HLS; ?wc=1 tries WebCodecs there, ?hls=1 forces HLS everywhere.
// A page that had to fall back remembers that for this tab (like ?mse=1 does).
const iosMajor=()=>{const m=navigator.userAgent.match(/OS (\d+)_/);return m?parseInt(m[1],10):0};
const canNativeHLS=isIOSBrowser&&!!(video.canPlayType('application/vnd.apple.mpegurl')||video.canPlayType('application/x-mpegURL'));
const forceNativeHLS=/[?&]hls=1(?:&|$)/.test(location.search);
const forceWebCodecs=/[?&]wc=1(?:&|$)/.test(location.search);
function wantsNativeHLS(){return canNativeHLS&&(forceNativeHLS||preference('sessionStorage','carwithin.hls')==='1')}
// iOS 16 default: CarWithin decodes the stream and sends JPEG frames over this WebSocket; the
// canvas shows them with a fraction of a second of latency. ?hls=1 uses native HLS instead,
// ?wc=1 tries WebCodecs, ?jpeg=1 forces this mode everywhere.
const forceJPEG=/[?&]jpeg=1(?:&|$)/.test(location.search);
function wantsJPEG(){return isIOSBrowser&&(forceJPEG||(iosMajor()&&iosMajor()<=16&&!forceWebCodecs&&!forceNativeHLS&&preference('sessionStorage','carwithin.hls')!=='1'))}
let jpegMode=false,jpegFrames=0,jpegCtx=null,jpegURL=null;
// JPEG frame rate normally comes from 输出设置 › 高级 on the iPhone; ?fps=5..60 overrides it
// for this page only (0 = use the iPhone setting).
const jpegFPSParam=(location.search.match(/[?&]fps=(\d+)/)||[])[1];
const jpegFPS=jpegFPSParam?Math.max(5,Math.min(60,parseInt(jpegFPSParam)||30)):0;
function rememberNativeHLS(){preference('sessionStorage','carwithin.hls','1')}
let recentForegroundInteraction=0;
function noteForegroundInteraction(){recentForegroundInteraction=performance.now()+30000}
function pageIsHidden(){
 if(!document.hidden)return false;
 // iOS 16 Safari can leave pageIsHidden() stale while the page is still the focused,
 // visible tab. Prefer the active-document signal and recent direct user interaction.
 if(isIOSBrowser&&document.hasFocus&&document.hasFocus())return false;
 if(isIOSBrowser&&performance.now()<recentForegroundInteraction)return false;
 return true;
}
function setStatus(text,state=''){label.textContent=text;statusEl.classList.toggle('ok',state==='ok');statusEl.classList.toggle('bad',state==='bad')}
function send(o){if(ws&&ws.readyState===1)ws.send(JSON.stringify(o))}
function report(type,text){send({type,text:String(text).slice(0,300)})}
let pageVersionMismatch=false;
function checkPageVersion(remote){
 if(remote===PAGE_VERSION)return true;
 if(!pageVersionMismatch){
  pageVersionMismatch=true;
  const message=`页面版本不匹配（本页 ${PAGE_VERSION}，接收端 ${remote||'未知'}），已停止自动刷新；请手动刷新一次页面`;
  report('error',message);setStatus(message,'bad');
 }
 return false;
}
// At most one request a second: every forced IDR is ~10× a normal frame, so asking faster than
// the decoder recovers floods it with keyframes. CarWithin itself resends until one arrives.
function askKey(reason){const now=performance.now();if(now-lastKeyRequest<1000)return;lastKeyRequest=now;send({type:'keyframe',reason})}
function wake(){document.body.classList.remove('idle');clearTimeout(idleTimer);idleTimer=setTimeout(()=>{if(shown)document.body.classList.add('idle')},3000)}
function holdFrame(){try{if(!useWebCodecs&&video.readyState>=2&&video.videoWidth){hold.width=video.videoWidth;hold.height=video.videoHeight;hold.getContext('2d').drawImage(video,0,0);hold.hidden=false}}catch(e){}}

// ---------- iPhone H.264 test stream (uses the real WebSocket video pipeline) ----------
let testPatternEnabled=false;
async function setTestPattern(enabled){
 try{
  const response=await fetch('/test-pattern?enabled='+(enabled?'1':'0'),{cache:'no-store'});
  if(!response.ok)throw new Error('HTTP '+response.status);
  await response.text();
  testPatternEnabled=enabled;
  testPatternButton.textContent=enabled?'关闭测试画面':'测试画面';
  setStatus(enabled?'iPhone H.264 测试源已启动，正在等待视频帧':'测试源已关闭，等待 CarPlay 视频流','ok');
 }catch(error){setStatus('测试源请求失败：'+(error&&error.message?error.message:String(error)),'bad')}
}
testPatternButton.addEventListener('click',()=>setTestPattern(!testPatternEnabled));

// ---------- optional CarPlay audio ----------
const AudioContextClass=window.AudioContext||window.webkitAudioContext;
const mseAudioClock=new Map(),activeAudio=new Set(),audioSchedule=new Map();
let audioContext=null,audioOffered=false,audioPackets=[],videoStamp=null,videoStampAt=0;
let audioGestureTimer=0;
function audioPlaying(){return audioOffered&&audioContext&&audioContext.state==='running'}
function canStartAudio(){return audioOffered&&shown&&(useWebCodecs||jpegMode||!video.paused)&&!pageIsHidden()}
let audioDropped=0;
function requestAudio(){if(receiverReady)send({type:'audio',enabled:canStartAudio()&&audioPlaying()})}
function clearAudio(){
 audioPackets=[];audioSchedule.clear();audioDropped=0;videoStamp=null;mseAudioClock.clear();
 for(const source of activeAudio){try{source.stop()}catch(e){}}
 activeAudio.clear();
}
function audioStateChanged(){
 clearTimeout(audioGestureTimer);audioGestureTimer=0;
 requestAudio();
 if(!canStartAudio()||!audioContext||audioPlaying()){
  enableAudio.hidden=true;
 }else if(enableAudio.hidden){
  // resume() can stay pending until the browser receives a user gesture.
  audioGestureTimer=setTimeout(()=>{enableAudio.hidden=!canStartAudio()||audioPlaying()},300);
 }
}
function ensureAudioPlayback(fromGesture=false){
 if(!canStartAudio()||!AudioContextClass){audioStateChanged();return}
 try{
  if(!audioContext){
   audioContext=new AudioContextClass();
   audioContext.addEventListener('statechange',audioStateChanged);
  }
  if(!audioPlaying())audioContext.resume().then(audioStateChanged).catch(e=>{
   if(fromGesture)report('error','无法开始伴音：'+e.message);
   audioStateChanged();
  });
  audioStateChanged();
 }catch(e){
  report('error','无法建立伴音播放器：'+e.message);
  audioOffered=false;audioStateChanged();
 }
}
enableAudio.onclick=()=>ensureAudioPlayback(true);
function packetTimestamp(u){
 const time=new DataView(u.buffer,u.byteOffset+1,8);
 return time.getUint32(0)*4294967296+time.getUint32(4);
}
function onAudioPacket(u){
 if(!audioPlaying()||u.length<17||pageIsHidden())return;
 audioPackets.push({u,stamp:packetTimestamp(u),arrival:performance.now()/1000});
 if(audioPackets.length>180){audioPackets.shift();audioDropped++}
}
function videoClock(){
 if(useWebCodecs)return videoStamp!==null&&performance.now()-videoStampAt<400?videoStamp:null;
 if(video.paused||!shown||video.readyState<2)return null;
 const index=Math.round(video.currentTime/frameSeconds);
 for(let offset=0;offset<4;offset++){
  const stamp=mseAudioClock.get(index-offset);
  if(stamp!==undefined)return stamp+offset*frameSeconds*1e6;
 }
 return null;
}
// Use video as a starting alignment hint. CarPlay often sends no new picture while its
// dashboard is static, so continuous audio must run on its own RTP/sample clock.
const audioBaseBuffer=0.18,audioMaxTarget=0.42,audioScheduleLimit=0.55,audioBacklogLimit=0.95;
function newAudioStream(rate,channels){
 return {rate,channels,target:audioBaseBuffer,lastAdjustment:0,underruns:0,gaps:0,last:null};
}
function adjustAudioBuffer(state,packet,previous,underrun){
 if(!previous)return;
 const sourceDelta=(packet.stamp-previous.stamp)/1e6;
 const jitter=packet.arrival-previous.arrival-sourceDelta;
 if(sourceDelta>0&&sourceDelta<0.65&&(underrun||jitter>0.06)){
  const extra=underrun?0.05:0.02;
  state.target=Math.min(audioMaxTarget,Math.max(state.target+extra,audioBaseBuffer+Math.min(0.24,Math.max(0,jitter))));
  state.lastAdjustment=packet.arrival;
 }else if(Math.abs(jitter)<0.025&&packet.arrival-state.lastAdjustment>8){
  state.target=Math.max(audioBaseBuffer,state.target-0.015);state.lastAdjustment=packet.arrival;
 }
}
function drainAudio(){
 if(!audioPlaying()||pageIsHidden())return;
 const clock=videoClock(),current=audioContext.currentTime;
 const pending=audioPackets;audioPackets=[];
 const deferred=new Set(),newest=new Map();
 for(const packet of pending)newest.set(packet.u[14],packet.stamp);
 for(const packet of pending){
  const u=packet.u,wire=new DataView(u.buffer,u.byteOffset,u.byteLength);
  const rate=wire.getUint32(9),channels=u[13],stream=u[14],frames=(u.length-15)/(2*channels);
  if(rate<8000||rate>48000||channels<1||channels>2||!Number.isInteger(frames)||frames<1||frames>4096){audioDropped++;continue}
  if(newest.get(stream)-packet.stamp>audioBacklogLimit*1e6){audioDropped++;continue}
  if(deferred.has(stream)){audioPackets.push(packet);continue}
  const duration=frames/rate;
  let state=audioSchedule.get(stream);
  if(!state){state=newAudioStream(rate,channels);audioSchedule.set(stream,state)}
  const previous=state.last,formatChanged=state.rate!==rate||state.channels!==channels;
  const elapsed=previous?(packet.stamp-previous.stamp)/1e6:0;
  if(previous&&!formatChanged&&elapsed<=0&&elapsed> -0.25){audioDropped++;continue}
  let gap=previous?elapsed-previous.duration:0;
  if(Math.abs(gap)<0.012)gap=0;
  const follows=!!previous&&!formatChanged&&elapsed>0&&gap<0.25;
  // Do not turn a burst of missing packets into a growing queue of silence.
  const continuous=follows?previous.end+Math.min(0.025,Math.max(0,gap)):0;
  const queued=!!previous&&previous.end>current;
  const underrun=follows&&continuous<current+0.004;
  // Defer excess future packets rather than dropping a valid burst just because a
  // frame is too far ahead to submit to Web Audio right now.
  if(continuous>current+audioScheduleLimit||(queued&&previous.end>current+audioScheduleLimit)){
   deferred.add(stream);audioPackets.push(packet);continue;
  }

  adjustAudioBuffer(state,packet,formatChanged?null:previous,underrun);
  if(underrun)state.underruns++;
  if(previous&&!formatChanged&&gap>0)state.gaps++;
  const lead=clock===null?0:(packet.stamp-clock)/1e6;
  const delay=Math.min(audioMaxTarget,Math.max(state.target,lead+0.08));
  const at=follows&&!underrun?continuous:Math.max(current+delay,previous?previous.end:0);
  // Keep the sender and output sample clocks aligned over long playback.
  const speed=Math.max(0.995,Math.min(1.005,1+(at-current-state.target)*0.04));
  const fadeFrames=!follows||underrun||gap>0?Math.min(frames,Math.ceil(rate*0.006)):0;
  const audio=audioContext.createBuffer(channels,frames,rate);
  for(let ch=0;ch<channels;ch++){
   const plane=audio.getChannelData(ch);
   for(let i=0;i<frames;i++){
    const gain=i<fadeFrames?i/fadeFrames:1;
    plane[i]=wire.getInt16(15+2*(i*channels+ch),true)/32768*gain;
   }
  }
  const source=audioContext.createBufferSource();
  source.buffer=audio;source.playbackRate.value=speed;
  source.connect(audioContext.destination);activeAudio.add(source);
  source.onended=()=>{activeAudio.delete(source);source.disconnect()};
  source.start(at);
  state.rate=rate;state.channels=channels;
  state.last={stamp:packet.stamp,arrival:packet.arrival,end:at+duration/speed,duration};
 }
}
// ---------- JPEG fallback (iOS 16) ----------
function onJPEGFrame(bytes){
 bytesIn+=bytes.byteLength;lastPacketAt=performance.now();
 const blob=new Blob([bytes],{type:'image/jpeg'});
 if(typeof createImageBitmap==='function'){createImageBitmap(blob).then(b=>{drawJPEG(b);b.close()}).catch(()=>drawJPEGViaImage(blob))}
 else drawJPEGViaImage(blob);
}
function drawJPEGViaImage(blob){
 if(jpegURL)URL.revokeObjectURL(jpegURL);
 jpegURL=URL.createObjectURL(blob);
 const img=new Image();
 img.onload=()=>drawJPEG(img);
 img.src=jpegURL;
}
// If no JPEG frame arrives (H.265 output, decoder failure, older server), fall back to the
// native HLS player instead of leaving the tab black.
let jpegWatchStarted=0;
function startJPEGWatch(){
 jpegWatchStarted=performance.now();
 const timer=setInterval(()=>{
  if(!jpegMode){clearInterval(timer);return}
  if(jpegFrames>0){clearInterval(timer);return}
  const t=performance.now()-jpegWatchStarted;
  if(t<5000)return;
  clearInterval(timer);
  report('error',`JPEG 模式 5 秒无画面（帧 ${jpegFrames}，编码 ${helloCodec||'未知'}），切换 Safari 原生 HLS`);
  jpegMode=false;rememberNativeHLS();teardown();boot();
 },1000);
}
function drawJPEG(bitmap){
 const w=bitmap.width,h=bitmap.height;
 if(!w||!h)return;
 if(view.width!==w||view.height!==h){view.width=w;view.height=h}
 (jpegCtx||(jpegCtx=view.getContext('2d',{alpha:false}))).drawImage(bitmap,0,0);
 jpegFrames++;lastDrawAt=performance.now();firstFrame();
}
function audioStats(){
 if(!audioPlaying())return [];
 const stats=[];
 for(const [id,state] of audioSchedule){
  if(!state.last)continue;
  const queued=Math.max(0,(state.last.end-audioContext.currentTime)*1000).toFixed(0);
  stats.push(`音频 ${id} PCM16 · ${state.rate/1000} kHz / ${state.channels} 声道 · 输出 ${audioContext.sampleRate/1000} kHz`,
   `缓冲 ${queued} / 目标 ${Math.round(state.target*1000)} ms · 欠载 ${state.underruns} · 缺口 ${state.gaps}`);
 }
 if(audioDropped)stats.push(`音频丢弃 ${audioDropped} 包`);
 return stats;
}
setInterval(drainAudio,20);

// ---------- connection ----------
function teardown(){
 clearTimeout(firstFrameTimer);
 if(ws){ws.onopen=ws.onmessage=ws.onclose=ws.onerror=null;try{ws.close()}catch(e){}ws=null}
 fmt=null;shown=false;receiverReady=false;clockOffset=null;bestRtt=Infinity;
 audioOffered=false;clearAudio();audioStateChanged();
 teardownMSE();teardownWC();
}
function restart(reason,notify=true){
 if(retryTimer)return;
 if(notify)report('error',reason);
 holdFrame();teardown();
 // Exponential backoff with ±20% jitter so several viewers do not reconnect in lockstep.
 const delay=Math.min(10000,500*2**attempt)*(0.8+Math.random()*0.4);attempt=Math.min(attempt+1,6);
 setStatus(`${reason}，${(delay/1000).toFixed(1)} 秒后重连…`,'bad');
 retryTimer=setTimeout(()=>{retryTimer=0;boot()},delay);
}
function boot(){
 window.carWithinPlayerBooted=true;
 // No WebCodecs and no MediaSource (iOS 16.0–16.3), or a decoder that already failed in this
 // tab: skip the low-latency attempt and connect straight into Safari's native HLS player.
 if(nativeHLS||wantsNativeHLS()){useWebCodecs=false;video.hidden=false;view.hidden=true;connect();return}
 if(jpegMode||wantsJPEG()){jpegMode=true;useWebCodecs=false;video.hidden=true;view.hidden=false;connect();return}
 video.hidden=useWebCodecs;view.hidden=!useWebCodecs;
 if(typeof WebSocket!=='function'){setStatus('此浏览器缺少 WebSocket。请更新车机浏览器或 Android System WebView。','bad');return}
 if(!useWebCodecs&&!canMSE){setStatus('此浏览器不支持 MediaSource；iOS 16.5 等旧版 Safari 请直接使用 HTTPS 默认模式（不要加 ?mse=1）。','bad');return}
 connect();
}
// Keep the same identity across socket reconnects, with a separate identity for each page.
const viewerBytes=new Uint8Array(16);
if(window.crypto&&typeof window.crypto.getRandomValues==='function'){window.crypto.getRandomValues(viewerBytes)}
else{for(let i=0;i<16;i++)viewerBytes[i]=Math.floor(Math.random()*256)}
viewerBytes[6]=(viewerBytes[6]&15)|64;viewerBytes[8]=(viewerBytes[8]&63)|128;
const viewerHex=Array.from(viewerBytes,b=>b.toString(16).padStart(2,'0')).join('');
const viewerID=viewerHex.replace(/^(........)(....)(....)(....)(............)$/,'$1-$2-$3-$4-$5');
async function startNativeHLS(reason){
 if(nativeHLS)return true;
 if(hlsStarting)return false;
 if(!canNativeHLS)return false;
 if(switchToHTTPForHLS()){setStatus('正在切换到 HTTP 接收页（原生 HLS 不需要 HTTPS）…');return false}
 hlsStarting=true;nativeHLS=true;useWebCodecs=false;
 // Heartbeats, screen report and audio only run once the page counts as ready.
 receiverReady=true;
 rememberNativeHLS();
 teardownWC();teardownMSE();view.hidden=true;video.hidden=false;
 report('info',`切换 Safari 原生 HLS：${reason}`);
 setStatus('正在启动 Safari 原生 HLS（首次约需 3–6 秒）…');
 send({type:'ready',decoder:'hls',viewer:viewerID,audioClock:!!AudioContextClass});
 report('info',`Safari 原生 HLS 编码：${helloCodec||'未知'}`);
 sendDisplay();requestAudio();
 try{
  const response=await fetch('/hls/start',{cache:'no-store'});
  if(!response.ok)throw new Error('HLS 服务 HTTP '+response.status);
  const result=await response.json();
  if(!result.url)throw new Error('HLS 地址缺失');
  const playlist=new URL(result.url,location.href).href;
  let ready=false;
  for(let i=0;i<40;i++){
   const check=await fetch(playlist,{cache:'no-store'});
   if(check.ok){const body=await check.text();if(body.includes('#EXT-X-STREAM-INF')){ready=true;break}}
   await new Promise(resolve=>setTimeout(resolve,500));
  }
  if(!ready)throw new Error('等待 HLS 关键帧超时');
  hlsURL=playlist;
  video.src=playlist;video.load();
  try{await video.play()}catch(e){if(e.name!=='AbortError')throw e}
  report('info','Safari 原生 HLS 播放列表已加载');
  hlsWatchdog();
  return true;
 }catch(error){
  report('error','Safari 原生 HLS 启动失败：'+error.message);
  setStatus('Safari 原生 HLS 启动失败：'+error.message,'bad');
  // Keep the connection; try again later instead of sitting on a dead player.
  nativeHLS=false;hlsURL='';
  if(!retryTimer)retryTimer=setTimeout(()=>{retryTimer=0;boot()},3000);
  return false;
 }finally{hlsStarting=false}
}
// ---------- native HLS playback keep-alive ----------
// A live playlist stops advancing when Safari's media loader gives up (404 on a reload, a
// stalled connection, or the tab having been backgrounded). The page then shows the last
// picture forever, and only a manual refresh loaded newer segments. Detect that and reload.
let hlsURL='',hlsLastTime=-1,hlsStallSince=0,hlsReloads=[];
function hlsReload(reason){
 const now=performance.now();hlsReloads=hlsReloads.filter(t=>now-t<60000);
 report('info','Safari 原生 HLS 重新加载：'+reason);
 if(hlsReloads.length>=4){
  // Reloading the same URL does not help any more: ask CarWithin for a fresh playlist.
  hlsReloads=[];nativeHLS=false;hlsURL='';
  try{video.pause();video.removeAttribute('src');video.load()}catch(e){}
  if(!retryTimer)retryTimer=setTimeout(()=>{retryTimer=0;boot()},1000);
  return
 }
 hlsReloads.push(now);
 try{
  const end=video.buffered&&video.buffered.length?video.buffered.end(video.buffered.length-1):0;
  if(end>video.currentTime+0.5){video.currentTime=end-0.05;video.play().catch(()=>{})}
  else{video.load();video.play().catch(()=>{})}
 }catch(e){}
}
setInterval(()=>{
 if(!nativeHLS||!hlsURL||pageIsHidden()||video.paused||video.ended||video.readyState<2)return;
 const now=performance.now(),t=video.currentTime;
 if(Math.abs(t-hlsLastTime)>0.04){hlsLastTime=t;hlsStallSince=0;return}
 if(!hlsStallSince){hlsStallSince=now;return}
 // TARGETDURATION is 1 s; give the loader two targets before deciding it is stuck.
 if(now-hlsStallSince>2000){hlsStallSince=0;hitch('HLS 停滞');hlsReload('播放位置 2 秒未前进')}
},1000);
video.addEventListener('error',()=>{
 if(!nativeHLS)return;
 const e=video.error;report('error','Safari 原生 HLS 播放失败：'+(e&&e.message?e.message:(e?e.code:'未知错误'))+'，编码 '+(helloCodec||'未知')+'，正在重新加载');
 setStatus('Safari 原生 HLS 播放失败：'+(e&&e.message?e.message:'未知错误')+'。'+hlsCodecHint(),'bad');
 // Nothing ever loaded: on a self-signed HTTPS page Safari's media loader usually did not
 // accept the certificate the user allowed for the page itself. Offer the certificate setup.
 if(video.readyState<2&&hlsReloads.length>=2){fastLink.href='/https-setup';fastLink.hidden=false;setStatus('HLS 无法加载：请先安装 HTTPS 证书（右上角「配置 HTTPS」），或改用 HTTP 地址打开本页','bad')}
 hlsReload('播放器错误');
});
video.addEventListener('ended',()=>{if(nativeHLS)hlsReload('直播被当作点播结束')});
// The native player gives no error while it is still waiting for the first segment (for example
// when its loader did not accept the page's certificate). Report what it is doing after a while,
// so the iPhone log shows a stuck loader instead of an unexplained black screen.
let hlsWatchStarted=0;
function hlsWatchdog(){
 hlsWatchStarted=performance.now();
 const timer=setInterval(()=>{
  if(!nativeHLS||!hlsURL){clearInterval(timer);return}
  const q=video.getVideoPlaybackQuality?video.getVideoPlaybackQuality():null;
  const frames=q&&typeof q.totalVideoFrames==='number'?q.totalVideoFrames:-1;
  if(frames>0){clearInterval(timer);return}
  if(video.error)return; // the error listener reports and reloads
  const t=performance.now()-hlsWatchStarted;
  // iOS 16 Safari sometimes defers a reloaded stream until the page gets a gesture. A tap
  // anywhere (or the button) starts it; without that the tab stays black until an app switch.
  if(t>=4000&&video.paused&&!pageIsHidden())startPlayback.hidden=false;
  if(t<8000)return;
  clearInterval(timer);
  report('error',`Safari 原生 HLS ${Math.round(t/1000)} 秒无画面（就绪 ${video.readyState}，网络 ${video.networkState}，帧 ${frames}，编码 ${helloCodec||'未知'}，协议 ${location.protocol}）`);
  setStatus(hlsCodecHint(),'bad');
 },1000);
}
// Safari's media loader does not use the certificate exception Safari granted to a self-signed
// HTTPS page, so native HLS stays black there. CarWithin serves the same page over plain HTTP;
// moving there costs nothing for HLS (it needs no secure context). Probe the HTTP listener with
// an image first, so a closed port cannot trap the viewer on an error page.
let httpPort=0,localTLS=false,httpSwitchTried=false,helloCodec='';
function hlsCodecHint(){
 if(helloCodec.indexOf('H.265')>=0)return 'Safari 无法解码这段 H.265：请在 CarWithin 里改用 H.264 后重启 CarPlay';
 return 'HLS 解码失败：请把手机上 /log?tail=100 的内容发给我';
}
function switchToHTTPForHLS(){
 if(location.protocol!=='https:'||!localTLS||!httpPort||httpSwitchTried||/[?&]stay=1(?:&|$)/.test(location.search))return false;
 if(preference('sessionStorage','carwithin.httpTried')==='1')return false;
 httpSwitchTried=true;
 const url=`http://${location.hostname}:${httpPort}/${location.search}`;
 setStatus('正在检测 HTTP 接收页…');
 const img=new Image();let done=false;
 // httpSwitchTried stays true: the HTTP listener is unreachable, so keep using this page.
 const stay=()=>{if(done)return;done=true;setStatus('正在启动 Safari 原生 HLS（首次约需 3–6 秒）…'); startNativeHLS('HTTPS 保留')};
 img.onload=()=>{if(done)return;done=true;preference('sessionStorage','carwithin.httpTried','1');report('info','切换到 HTTP 接收页以使用原生 HLS');location.replace(url)};
 img.onerror=stay;
 setTimeout(stay,3000);
 img.src=`http://${location.hostname}:${httpPort}/pixel.png?t=${Date.now()}`;
 return true;
}
video.addEventListener('playing',()=>{if(nativeHLS){hold.hidden=true;firstFrame();hlsStallSince=0}});
function connect(){
 setStatus('正在连接 CarWithin…');
 ws=new WebSocket(`${location.protocol==='https:'?'wss':'ws'}://${location.host}/stream`);ws.binaryType='arraybuffer';
 ws.onopen=()=>{
  ping();
  if(wantsNativeHLS()&&!nativeHLS){startNativeHLS('iOS Safari 兼容模式');return}
  if(nativeHLS){
   // A WebSocket reconnect must not re-announce this page as an MSE viewer: that would make
   // CarWithin stop the HLS playlist this <video> is still playing.
   receiverReady=true;if(video.readyState>=2)shown=true;
  hold.hidden=true;
   send({type:'ready',decoder:'hls',viewer:viewerID,audioClock:!!AudioContextClass});sendDisplay();requestAudio();
   if(video.paused)video.play().catch(()=>{});
   return
  }
  if(jpegMode){
   receiverReady=true;setStatus('已连接，正在接收 JPEG 低延迟画面');
   send({type:'ready',decoder:'jpeg',jpegFPS:jpegFPS||undefined,viewer:viewerID,audioClock:!!AudioContextClass});sendDisplay();requestAudio();
   startJPEGWatch();
   return
  }
  const ready=()=>{
   receiverReady=true;setStatus('已连接，正在等待画面');
   send({type:'ready',decoder:useWebCodecs?'webcodecs':'mse',annexB:useWebCodecs&&useAnnexBWebCodecs,viewer:viewerID,audioClock:!!AudioContextClass});sendDisplay();requestAudio()
  };
  if(useWebCodecs){ready();return}
  setStatus('已连接，正在启动播放器…');bootMSE(ready)
 };
 ws.onmessage=e=>{if(typeof e.data==='string')onText(JSON.parse(e.data));else{const u=new Uint8Array(e.data);if(u[0]===3){onAudioPacket(u);return}if(u[0]===6){onJPEGFrame(u.subarray(1));return}if(nativeHLS||jpegMode)return;received++;useWebCodecs?onPacketWC(u):onBinaryMSE(u)}};
 ws.onclose=e=>restart(`连接已断开（WebSocket ${e.code}${e.reason?'：'+e.reason:''}）`,false);ws.onerror=()=>{};
}
function onText(m){
 if(m.type==='hello'){
  if(!checkPageVersion(m.page))return
  if(PERF[m.perf]){perfMode=m.perf;P=PERF[m.perf]}
  showTouches=!!m.showTouches;audioOffered=!!m.audio;ensureAudioPlayback();
  httpPort=typeof m.httpPort==='number'?m.httpPort:0;localTLS=!!m.localTLS;
  if(typeof m.codec==='string')helloCodec=m.codec;
  // The JPEG path only decodes H.264; H.265 output goes straight to native HLS.
  if(jpegMode&&helloCodec.indexOf('H.265')>=0){jpegMode=false;rememberNativeHLS();teardown();boot();return}
  // The first native-HLS attempt can run before this message arrives.
  if(nativeHLS&&video.readyState<2&&switchToHTTPForHLS())return;
  // Plain HTTP cannot run WebCodecs; offer the HTTPS page when CarWithin serves one.
  if(!canWebCodecs&&location.protocol==='http:'&&m.securePort>0){fastLink.href='/https-setup';fastLink.hidden=false}
  return}
 if(m.type==='fallback'){
 // CarPlay outputs H.265 (or the server lacks JPEG support): fall back to native HLS.
 if(jpegMode){jpegMode=false;rememberNativeHLS();teardown();boot();return}
 // CarWithin keeps sending access units while this page presents nothing: the decoder is
 // wedged without reporting an error. Only Safari has the native HLS escape hatch.
 if(isIOSBrowser&&canNativeHLS&&!nativeHLS)startNativeHLS(m.reason||'接收端检测到画面未更新');
 return}
 if(m.type==='pong'){
  if(typeof m.t0!=='number')return;
  const t3=nowUs(),rtt=t3-m.t0;
  if(rtt<=bestRtt*1.5||performance.now()-bestAt>30000){clockOffset=m.s-(m.t0+t3)/2;bestRtt=Math.min(rtt,bestRtt);bestAt=performance.now()}
  return}
 if(m.type==='status'){if(!shown)setStatus(m.text);return}
 if(m.type!=='format')return;
 if(!checkPageVersion(m.page))return
 fmt=m;
 if(nativeHLS)return;
 if(m.decoder==='webcodecs')configureWC(m);else formatMSE(m);
}
function ping(){if(ws&&ws.readyState===1)send({type:'ping',t0:nowUs()})}
setInterval(ping,1000);
function firstFrame(){
 if(shown)return;shown=true;attempt=0;hold.hidden=true;clearTimeout(firstFrameTimer);
 if(fmt)setStatus(`CarPlay ${fmt.width}×${fmt.height} · ${fmt.fps} · ${fmt.name} · ${connectionProtocol}`,'ok');
 else if(nativeHLS)setStatus(`CarPlay · Safari 原生 HLS · ${connectionProtocol}`,'ok');
 else if(jpegMode)setStatus(`CarPlay · JPEG 低延迟 · ${connectionProtocol}`,'ok');
 wake();
 if(useWebCodecs)ensureAudioPlayback();
}
function tryMSE(m,reason){
 if(!useWebCodecs||!canMSE||!MS.isTypeSupported('video/mp4; codecs="'+m.codec+'"'))return false;
 report('info',reason+'，切换兼容播放器');
 useWebCodecs=false;h265Ok=null;teardown();boot();
 probeH265().then(v=>{h265Ok=v;sendDisplay()});
 return true
}
function armFirstFrameTimer(m){
 clearTimeout(firstFrameTimer);
 firstFrameTimer=setTimeout(()=>{
  if(shown)return;
  // iOS 16 Safari can configure WebCodecs and still never present a frame. MSE is not
  // available there either, so the only working decoder is the native HLS player.
  if(isIOSBrowser&&canNativeHLS){startNativeHLS('首帧超时');return}
  if(tryMSE(m,'低延迟首帧超时'))return;
  const hint=m.name==='H.265'?'，此浏览器可能不支持硬件 H.265，请改用 H.264':'';
  const message=`首帧超时（${useWebCodecs?'WebCodecs':'MSE'}）${hint}；已保持连接，不再自动重连`;
  report('error',message);setStatus(message,'bad');askKey('首帧超时后再次请求关键帧');
 },m.name==='H.265'?5000:8000);
}

// ---------- WebCodecs ----------
let decoder=null,wcConfig=null,wcWaiting=true,wcConfiguring=false,wcPending=[],ctx=null,wcDropped=0,framesDrawn=0,lastDrawAt=0,lastPacketAt=0;
let drawMs=0,drawCount=0,maxQueue=0;
// performance.now() of every chunk handed to the decoder and not yet output, oldest first.
let submitted=[],wcGeneration=0,wcSoftwareFallbackTried=false;
function b64(s){return Uint8Array.from(atob(s),c=>c.charCodeAt(0))}
function configureWC(m){
 const config={codec:m.codec,hardwareAcceleration:useAnnexBWebCodecs?'no-preference':'prefer-hardware',optimizeForLatency:true};
  if(isIOSBrowser)report('info',`Safari H.264 输入模式：${useAnnexBWebCodecs?'Annex-B（带内 SPS/PPS）':'AVC/AVCC（avcC description）'}；硬件策略=${config.hardwareAcceleration}`);
 if(m.description)config.description=b64(m.description);
 teardownWC();wcSoftwareFallbackTried=false;const generation=wcGeneration;wcConfiguring=true;armFirstFrameTimer(m);setStatus(`正在解码 ${m.name}…`);
 VideoDecoder.isConfigSupported(config).then(r=>{
  if(generation!==wcGeneration)return;
  if(!r.supported)throw new Error(`不支持 ${m.codec}`);
  report('info',`${navigator.userAgent.slice(0,140)}；WebCodecs ${m.codec} 支持=true`);
  wcConfig=r.config||config;startDecoder();wcConfiguring=false;
  // Start from the newest keyframe that arrived while configuring; older frames are stale.
  let start=-1;wcPending.forEach((u,i)=>{if(u[0]===1)start=i});
  const queued=start<0?[]:wcPending.slice(start);wcPending=[];queued.forEach(onPacketWC);
 }).catch(e=>{
  if(generation!==wcGeneration)return;
  wcConfiguring=false;wcPending=[];
  if(isIOSBrowser&&canNativeHLS){startNativeHLS('低延迟解码不可用：'+e.message);return}
  if(tryMSE(m,'低延迟解码不可用'))return;
  report('error','WebCodecs 不可用：'+e.message);teardown();
  setStatus(m.name==='H.265'?'此浏览器无法播放 H.265。请在 CarWithin 改用 H.264 后重启 CarPlay。':'此浏览器无法解码当前 H.264。请试用 720P、30 FPS，或更新车机浏览器。','bad');
  retryTimer=setTimeout(()=>{retryTimer=0;boot()},15000);
 });
}
function startDecoder(){
 ctx=ctx||view.getContext('2d',{alpha:false});
 const activeDecoder=new VideoDecoder({
  output(frame){
   if(decoder!==activeDecoder){frame.close();return}
   submitted.shift();
   // Draw at once: the compositor shows the newest canvas content at each refresh. Waiting for
   // requestAnimationFrame added a frame of latency and Safari throttles it, dropping frames.
   if(pageIsHidden()){frame.close();wcDropped++;return}
   const t=performance.now();draw(frame);drawMs+=performance.now()-t;drawCount++;
  },
  error(e){
   if(decoder!==activeDecoder)return;
   report('error','WebCodecs 解码错误：'+e.message);
   if(isIOSBrowser){startNativeHLS(e.message);return}
   // iOS 16 WebKit may advertise AVC support but fail at runtime. Retry once
   // with software decoding, and ignore late errors from a decoder already replaced.
   if(useAnnexBWebCodecs&&wcConfig&&wcConfig.hardwareAcceleration!=='prefer-software'&&!wcSoftwareFallbackTried){
    wcSoftwareFallbackTried=true;
    const failedDecoder=activeDecoder,generation=wcGeneration;
    const fallback={...wcConfig,hardwareAcceleration:'prefer-software'};
    report('info','Safari 硬件解码失败，正在切换软件解码');
    VideoDecoder.isConfigSupported(fallback).then(r=>{
     if(generation!==wcGeneration||decoder!==failedDecoder)return;
     if(!r.supported)throw new Error('软件解码不可用');
     wcConfig=r.config||fallback;
     try{if(failedDecoder.state!=='closed')failedDecoder.close()}catch(_){}
     report('info','Safari 软件解码配置已启用，等待关键帧');
     startDecoder();askKey('Safari 软件解码重试');
    }).catch(error=>{
     if(generation===wcGeneration&&decoder===failedDecoder){
      report('error','Safari 软件解码不可用：'+error.message);
      recoverWC();
     }
    });
    return;
   }
   recoverWC();
  }
 });
 decoder=activeDecoder;
 decoder.configure(wcConfig);wcWaiting=true;submitted=[];
}
function draw(f){
 if(view.width!==f.displayWidth||view.height!==f.displayHeight){view.width=f.displayWidth;view.height=f.displayHeight}
 ctx.drawImage(f,0,0);videoStamp=f.timestamp;videoStampAt=performance.now();
 if(clockOffset!==null){const l=(nowUs()+clockOffset-f.timestamp)/1000;if(l>-50&&l<5000)latencies.push(l)}
 f.close();framesDrawn++;lastDrawAt=performance.now();wcRecoveries=0;firstFrame();
}
function onPacketWC(u){
 if(u.length<10)return;
 if(wcConfiguring){if(wcPending.length<180)wcPending.push(u);return}
 if(!decoder||decoder.state!=='configured')return;
 const key=u[0]===1,ts=packetTimestamp(u),data=u.subarray(9);
 lastPacketAt=performance.now();
 // A hidden page shows nothing: skip decoding and resume at a keyframe when it is visible again.
 if(pageIsHidden()){wcWaiting=true;wcDropped++;return}
 maxQueue=Math.max(maxQueue,decoder.decodeQueueSize);
 if(wcWaiting){if(!key){wcDropped++;askKey('等待关键帧');return}wcWaiting=false}
 // A real backlog means this device decodes slower than it receives: skip to the next keyframe.
 // Judge by how long the oldest frame has waited, not by queue length: hardware decoders on
 // head units normally keep several frames in flight.
 const waited=submitted.length?performance.now()-submitted[0]:0;
 if(!key&&(waited>P.lagMs||submitted.length>P.queue)){wcWaiting=true;wcDropped++;submitted=[];askKey('解码积压');hitch('解码积压');return}
 try{decoder.decode(new EncodedVideoChunk({type:key?'key':'delta',timestamp:ts,data}));submitted.push(performance.now());bytesIn+=data.byteLength}
 catch(e){report('error','提交解码失败：'+e.message);recoverWC()}
}
function recoverWC(){
 if(!wcConfig)return;
 try{if(decoder&&decoder.state!=='closed')decoder.close()}catch(e){}
 startDecoder();askKey('解码器恢复');
}
function teardownWC(){
 wcGeneration++;
 try{if(decoder&&decoder.state!=='closed')decoder.close()}catch(e){}
 decoder=null;wcConfig=null;wcPending=[];wcConfiguring=false;
 // The canvas keeps the last picture while reconnecting.
}
// Packets keep arriving but nothing is drawn: the decoder is wedged. Rebuilding it once is
// normal on iOS 16; rebuilding it repeatedly without a single picture means WebCodecs cannot
// decode this stream here, and Safari must switch to native HLS instead of looping forever.
let wcRecoveries=0,wcSlowSeconds=0,wcSlowReceived=0,wcSlowDrawn=0;
setInterval(()=>{
 if(!useWebCodecs||!decoder||pageIsHidden()||!shown)return;
 const now=performance.now();
 if(now-lastPacketAt<1000&&now-lastDrawAt>2000){
  report('info','WebCodecs 无输出，重建解码器');lastDrawAt=now;
  if(++wcRecoveries>=2&&canNativeHLS){startNativeHLS('WebCodecs 连续无画面输出');return}
  recoverWC()
 }
},500);
// Decoding "succeeds" but yields a picture every few seconds while access units pour in.
setInterval(()=>{
 if(!useWebCodecs||!shown||pageIsHidden()||!canNativeHLS){wcSlowSeconds=0;wcSlowReceived=received;wcSlowDrawn=framesDrawn;return}
 const packets=received-wcSlowReceived,drawn=framesDrawn-wcSlowDrawn;
 wcSlowReceived=received;wcSlowDrawn=framesDrawn;
 // A quiet CarPlay screen sends few packets; only a stream that is received but not shown counts.
 wcSlowSeconds=packets>=5&&drawn<3?wcSlowSeconds+1:0;
 if(wcSlowSeconds>=3){wcSlowSeconds=0;report('error',`WebCodecs 收到 ${packets} 包但 3 秒内仅显示 ${drawn} 帧`);startNativeHLS('WebCodecs 画面几乎不更新')}
},1000);

// ---------- MSE ----------
let media=null,source=null,objectURL='',mediaTag=null,mediaOpenTimer=0,queue=[],keyTimes=[],nextPts=0,frameSeconds=1/60;
let dropUntilKey=false,jumpOnKey=false,pendingJump=null,lastKeyAt=0,stallSince=0,lastTime=-1,lastQuality=null;
function bootMSE(then){
 try{
  const candidate=media=new MS();
  candidate.addEventListener('sourceopen',()=>{
   if(media!==candidate)return;
   clearTimeout(mediaOpenTimer);then()
  },{once:true});
  if(managedMSE){
   video.disableRemotePlayback=true;
   try{video.srcObject=candidate}catch(e){
    objectURL=URL.createObjectURL(candidate);
    mediaTag=document.createElement('source');mediaTag.type='video/mp4';mediaTag.src=objectURL;
    video.appendChild(mediaTag);video.load()
   }
   video.play().catch(e=>{
    if(media===candidate&&e.name==='NotAllowedError'&&video.paused)startPlayback.hidden=false
   });
   mediaOpenTimer=setTimeout(()=>{
    if(media===candidate&&video.paused)startPlayback.hidden=false
   },1500)
  }else{
   mediaOpenTimer=setTimeout(()=>restart('浏览器未能打开视频播放器'),5000);
   objectURL=URL.createObjectURL(candidate);video.src=objectURL
  }
 }catch(e){restart('无法启动视频播放器：'+e.message)}
}
startPlayback.onclick=()=>{
 if(nativeHLS){
  video.play().catch(()=>{});
  setTimeout(()=>{if(nativeHLS&&video.readyState<2){try{video.load()}catch(e){}video.play().catch(()=>{})}},800);
  return
 }
 if(!media||!video.paused)return;
 video.play().catch(e=>{
  if(!media||e.name==='AbortError')return;
  report('error','无法播放：'+e.message);
  setStatus('无法播放，请点「开始播放」重试','bad')
 })
};
function teardownMSE(){
 clearTimeout(mediaOpenTimer);
 startPlayback.hidden=true;
 source=null;queue=[];keyTimes=[];nextPts=0;dropUntilKey=false;jumpOnKey=false;pendingJump=null;stallSince=0;lastTime=-1;
 if(media){try{if(media.readyState==='open')media.endOfStream()}catch(e){}media=null}
 if(video.srcObject)video.srcObject=null;
 if(mediaTag){mediaTag.remove();mediaTag=null}
 if(objectURL){video.removeAttribute('src');try{video.load()}catch(e){}URL.revokeObjectURL(objectURL);objectURL=''}
}
function formatMSE(m){
 const mime=`video/mp4; codecs="${m.codec}"`,ok=MS.isTypeSupported(mime);
 report('info',`${navigator.userAgent.slice(0,140)}；MSE ${m.codec} 支持=${ok}`);
 if(!ok){
  report('error',`不支持 ${mime}`);holdFrame();teardown();
  setStatus(m.name==='H.265'?'此浏览器不支持 H.265。请在 CarWithin 改用 H.264 后重启 CarPlay。':'此浏览器不支持当前 H.264。请试用 720P、30 FPS，或更新车机浏览器。','bad');
  // Retry slowly: once the iPhone switches codec this page recovers by itself.
  if(!retryTimer)retryTimer=setTimeout(()=>{retryTimer=0;boot()},15000);return}
 try{source=media.addSourceBuffer(mime)}catch(e){restart('无法创建解码器：'+e.message);return}
 source.mode='sequence';frameSeconds=(m.duration||1500)/(m.timescale||90000);
 source.addEventListener('updateend',afterUpdate);
 source.addEventListener('error',()=>restart('解码缓冲区错误'));
 setStatus(`正在解码 ${m.name}…`);armFirstFrameTimer(m);
}
function onBinaryMSE(u){
 if(u.length<2)return;
 const timed=u[0]===4||u[0]===5;
 if(timed&&u.length<10)return;
 const kind=timed?u[0]-4:u[0],stamp=timed?packetTimestamp(u):null;
 if(dropUntilKey){if(kind===0)return;dropUntilKey=false}
 queue.push({kind,stamp,body:u.subarray(timed?9:1)});pump()}
function trim(force){
 const b=source.buffered;if(!b.length)return false;
 const start=b.start(0),now=video.currentTime;let cut=null;
 // Only cut up to a keyframe that stays in the buffer; everything after it decodes on its own.
 // Stay well clear of the playhead: removing the displayed frame can detach Safari's renderer.
 for(const k of keyTimes)if(k<=now-(force?0.05:4))cut=k;
 if(cut===null||cut-start<(force?0.1:8))return false;
 // Half a frame of margin: cut is a float sum and must never land past the IDR's own timestamp.
 source.remove(start,cut-frameSeconds/2);keyTimes=keyTimes.filter(k=>k>=cut);return true;
}
function pump(){
 if(!source||source.updating||!media||media.readyState!=='open')return;
 if(trim(false))return;
 const item=queue.shift();if(!item)return;
 try{
  source.appendBuffer(item.body);bytesIn+=item.body.byteLength;
  if(item.kind===1){keyTimes.push(nextPts);if(keyTimes.length>12)keyTimes.shift();lastKeyAt=performance.now();if(jumpOnKey){pendingJump=nextPts;jumpOnKey=false}}
  if(item.kind!==2){
   if(item.stamp!==null){
    mseAudioClock.set(Math.round(nextPts/frameSeconds),item.stamp);
    if(mseAudioClock.size>2400)mseAudioClock.delete(mseAudioClock.keys().next().value);
   }
   nextPts+=frameSeconds;
  }
 }catch(e){
  if(e.name==='QuotaExceededError'){
   queue.unshift(item);
   // Nothing safe to trim: drop to the next keyframe rather than append frames with missing references.
   if(!trim(true)){const i=queue.findIndex((x,n)=>n>0&&x.kind!==0);queue=i<0?[]:queue.slice(i);if(!queue.length)dropUntilKey=true;askKey('浏览器缓冲区已满');jumpOnKey=true}}
  else restart('写入解码器失败：'+e.message);
 }
}
function afterUpdate(){
 if(pendingJump!==null&&source&&source.buffered.length){const t=pendingJump;pendingJump=null;if(t>video.currentTime+0.1)video.currentTime=t+frameSeconds/2}
 if(video.paused)video.play().catch(e=>{if(managedMSE&&media&&e.name==='NotAllowedError')startPlayback.hidden=false});
 pump();
}
video.addEventListener('loadeddata',firstFrame);
video.addEventListener('playing',()=>{startPlayback.hidden=true;firstFrame();ensureAudioPlayback()});
video.addEventListener('error',()=>{
 // Native HLS errors are handled by the keep-alive listener above (reload / restart).
 if(nativeHLS)return;
 if(useWebCodecs||!media)return;
 const e=video.error,codec=fmt?fmt.name:'视频';
 report('error',`${codec} 解码失败（${e?e.code:'?'} ${e&&e.message?e.message:''}）`);
 const hint=codec==='H.265'?'，可换浏览器或在 App 中改用 H.264':'，可换浏览器或调低分辨率和帧率';
 restart(`${codec} 解码失败${hint}`,false);
});
// Latency and stall control, 4 times per second.
setInterval(()=>{
 if(useWebCodecs||!source||!source.buffered.length)return;
 const b=source.buffered,end=b.end(b.length-1),now=video.currentTime,lag=end-now;
 if(now<b.start(0)-0.01){video.currentTime=b.start(0);return}
 const latest=keyTimes.length?keyTimes[keyTimes.length-1]:null;
 if(lag>P.jump){hitch('延迟过高');if(latest!==null&&latest>now+0.5)video.currentTime=latest+frameSeconds/2;else if(!jumpOnKey){jumpOnKey=true;askKey('延迟过高')}}
 video.playbackRate=lag>P.faster?1.5:lag>P.fast?1.15:1;
 // Playhead stuck although newer frames are buffered: the decoder is wedged.
 if(Math.abs(now-lastTime)<0.001&&lag>0.3&&!pageIsHidden()){
  if(!stallSince)stallSince=performance.now();
  const stuck=performance.now()-stallSince;
  if(stuck>1500&&!jumpOnKey){video.play().catch(()=>{});jumpOnKey=true;askKey('播放停滞');hitch('播放停滞')}
  if(stuck>6000){stallSince=0;restart('播放停滞')}
 }else stallSince=0;
 lastTime=now;
 // CarPlay sends one IDR per session: ask for a fresh one now and then so old data can be trimmed.
 if(performance.now()-lastKeyAt>20000&&end-b.start(0)>25){lastKeyAt=performance.now();askKey('定期刷新缓冲')}
},250);

// currentTime check fires then, so the picture stays frozen until the page is reloaded. Watch
// *presented frames* instead and repair the pipeline in place, without a manual refresh.
function bufferedEnd(){try{if(source&&source.buffered.length)return source.buffered.end(source.buffered.length-1);if(video.buffered&&video.buffered.length)return video.buffered.end(video.buffered.length-1)}catch(e){}return 0}
// requestVideoFrameCallback fires once per picture the browser actually presents, which is exactly
// the signal a frozen picture stops producing. Fall back to getVideoPlaybackQuality when absent.
let presentedCallbacks=0,hookedVideoFrames=false;
function hookVideoFrames(){
 if(hookedVideoFrames||typeof video.requestVideoFrameCallback!=='function')return;
 hookedVideoFrames=true;
 const onFrame=()=>{presentedCallbacks++;video.requestVideoFrameCallback(onFrame)};
 video.requestVideoFrameCallback(onFrame);
}
function presentedFrames(){
 if(jpegMode)return jpegFrames;
 if(useWebCodecs)return framesDrawn;
 hookVideoFrames();
 if(hookedVideoFrames)return presentedCallbacks;
 const q=video.getVideoPlaybackQuality?video.getVideoPlaybackQuality():null;
 return q&&typeof q.totalVideoFrames==='number'?q.totalVideoFrames:-1
}
let presentedAt=performance.now(),presentedValue=-1,freezeSince=0,freezeStage=0,freezeTimes=[];
function softRecover(reason){
 try{
  if(nativeHLS){hlsReload(reason);return}
  if(!useWebCodecs){
   const end=bufferedEnd();
   if(end>video.currentTime+0.02)video.currentTime=end-0.02;
   video.play().catch(()=>{});
  }else recoverWC();
 }catch(e){}
 askKey(reason);
}
setInterval(()=>{
 if(pageIsHidden()||!shown||!receiverReady)return;
 if(!useWebCodecs&&video.paused)return;
 const n=presentedFrames();if(n<0)return;
 const now=performance.now();
 if(n!==presentedValue){presentedValue=n;presentedAt=now;freezeSince=0;freezeStage=0;return}
 const idle=now-presentedAt;
 if(idle<3000)return;
 if(!freezeSince){
  freezeSince=now;freezeStage=1;lastKeyAt=0;
  report('error',`画面冻结 ${(idle/1000).toFixed(1)}s（${nativeHLS?'HLS':useWebCodecs?'WebCodecs':'MSE'}，就绪 ${video.readyState}，暂停 ${video.paused}，当前 ${(useWebCodecs?0:video.currentTime).toFixed(2)}，缓冲 ${(useWebCodecs?0:bufferedEnd()).toFixed(2)}，队列 ${queue.length}，追加中 ${source?source.updating:'-'}）→ 就地恢复`);
  softRecover('画面冻结');return
 }
 if(now-freezeSince<2500||freezeStage>1)return;
 freezeStage=2;freezeTimes=freezeTimes.filter(t=>now-t<120000);freezeTimes.push(now);
 report('error',`画面仍未恢复（${((now-presentedAt)/1000).toFixed(1)}s，2 分钟内第 ${freezeTimes.length} 次）→ 自动重建播放器`);
 // Keep the WebSocket alive. Restarting the receiver connection on a decoder stall
 // can look like a page refresh and creates a reconnect storm on Safari 16.x.
 // Recover only the decoder and request an IDR; never tear down the page connection here.
 softRecover('持续冻结，保持连接并恢复解码器');
 freezeStage=3;
 setStatus('视频暂时冻结，正在保持连接并等待关键帧','bad');
},500);
// Heartbeat: the iPhone log then knows whether packets reached this page and whether pictures moved.
setInterval(()=>{
 if(!receiverReady)return;
 send({type:'hb',frames:presentedFrames(),hidden:pageIsHidden(),focused:document.hasFocus?document.hasFocus():null,visibility:document.visibilityState,rs:video.readyState,ct:useWebCodecs?0:video.currentTime,be:useWebCodecs?0:bufferedEnd(),paused:useWebCodecs?false:video.paused,q:queue.length,up:useWebCodecs?false:!!(source&&source.updating)});
},2000);


// ---------- stats ----------
let lastStatsAt=performance.now(),lastDrawn=0;
setInterval(()=>{
 const t=performance.now(),dt=(t-lastStatsAt)/1000;lastStatsAt=t;
 if(statsEl.hidden&&!debug){bytesIn=0;latencies=[];return}
 let lines;
 if(jpegMode){
  lines=[`${connectionProtocol} · JPEG 低延迟${jpegFPS?' '+jpegFPS+' fps':''} · ${perfMode}`,`显示 ${((jpegFrames-lastDrawn)/dt).toFixed(0)} fps · 累计 ${jpegFrames} 帧`];
  lastDrawn=jpegFrames;
 }else if(useWebCodecs){
  const sorted=latencies.slice().sort((a,b)=>a-b),p=q=>sorted.length?sorted[Math.min(sorted.length-1,Math.floor(q*sorted.length))].toFixed(0):'-';
  lines=[`${connectionProtocol} · ${fmt?fmt.name+' '+fmt.codec:'-'} · 性能 ${perfMode}`,`显示 ${((framesDrawn-lastDrawn)/dt).toFixed(0)} fps · 跳过 ${wcDropped} · 解码队列最大 ${maxQueue} · 卡顿 ${hitches.length}/30s`,
   `画面延迟 中位 ${p(0.5)} ms · P95 ${p(0.95)} ms · 绘制 ${drawCount?(drawMs/drawCount).toFixed(1):'-'} ms · RTT ${bestRtt<Infinity?(bestRtt/1000).toFixed(0):'-'} ms`,`码率 ${(bytesIn*8/dt/1e6).toFixed(1)} Mbps`];
  lastDrawn=framesDrawn;wcDropped=0;drawMs=0;drawCount=0;maxQueue=0;
 }else{
  const q=video.getVideoPlaybackQuality?video.getVideoPlaybackQuality():null;
  let fps='-',drop='-';if(q&&lastQuality){fps=((q.totalVideoFrames-lastQuality.totalVideoFrames)/dt).toFixed(0);drop=q.droppedVideoFrames-lastQuality.droppedVideoFrames}lastQuality=q;
  const b=source&&source.buffered.length?source.buffered:null,lag=b?Math.max(0,b.end(b.length-1)-video.currentTime):0,span=b?b.end(b.length-1)-b.start(0):0;
  lines=[`${connectionProtocol} · ${fmt?fmt.name+' '+fmt.codec:'-'} · 性能 ${perfMode}`,`显示 ${fps} fps · 丢帧 ${drop}`,`缓冲延迟 ${(lag*1000).toFixed(0)} ms · 倍速 ${video.playbackRate}`,`码率 ${(bytesIn*8/dt/1e6).toFixed(1)} Mbps · 缓存 ${span.toFixed(1)} s`];
 }
 const audio=audioStats();
 statsEl.textContent=lines.concat(audio).join('\n');bytesIn=0;latencies=[];
 // ?debug=1 mirrors the stats into the iPhone log every 5 s.
 if(debug&&++debugTick%5===0){
  report('info',lines.join(' | ')+` | 收=${received} 隐藏=${pageIsHidden()}`);
  if(audio.length)report('info',audio.join(' | '));
 }
},1000);

// ---------- input ----------
const fingers=new Map();let nextFingerId=0;
function picture(){
 // The canvas carries the picture in WebCodecs and JPEG modes; the <video> element only in
 // MSE/native HLS. A hidden element reports a zero rect, which collapsed every touch to one corner.
 const canvasMode=useWebCodecs||jpegMode;
 const el=canvasMode?view:video,r=el.getBoundingClientRect();
 const vw=(canvasMode?view.width:video.videoWidth)||16,vh=(canvasMode?view.height:video.videoHeight)||9;
 const s=Math.min(r.width/vw,r.height/vh),w=vw*s,h=vh*s;return{x0:r.left+(r.width-w)/2,y0:r.top+(r.height-h)/2,w,h}
}
function sendFingers(){
 const p=picture(),points=[];
 for(const f of fingers.values())points.push({id:f.id,x:Math.max(0,Math.min(1,(f.cx-p.x0)/p.w)),y:Math.max(0,Math.min(1,(f.cy-p.y0)/p.h))});
 send({type:'touches',points});
}
function moveDot(f){if(f.dot){f.dot.style.left=f.cx+'px';f.dot.style.top=f.cy+'px'}}
function addFinger(key,x,y){
 if(fingers.size>=10||fingers.has(key))return;
 const f={id:nextFingerId,cx:x,cy:y,dot:null};nextFingerId=(nextFingerId+1)&255;
 if(showTouches){f.dot=document.createElement('div');f.dot.className='tp';document.body.appendChild(f.dot);moveDot(f)}
 fingers.set(key,f);
}
function updateFinger(key,x,y){
 const f=fingers.get(key);if(!f)return;
 f.cx=x;f.cy=y;moveDot(f);
}
function removeFinger(key){
 const f=fingers.get(key);if(!f)return;
 if(f.dot)f.dot.remove();fingers.delete(key);
}
// iOS Safari uses native Touch Events; desktop browsers retain Pointer Events.
if(/iPhone|iPad|iPod/.test(navigator.userAgent)){
 touchLayer.addEventListener('touchstart',e=>{
  noteForegroundInteraction();
  // A gesture is also the wake-up call a deferred reload needs (see the HLS watchdog).
  if(nativeHLS&&(video.paused||video.readyState<2)){video.play().catch(()=>{})}
  for(const t of e.changedTouches)addFinger('t'+t.identifier,t.clientX,t.clientY);
  sendFingers();e.preventDefault();wake();
 },{passive:false});
 touchLayer.addEventListener('touchmove',e=>{
  for(const t of e.changedTouches)updateFinger('t'+t.identifier,t.clientX,t.clientY);
  sendFingers();e.preventDefault();
 },{passive:false});
 const endTouches=e=>{
  for(const t of e.changedTouches)removeFinger('t'+t.identifier);
  sendFingers();e.preventDefault();
 };
 touchLayer.addEventListener('touchend',endTouches,{passive:false});
 touchLayer.addEventListener('touchcancel',endTouches,{passive:false});
}else{
 touchLayer.addEventListener('pointerdown',e=>{
  addFinger(e.pointerId,e.clientX,e.clientY);
  try{touchLayer.setPointerCapture(e.pointerId)}catch(_){}
  sendFingers();e.preventDefault();wake();
 });
 touchLayer.addEventListener('pointermove',e=>{
  if(!fingers.has(e.pointerId))return;
  updateFinger(e.pointerId,e.clientX,e.clientY);sendFingers();e.preventDefault();
 });
 const lift=e=>{if(!fingers.has(e.pointerId))return;removeFinger(e.pointerId);sendFingers()};
 ['pointerup','pointercancel','lostpointercapture'].forEach(n=>touchLayer.addEventListener(n,lift));
}
touchLayer.addEventListener('contextmenu',e=>e.preventDefault());
document.addEventListener('mousemove',wake);
document.addEventListener('visibilitychange',()=>{
 const hidden=pageIsHidden();
 if(hidden)clearAudio();
 ensureAudioPlayback();
 if(!hidden&&nativeHLS&&hlsURL){hlsStallSince=0;video.play().catch(()=>{});if(video.readyState<2)hlsReload('页面回到前台')}
 if(hidden&&fingers.size){fingers.forEach(f=>{if(f.dot)f.dot.remove()});fingers.clear();send({type:'touches',points:[]})}
 if(!hidden&&useWebCodecs&&decoder){wcWaiting=true;askKey('页面回到前台')}
});
$('#full').onclick=()=>{const d=document.documentElement;(d.requestFullscreen||d.webkitRequestFullscreen||(()=>{})).call(d)};
function isFullscreen(){return !!(document.fullscreenElement||document.webkitFullscreenElement)}
function fullscreenChanged(){document.body.classList.toggle('fullscreen',isFullscreen());wake()}
document.addEventListener('fullscreenchange',fullscreenChanged);
document.addEventListener('webkitfullscreenchange',fullscreenChanged);
$('#statsButton').onclick=()=>{statsEl.hidden=!statsEl.hidden;preference('localStorage','carplays.stats',statsEl.hidden?'0':'1')};
if(preference('localStorage','carplays.stats')==='1'||debug)statsEl.hidden=false;
if(!canWebCodecs&&location.protocol==='https:')report('info','HTTPS 页面但浏览器没有 WebCodecs，使用 MSE');

// ---------- screen report ----------
// Pixel size, refresh rate and hardware H.265 support, so CarWithin can size CarPlay to this
// screen. Sent on connect and again when the window settles after a resize (fullscreen, split).
let refreshHz=0,h265Ok=null,resizeTimer=0;
function measureRefresh(){
 if(pageIsHidden())return;let n=0,t0=0;
 const step=t=>{if(!t0)t0=t;n++;if(t-t0<1000){requestAnimationFrame(step);return}
  refreshHz=Math.round((n-1)*1000/(t-t0));sendDisplay()};
 requestAnimationFrame(step);
}
async function probeH265(){
 const c='hvc1.1.6.L123.B0';
 try{if(useWebCodecs&&typeof VideoDecoder.isConfigSupported==='function'){const r=await VideoDecoder.isConfigSupported({codec:c,hardwareAcceleration:'prefer-hardware'});if(r.supported)return true}}catch(e){}
 try{return !!(MS&&MS.isTypeSupported(`video/mp4; codecs="${c}"`))}catch(e){return false}
}
function sendDisplay(){
 if(!receiverReady||!ws||ws.readyState!==1||h265Ok===null)return;
 const dpr=window.devicePixelRatio||1;
 send({type:'display',w:Math.round(innerWidth*dpr),h:Math.round(innerHeight*dpr),dpr,
  sw:Math.round(screen.width*dpr),sh:Math.round(screen.height*dpr),hz:refreshHz,h265:h265Ok,
  fullscreen:isFullscreen(),ua:navigator.userAgent.slice(0,160)});
}
probeH265().then(v=>{h265Ok=v;sendDisplay()});
measureRefresh();
window.addEventListener('resize',()=>{clearTimeout(resizeTimer);resizeTimer=setTimeout(sendDisplay,1500)});
boot();
</script></body></html>
"""#.utf8)
}
