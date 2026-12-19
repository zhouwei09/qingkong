const { chromium } = require('../build/node_modules/playwright-core')
const {spawn,execFileSync}=require('node:child_process'), fs=require('node:fs'), path=require('node:path')
const assert=require('node:assert/strict')
const stress=process.env.STRESS==='1'
const jitter=process.env.LOCAL_JITTER==='1'
const folder='Tests/Logs/e2e/'
const url='http://127.0.0.1:8966/#ABCDEFGHJKLMNPQRSTUV'
const sleep=ms=>new Promise(r=>setTimeout(r,ms))
const median=list=>list.slice().sort((a,b)=>a-b)[Math.floor(list.length/2)]
let log
async function run(browser,mode,w,duration){
 const prefix=folder+mode+'-'+w+'-'+Date.now()
 const file=fs.createWriteStream(prefix+'.jsonl')
 log=(obj)=>file.write(JSON.stringify({at:Date.now(),...obj})+'\n')
 log({mode,w,duration,url,jitter,stress,seed:701})
 const b=spawn('build/bench',[mode,String(w)],{stdio:['ignore','pipe','pipe']})
 const enc=[],cpu=[],mem=[],fds=[]
 let ready,err,losses=0,opened=0,closed=0
 const started=new Promise((ok,no)=>{ready=ok;err=no})
 b.on('exit',(code)=>{if(code)err(new Error('bench exit '+code))})
 require('readline').createInterface({input:b.stdout}).on('line',line=>{
  log({server:line})
  const m=JSON.parse(line)
  if(m.t==='ready')ready()
  if(m.t==='connected')opened++
  if(m.t==='closed')closed++
  if(m.t==='encoder' && m.frames>0)enc.push(m.encodeP95ms)
 })
 b.stderr.on('data',data=>{losses+=(data.toString().match(/simulated packet loss/g)||[]).length;log({stderr:data.toString()})})
 const ctx=await browser.newContext({viewport:{width:1180,height:820},hasTouch:true})
 const page=await ctx.newPage()
 page.on('pageerror',e=>{log({error:String(e)});console.error(e)})
 page.on('console',e=>log({console:e.text()}))
 page.on('response',res=>log({url:res.url(),status:res.status()}))
 let timer
 try {
  await started
  await page.goto(url)
  await page.evaluate(()=>{
   mute=true; window.events=[];window.measure=()=>{
    const c=call
    const a=sound.createAnalyser();a.fftSize=256
    c.source.connect(a)
    const data=new Float32Array(256)
    let loud=false,white=false
    const tick=setInterval(()=>{
      if(call!==c)return clearInterval(tick)
      a.getFloatTimeDomainData(data)
      const on=data.some(x=>Math.abs(x)>.06)
      if(on&&!loud)events.push({audio:Date.now()})
      loud=on
    },4)
    const ctx=document.createElement('canvas').getContext('2d',{willReadFrequently:true})
    const frame=(now,m)=>{
      if(call!==c)return
      ctx.drawImage(video,20,20,2,2,0,0,2,2)
      const bright=ctx.getImageData(0,0,1,1).data[0]>130
      if(bright&&!white)events.push({video:Math.round(performance.timeOrigin+m.expectedDisplayTime)})
      white=bright
      video.requestVideoFrameCallback(frame)
    }
    video.requestVideoFrameCallback(frame)
    c.dc.addEventListener('message',e=>{if(e.data.startsWith('{'))events.push({...JSON.parse(e.data),rx:Date.now()})})
    window.getMedia=async()=>{
      const out={time:Date.now(),sound:sound.state,player:call.player?.paused}
      ;(await c.pc.getStats()).forEach(s=>{if(s.type==='inbound-rtp')out[s.kind]=s.toJSON?s.toJSON():s})
      return out
    }
   }
  })
  async function join(){
   const t=Date.now()
   await page.click('#join')
   await page.waitForFunction(()=>call?.shown && video.videoWidth>0 && call.source,null,{timeout:6500}).catch(async e=>{
    console.error(await page.locator('body').innerText());throw e})
   return Date.now()-t
  }
  const start=await join()
  await page.evaluate(()=>measure())
  timer=setInterval(()=>{
   try{
    const [pc,kb]=execFileSync('/bin/ps',['-p',String(b.pid),'-o','%cpu=,rss=']).toString().trim().split(/\s+/).map(Number)
    cpu.push(pc);mem.push(kb/1024)
    log({pc,kb})
   }catch{}
  },1000)
  await sleep(600)
  const before=await page.evaluate(()=>getMedia())
  log({before})
  await sleep(duration*1000)
  const after=await page.evaluate(()=>getMedia()),events=await page.evaluate(()=>window.events)
  clearInterval(timer)
  log({after,events})
  const lat=[],av=[]
  for(const e of events.filter(e=>e.t==='marker')){
   const v=events.find(x=>x.video>=e.ms && x.video<e.ms+700)
   const a=events.find(x=>x.audio>=e.ms && x.audio<e.ms+700)
   if(v)lat.push(v.video-e.ms)
   if(a&&v)av.push(a.audio-v.video)
  }
  const fps=1000*(after.video.framesDecoded-before.video.framesDecoded)/(after.time-before.time)
  const drops=after.video.framesDropped
  const reconnect=Date.now()
  await page.evaluate(()=>end('断开'))
  await sleep(200)
  await join()
  const resume=Date.now()-reconnect
  const summary={mode,w,stress,jitter,losses,fps:+fps.toFixed(2),drops,lat,videoMS:median(lat),av,audioMinusVideoMS:median(av),cpu:median(cpu),rssMB:median(mem),encode95MS:median(enc),start,resume,loss:after.video.packetsLost}
  console.log(JSON.stringify(summary));log({summary})
  assert.ok(lat.length&&av.length,'missing AV markers')
  assert.ok(fps>=50)
  if(jitter)assert.ok(losses>0)
  assert.ok(after.audio.totalSamplesReceived>before.audio.totalSamplesReceived && av.length>=duration*0.6)
  if(stress){
   const rivals=await Promise.all(Array.from({length:4},async()=>{
    const p=await ctx.newPage()
    await p.goto(url)
    const res=p.waitForResponse(r=>r.url().endsWith('/connect'))
    await p.click('#join')
    const status=(await res).status()
    await p.close()
    return status
   }))
   log({rivals})
   assert.deepEqual(rivals,[409,409,409,409])
   await page.bringToFront()
   await page.evaluate(()=>{
    window.echo=[]
    call.dc.addEventListener('message',({data})=>{if(data.startsWith('{')){const m=JSON.parse(data);if(m.t==='move')echo.push(m.i)}})
    for(let i=0;i<1000;i++)send({t:'move',x:(i%100)/100,y:(i%75)/75,i})
   })
   await page.waitForFunction(()=>echo.length===1000,null,{timeout:6000})
   const rx=await page.evaluate(()=>echo)
   log({rx})
   assert.deepEqual(rx,Array.from({length:1000},(_,i)=>i))
   const disabledAudio=await page.evaluate(async()=>{
    const v=video.currentTime
    call.source.disconnect()
    await new Promise(r=>setTimeout(r,600))
    call.source.connect(gain)
    return video.currentTime-v
   })
   assert.ok(disabledAudio>.2)
   log({disabledAudio})
   await page.evaluate(()=>{window.prior=call})
   const begin=Date.now()
   b.kill('SIGUSR1')
   await page.waitForFunction(()=>call!==prior&&call?.shown&&video.videoWidth>0,null,{timeout:20000})
   log({restartMS:Date.now()-begin})
   for(let i=0;i<10;i++){
    await page.evaluate(()=>end('断开'))
    await sleep(160)
    const ms=await join()
    const n=execFileSync('/usr/sbin/lsof',['-nP','-p',String(b.pid)]).toString().split('\n').filter(row=>/ (IPv4|IPv6) /.test(row)).length
    fds.push(n)
    log({reconnect:i,ms,n})
   }
   assert.ok(Math.max(...fds)-Math.min(...fds)<=3)
  }
  await page.evaluate(()=>end('断开'))
  await sleep(500)
  log({opened,closed,fds})
  assert.equal(opened,closed)
  if(stress)console.log({opened,closed,fds})
 }catch(e){log({failure:String(e)});throw e}
 finally{
  clearInterval(timer); await ctx.close();b.kill();await sleep(300);file.end()
 }
}
;(async()=>{
 const browser=await chromium.launch({executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--disable-background-networking','--no-first-run','--disable-sync','--no-proxy-server','--disable-extensions','--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1']})
 try{for(const m of (process.argv[2]||'normal').split(','))await run(browser,m,+(process.argv[3]||1920),+(process.argv[4]||5))}
 finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1})
