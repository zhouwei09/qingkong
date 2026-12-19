const { chromium } = require('../build/node_modules/playwright-core')
const {spawn}=require('node:child_process'),fs=require('node:fs'),path=require('node:path')
const assert=require('node:assert/strict')
process.env.TMPDIR=path.resolve('build/linktmp')
const filename='Tests/Logs/settings-'+Date.now()+'.jsonl'
const log=value=>fs.appendFileSync(filename,JSON.stringify({time:Date.now(),value})+'\n')
const record=value=>{log(value);console.log(value)}
const url='http://127.0.0.1:8966/#ABCDEFGHJKLMNPQRSTUV'

// Chromium generates real touch/pointer streams; the synthetic host echoes control messages in order.
async function checkGestures(page) {
  const cdp=await page.context().newCDPSession(page)
  await page.evaluate(()=>{
    window.replies=[]
    window.fullscreenExits=0
    for(const key of ['exitFullscreen','webkitExitFullscreen']){
      const exit=document[key]
      if(exit)document[key]=function(...args){fullscreenExits++;return exit.apply(this,args)}
    }
    call.dc.addEventListener('message',({data})=>{
      if(typeof data==='string' && data.startsWith('{')) replies.push(JSON.parse(data))
    })
  })
  const points=[[490,325],[690,325]]
  async function gesture(name,steps) {
    log({name,steps})
    for(const step of steps) {
      if(typeof step==='number') {await page.waitForTimeout(step);continue}
      const [type,...ps]=step
      await cdp.send('Input.dispatchTouchEvent',{type:'touch'+type,touchPoints:ps.map(([x,y],id)=>({x,y,id}))})
    }
    const result=await page.evaluate(async name=>{
      await new Promise(resolve=>requestAnimationFrame(resolve))
      send({t:'barrier',name})
      await new Promise((resolve,reject)=>{
        const deadline=performance.now()+2000
        function check(){
          if(replies.some(m=>m.t==='barrier' && m.name===name))resolve()
          else if(performance.now()>deadline)reject(Error('missing gesture echo '+name))
          else requestAnimationFrame(check)
        }
        check()
      })
      return {
        name,
        messages:replies.splice(0).filter(m=>m.t!=='barrier' && m.t!=='marker' && m.t!=='displays'),
        view:video.style.transform,
        tools:!nav.hidden,
        browserZoom:visualViewport.scale,
        scroll:scrollY,
        fullscreenExits
      }
    },name)
    record(result)
    assert.equal(result.tools,false)
    assert.equal(result.browserZoom,1)
    assert.equal(result.scroll,0)
    assert.equal(result.fullscreenExits,0)
    return result
  }

  // 1. Pinch apart zooms in to 2x and reveals mini-viewport radar + touch gesture HUD.
  const zoom=await gesture('pinch out zoom in',[['Start',...points],['Move',[390,325],[790,325]],['End']])
  assert.deepEqual(zoom.messages,[])
  assert.ok(zoom.view.includes('scale(2)'))
  assert.equal(await page.locator('#zoomBar').isHidden(),false)
  assert.equal(await page.locator('#gestureHud').isHidden(),false,'gestureHud did not appear on pinch zoom')
  assert.match(await page.innerText('#gestureHud'),/缩放 2\.0×/)
  const boxBeforePan=await page.evaluate(()=>document.querySelector('#zoomBox').style.transform)

  // 2. While zoomed, single-finger swipe pans viewport before lift with zero remote messages.
  await page.evaluate(()=>{
    video.addEventListener('pointermove',()=>{
      const firstMove=performance.now()
      video.addEventListener('viewportchange',()=>{
        window.panMS=performance.now()-firstMove
      },{once:true})
    },{once:true})
  })
  const pan=await gesture('zoomed single-finger pan before lift',[['Start',[590,325]],['Move',[640,375]]])
  assert.deepEqual(pan.messages,[])
  assert.ok(pan.view.includes('50px, 50px') && pan.view.includes('scale(2)'))
  const boxAfterPan=await page.evaluate(()=>document.querySelector('#zoomBox').style.transform)
  assert.notEqual(boxAfterPan,boxBeforePan,'mini viewport indicator did not track pan')
  const panMS=await page.evaluate(()=>window.panMS)
  record({pointerToTransformMS:panMS})
  assert.ok(Number.isFinite(panMS) && panMS<300)
  const lift=await gesture('lift after pan',[['End']])
  assert.equal(lift.view,pan.view)
  assert.deepEqual(lift.messages,[])

  // 3. While zoomed, two-finger parallel vertical swipe scrolls Mac page without changing pan/zoom.
  const vScroll=await gesture('zoomed two-finger vertical scroll',[['Start',...points],['Move',[490,275],[690,275]],['End']])
  assert.equal(vScroll.view,pan.view)
  assert.ok(vScroll.messages.length>0 && vScroll.messages.every(m=>m.t==='wheel'))
  assert.equal(vScroll.messages.reduce((sum,m)=>sum+m.dy,0),-100)
  assert.equal(await page.innerText('#gestureHud'),'滚动')

  // 4. While zoomed, two-finger parallel horizontal swipe scrolls Mac page horizontally.
  const hScroll=await gesture('zoomed two-finger horizontal scroll',[['Start',...points],['Move',[440,325],[640,325]],['End']])
  assert.equal(hScroll.view,pan.view)
  assert.ok(hScroll.messages.length>0 && hScroll.messages.every(m=>m.t==='wheel'))
  assert.equal(hScroll.messages.reduce((sum,m)=>sum+m.dx,0),-100)

  // 5. Third finger contact & 3-finger downward swipe do nothing and NEVER exit fullscreen.
  const third=await gesture('third contact swipe down',[['Start',...points,[800,325]],['Move',[490,480],[690,480],[800,480]],['End']])
  assert.deepEqual(third.messages,[])
  assert.equal(third.view,pan.view)
  const tap=await gesture('third tap',[['Start',...points,[800,325]],['End']])
  assert.deepEqual(tap.messages,[])
  assert.equal(tap.view,pan.view)

  // 6. Pinch inward zooms back to 1x and hides zoom chip.
  const zoomOut=await gesture('pinch in zoom out',[['Start',[390,325],[790,325]],['Move',[490,325],[690,325]],['End']])
  assert.deepEqual(zoomOut.messages,[])
  assert.equal(zoomOut.view,'')
  assert.equal(await page.locator('#zoomBar').isHidden(),true)

  // 7. Single-finger swipe down from top at 1x NEVER exits fullscreen and shows 拖动 HUD.
  const swipeDown=await gesture('single-finger swipe down no fullscreen exit',[['Start',[590,60]],['Move',[590,320]],['End']])
  assert.equal(swipeDown.fullscreenExits,0)
  assert.equal(swipeDown.messages[0]?.t,'down')
  assert.equal(await page.innerText('#gestureHud'),'拖动')
  // Gesture HUD must auto-fade cleanly without lingering.
  await page.waitForSelector('#gestureHud',{state:'hidden',timeout:2500})

  // 8. Test drawer sub-pages, view-only, virtual mouse, quick dock, system actions, keyboard.
  await page.tap('#handle')
  assert.equal(await page.locator('#quickDock').isHidden(),false)
  await page.tap('#viewOnlyBtn')
  await page.tap('#close')
  const blockedTap=await gesture('view-only blocks tap',[['Start',[590,325]],['End']])
  assert.deepEqual(blockedTap.messages,[])
  await page.tap('#handle')
  await page.tap('#viewOnlyBtn')

  // Virtual mouse sends right-click and shows 右键 HUD.
  await page.tap('#virtualMouse')
  assert.equal(await page.locator('#vmouse').isHidden(),false)
  await page.tap('#close')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('#vmRight')
  await page.waitForFunction(()=>replies.some(m=>m.t==='tap' && m.right===true))
  assert.equal(await page.innerText('#gestureHud'),'右键')
  await page.tap('#vmClose')
  assert.equal(await page.locator('#vmouse').isHidden(),true)

  // Quick dock Show Desktop & Mission Control send sys actions.
  await page.tap('#handle')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('#dockDesktop')
  await page.waitForFunction(()=>replies.some(m=>m.t==='sys' && m.action==='desktop'))
  await page.tap('#dockMission')
  await page.waitForFunction(()=>replies.some(m=>m.t==='sys' && m.action==='mission'))

  // Dual-tab keyboard: Live IME composition safety + instant text + empty backspace (keydown & beforeinput),
  // plus PC combo ⌘C, sticky/locked modifier, key-repeat abort safety, and Fn toggle.
  await page.tap('#dockKey')
  assert.equal(await page.locator('footer').isHidden(),false)
  await page.evaluate(()=>{
    replies.length=0
    const t=document.querySelector('#typing')
    t.dispatchEvent(new CompositionEvent('compositionstart',{bubbles:true}))
    t.value='ni'
    t.dispatchEvent(new InputEvent('input',{inputType:'insertCompositionText',data:'ni',isComposing:true,bubbles:true}))
  })
  await page.waitForTimeout(40)
  assert.equal(await page.evaluate(()=>replies.some(m=>m.t==='text')),false,'Live IME leaked raw composing pinyin')
  assert.equal(await page.inputValue('#typing'),'ni')
  await page.evaluate(()=>{
    const t=document.querySelector('#typing')
    t.value='你好'
    t.dispatchEvent(new CompositionEvent('compositionend',{data:'你好',bubbles:true}))
    // Simulate Safari trailing input event right after compositionend with same text.
    t.dispatchEvent(new InputEvent('input',{inputType:'insertText',data:'你好',isComposing:false,bubbles:true}))
  })
  await page.waitForFunction(()=>replies.some(m=>m.t==='text' && m.text==='你好'))
  await page.waitForTimeout(50)
  assert.equal(await page.evaluate(()=>replies.filter(m=>m.t==='text' && m.text==='你好').length),1,'Live IME double-sent committed text')
  assert.equal(await page.inputValue('#typing'),'')
  await page.evaluate(()=>{replies.length=0})
  await page.fill('#typing','轻控测试')
  await page.waitForFunction(()=>replies.some(m=>m.t==='text' && m.text==='轻控测试'))
  assert.equal(await page.inputValue('#typing'),'')
  await page.evaluate(()=>{replies.length=0})
  await page.press('#typing','Backspace')
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='Backspace'))
  await page.waitForTimeout(35)
  await page.evaluate(()=>{
    replies.length=0
    document.querySelector('#typing').dispatchEvent(new InputEvent('beforeinput',{inputType:'deleteContentBackward',cancelable:true,bubbles:true}))
  })
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='Backspace'))
  await page.tap('[data-ktab="pc"]')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('[data-combo="cmd+KeyC"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='KeyC' && m.cmd===true))
  await page.evaluate(()=>{replies.length=0})
  await page.tap('[data-mod="ctrl"]')
  await page.tap('#kbQwerty [data-pckey="KeyC"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='KeyC' && m.ctrl===true))
  // Key-repeat aborted by lifting pointer outside #kbPc must NOT swallow the next tap.
  await page.evaluate(()=>{
    replies.length=0
    const bs=document.querySelector('[data-pckey="Backspace"]')
    bs.dispatchEvent(new PointerEvent('pointerdown',{bubbles:true,pointerId:1}))
  })
  await page.waitForTimeout(430)
  await page.evaluate(()=>{window.dispatchEvent(new PointerEvent('pointerup',{pointerId:1}));replies.length=0})
  await page.tap('[data-pckey="Backspace"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='Backspace'))
  await page.tap('#toggleFn')
  assert.equal(await page.locator('#kbFn').isHidden(),false)
  await page.tap('#toggleFn')
  await page.tap('#done')

  // Quick Macro Bar (key mapping): right-click uses exact last tap spot, drag-lock syncs with viewOnly, ⌘V works.
  await gesture('tap corner before macro right click',[['Start',[250,200]],['End']])
  await page.tap('#handle')
  await page.tap('#macroBarToggle')
  assert.equal(await page.locator('#macroBar').isHidden(),false)
  await page.tap('#close')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('[data-macro="rightClick"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='tap' && m.right===true))
  const macroRC=await page.evaluate(()=>replies.find(m=>m.t==='tap' && m.right===true))
  assert.ok(macroRC.x<0.35 && macroRC.y<0.4,'macro right-click did not target last tap: '+JSON.stringify(macroRC))
  await page.evaluate(()=>{replies.length=0})
  await page.tap('[data-macro="cmd+KeyV"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='key' && m.code==='KeyV' && m.cmd===true))
  await page.tap('#macroDrag')
  assert.equal(await page.getAttribute('#macroDrag','aria-pressed'),'true')
  await page.tap('#handle')
  await page.tap('#viewOnlyBtn')
  assert.equal(await page.getAttribute('#macroDrag','aria-pressed'),'false','viewOnly left macroDrag stuck pressed')
  await page.tap('#viewOnlyBtn')
  await page.tap('#close')
  await page.tap('#macroClose')
  assert.equal(await page.locator('#macroBar').isHidden(),true)

  // Peripherals subpage: verify controls exist and toggle cleanly.
  await page.tap('#handle')
  await page.tap('[data-nav="peripherals"]')
  await page.tap('#naturalScroll')
  await page.tap('#naturalScroll')
  await page.tap('#swapCmdCtrl')
  await page.tap('#swapCmdCtrl')
  await page.tap('#page-peripherals [data-back="home"]')
  await page.tap('#close')

  // Tapping remote video while drawer is open closes drawer with ZERO click sent to Mac.
  await page.tap('#handle')
  assert.equal(await page.locator('#tools').isHidden(),false)
  await page.evaluate(()=>{replies.length=0})
  await page.tap('video',{position:{x:200,y:325}})
  assert.equal(await page.locator('#tools').isHidden(),true)
  await page.waitForTimeout(80)
  assert.equal(await page.evaluate(()=>replies.some(m=>m.t==='tap'||m.t==='down')),false)

  // Security page: privacy curtain, auto-lock toggles, & two-tap lock confirmation (anti-misclick).
  await page.tap('#handle')
  await page.tap('[data-nav="security"]')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('#privacyToggle')
  await page.waitForFunction(()=>replies.some(m=>m.t==='privacy' && m.on===true))
  await page.tap('#privacyToggle')
  await page.waitForFunction(()=>replies.some(m=>m.t==='privacy' && m.on===false))
  await page.tap('#autoLockToggle')
  await page.waitForFunction(()=>replies.some(m=>m.t==='autoLock' && m.on===true))
  await page.tap('#autoLockToggle')
  await page.evaluate(()=>{replies.length=0})
  // First tap on #lockNow must arm confirmation without locking Mac.
  await page.tap('#lockNow')
  await page.waitForTimeout(80)
  assert.equal(await page.evaluate(()=>replies.some(m=>m.t==='sys' && m.action==='lock')),false,'first tap on #lockNow immediately locked Mac')
  assert.equal(await page.innerText('#lockNowHint'),'再点确认')
  assert.match(await page.innerText('#toast'),/锁屏后将断开并停止共享/)
  // Navigating away must cancel confirmation cleanly.
  await page.tap('#page-security [data-back="home"]')
  await page.tap('[data-nav="security"]')
  assert.equal(await page.innerText('#lockNowHint'),'⌃⌘Q')
  // Two consecutive taps on #lockNow must send lock action.
  await page.tap('#lockNow')
  await page.tap('#lockNow')
  await page.waitForFunction(()=>replies.some(m=>m.t==='sys' && m.action==='lock'))
  // System page lock button must also require two-tap confirmation.
  await page.tap('#handle')
  await page.tap('[data-nav="system"]')
  await page.evaluate(()=>{replies.length=0})
  await page.tap('[data-sys="lock"]')
  await page.waitForTimeout(80)
  assert.equal(await page.evaluate(()=>replies.some(m=>m.t==='sys' && m.action==='lock')),false,'first tap on system lock immediately locked Mac')
  assert.equal(await page.innerText('[data-sys="lock"]'),'再点确认锁屏')
  await page.tap('[data-sys="lock"]')
  await page.waitForFunction(()=>replies.some(m=>m.t==='sys' && m.action==='lock'))
  await page.tap('#handle')

  // Permanently docked quickDock must NOT overlap zoomed #zoomBar.
  await page.tap('[data-nav="more"]')
  await page.tap('#autoHideBar')
  await page.tap('#page-more [data-back="home"]')
  await page.tap('#close')
  await gesture('zoom for dock overlap check',[['Start',...points],['Move',[390,325],[790,325]],['End']])
  const noOverlap=await page.evaluate(()=>{
    const r1=document.querySelector('#quickDock').getBoundingClientRect()
    const r2=document.querySelector('#zoomBar').getBoundingClientRect()
    return r1.width>0 && r2.width>0 && (r2.right<=r1.left || r1.right<=r2.left)
  })
  assert.equal(noOverlap,true,'quickDock overlapped zoomBar')
  await page.tap('#quickFit')
  await page.tap('#dockOps')
  await page.tap('[data-nav="more"]')
  await page.tap('#autoHideBar')
  await page.tap('#page-more [data-back="home"]')
  await page.tap('#close')

  // Screen fit modes & More -> Guide.
  await page.tap('#handle')
  await page.tap('[data-nav="screen"]')
  await page.tap('[data-fit="fill"]')
  assert.equal(await page.evaluate(()=>getComputedStyle(video).objectFit),'fill')
  await page.tap('[data-fit="cover"]')
  assert.equal(await page.evaluate(()=>getComputedStyle(video).objectFit),'cover')
  await page.tap('[data-fit="contain"]')
  assert.equal(await page.evaluate(()=>getComputedStyle(video).objectFit),'contain')
  await page.tap('#page-screen [data-back="home"]')
  await page.tap('[data-nav="more"]')
  await page.tap('#help')
  assert.match(await page.innerText('#tips'),/双指反方向拉开放大/)
  await page.tap('#page-more [data-back="home"]')
  await page.tap('[data-mode="pointer"]')
  assert.equal(await page.locator('[data-mode="pointer"][aria-pressed=true]').count(),1)
  await page.tap('[data-mode="pad"]')
  await page.tap('#close')

  await cdp.detach()
  record('PASS touch gestures and UI controls over WebRTC')
}

const b=spawn('build/bench',['settings','1920'],{stdio:['ignore','pipe','pipe']})
const ready=new Promise((resolve,reject)=>{
  b.on('exit',code=>reject(Error('test server exit '+code)))
  require('readline').createInterface({input:b.stdout}).on('line',line=>{
    const m=JSON.parse(line);log(m)
    if(m.t==='ready')resolve()
  })
})
b.stderr.on('data',data=>log(data.toString()))

;(async()=>{
 let browser
 try{
  await ready
  browser=await chromium.launch({executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--disable-background-networking','--no-first-run','--disable-sync','--no-proxy-server','--disable-extensions','--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1']})
  const page=await browser.newPage({viewport:{width:1180,height:650},hasTouch:true})
  const errors=[]
  page.on('pageerror',e=>{errors.push(e.stack);log(e.stack)})
  page.setDefaultTimeout(6500)
  await page.goto(url)
  await page.evaluate(()=>{mute=true})
  await page.tap('#join')
  await page.waitForFunction(()=>call?.shown&&video.videoWidth===1920)
  assert.equal(await page.evaluate(()=>document.elementFromPoint(innerWidth/2,10).tagName),'VIDEO')
  await page.waitForFunction(()=>document.querySelector('#mini').textContent.includes('FPS'))
  await checkGestures(page)
  if(process.argv.includes('--gestures-only')){
    await page.tap('#handle')
    await page.tap('#leave')
    await page.waitForSelector('#join')
    assert.deepEqual(errors,[])
    return
  }

  // Immediate local cursor update on mouse move.
  await page.mouse.move(385,280)
  await page.waitForFunction(()=>document.querySelector('#cursor').style.transform.includes('385px'))
  const immediate=await page.evaluate(()=>{
    video.dispatchEvent(new PointerEvent('pointermove',{pointerType:'mouse',clientX:612,clientY:243}))
    return document.querySelector('#cursor').style.transform
  })
  assert.ok(immediate.includes('612px') && immediate.includes('243px'))
  record({immediate})

  // Control channel RTT measurement.
  await page.tap('#handle')
  await page.waitForSelector('#tools')
  const times=await page.evaluate(async()=>{
    const times=[]
    for(let i=0;i<40;i++){
      await new Promise((done,no)=>{
        const start=performance.now()
        const timeout=setTimeout(()=>no(new Error('missing input reply')),1500)
        const f=({data})=>{
          if(typeof data==='string' && data.startsWith('{')&&JSON.parse(data).t==='move'){
            call.dc.removeEventListener('message',f)
            clearTimeout(timeout);times.push(performance.now()-start);done()
          }
        }
        call.dc.addEventListener('message',f)
        send({t:'move',x:0.4,y:0.5,i})
      })
    }
    return times
  })
  record({rtt:times.sort((a,b)=>a-b),median:times[20]})
  await page.screenshot({path:'build/panel.png'})

  // Network telemetry, H.265 (HEVC) default + H.264 High toggle verification, & HUD toggle.
  await page.tap('[data-nav="more"]')
  await page.tap('[data-nav="network"]')
  await page.waitForFunction(()=>document.querySelector('#timings').textContent.includes('缓冲'))
  assert.ok((await page.innerText('#netClientSys')).length>0)
  const codecTxt=await page.innerText('#netCodec')
  record({codecTxt})
  assert.ok(codecTxt.includes('H.265'),'expected H.265 (HEVC) default codec, got: '+codecTxt)
  await page.tap('#showHud')
  assert.equal(await page.locator('#netHud').isHidden(),false)
  assert.ok((await page.innerText('#netHud')).trim().length>0,'netHud empty immediately after toggle')
  await page.tap('#showHud')
  await page.tap('#page-network [data-back="more"]')
  await page.tap('#page-more [data-back="home"]')

  // Quality & FPS switching (including H.265 -> H.264 High toggle, 90/120 FPS & custom bitrate).
  await page.tap('[data-nav="quality"]')
  await page.evaluate(()=>{window.priorCall=call})
  await page.tap('#preferHevc')
  await page.waitForFunction(()=>call!==priorCall && call?.shown && codecLabel==='H.264 High')
  record({fallbackCodec:await page.innerText('#netCodec')})
  await page.evaluate(()=>{window.priorCall=call})
  await page.tap('#handle')
  await page.tap('[data-nav="quality"]')
  await page.tap('#preferHevc')
  await page.waitForFunction(()=>call!==priorCall && call?.shown && codecLabel.includes('H.265'))
  await page.tap('#handle')
  await page.tap('[data-nav="quality"]')
  const sample=async(width,fps)=>{
    await page.waitForFunction(w=>video.videoWidth===w,width)
    await page.waitForTimeout(1100)
    const r=await page.evaluate(async()=>{
      async function stats(){
        let decoded=0
        ;(await call.pc.getStats()).forEach(s=>{if(s.type==='inbound-rtp'&&s.kind==='video')decoded=s.framesDecoded})
        return {decoded,t:performance.now()}
      }
      const a=await stats()
      await new Promise(r=>setTimeout(r,2000))
      const b=await stats()
      return {width:video.videoWidth,height:video.videoHeight,decodedFPS:(b.decoded-a.decoded)*1000/(b.t-a.t),actual:document.querySelector('#actual').textContent,info:document.querySelector('#size').textContent}
    })
    record({width,fps,...r})
    assert.equal(r.width,width)
    assert.ok(r.info.startsWith(width+' × '))
    assert.ok(await page.locator('[data-fps="'+fps+'"][aria-pressed=true]').count())
    assert.ok(r.decodedFPS>20 && r.decodedFPS<fps+5)
    assert.ok(parseInt(r.actual)>15)
    if(width===1920 && fps===30)assert.ok(Math.abs(r.decodedFPS-30)<3)
    if(width===1920 && fps===90)assert.ok(r.decodedFPS>60)
    if(width===2560 && fps===60)assert.ok(Math.abs(r.decodedFPS-60)<6)
    if(width===1920 && fps===120)assert.ok(r.decodedFPS>65)
  }
  await page.tap('[data-width="3840"]')
  await sample(3840,60)
  await page.tap('[data-fps="120"]')
  await sample(3840,120)
  await page.tap('[data-width="1920"]')
  await sample(1920,120)
  await page.tap('[data-fps="90"]')
  await sample(1920,90)
  await page.tap('[data-fps="30"]')
  await sample(1920,30)
  await page.tap('[data-width="2560"]')
  await page.tap('[data-fps="60"]')
  await sample(2560,60)
  await page.tap('[data-bmode="custom"]')
  assert.equal(await page.locator('#customBitrateBox').isHidden(),false)
  await page.tap('[data-bmode="preset"]')
  await page.tap('[data-width="3840"]')
  await page.waitForFunction(()=>video.videoWidth===3840)
  await page.tap('#page-quality [data-back="home"]')
  await page.tap('#close')

  // Lossless zoomed still PNG detail check.
  await page.evaluate(()=>video.dispatchEvent(new WheelEvent('wheel',{clientX:590,clientY:325,ctrlKey:true,deltaY:-105,cancelable:true})))
  await page.waitForSelector('#detail:not([hidden])')
  const crop=await page.evaluate(()=>[detail.naturalWidth,detail.naturalHeight])
  record({crop})
  assert.ok(crop[0]>1200 && crop[0]<1600)
  await page.screenshot({path:'build/text.png'})
  await page.tap('#quickFit')
  assert.ok(await page.locator('#detail').isHidden())

  // Auto width & zoom lock & file roundtrip & fullscreen button + fallback.
  await page.tap('#handle')
  await page.tap('[data-nav="quality"]')
  await page.tap('[data-width="0"]')
  await page.waitForFunction(()=>video.videoWidth===1920)
  await page.tap('#page-quality [data-back="home"]')
  await page.tap('[data-nav="more"]')
  await page.tap('#zoomLock')
  assert.ok(await page.isChecked('#zoomLock'))
  await page.tap('#page-more [data-back="home"]')
  await page.tap('[data-nav="tools"]')
  // Race-safe file upload cancel: cancel 16 MiB upload mid-stream right after Go accepts,
  // verify upload is actually cancelled (zero saved file / zero .incomplete-*), then test Mac->iPad download cancel (cancel-dl),
  // then immediately upload 320 KiB file -> must round-trip cleanly with zero leaked .incomplete-* files.
  const inboxBefore=new Set(fs.existsSync('build/bench-inbox')?fs.readdirSync('build/bench-inbox'):[])
  await page.evaluate(()=>{
    window.uploadCancelAck=false
    const onMsg=({data})=>{
      if(data==='accept'){
        setTimeout(()=>{document.querySelector('#cancelFile').click()},0)
      }else if(typeof data==='string' && (data==='cancelled'||data.startsWith('cancelled:'))){
        window.uploadCancelAck=true
        call.files.removeEventListener('message',onMsg)
      }
    }
    call.files.addEventListener('message',onMsg)
  })
  const aborted=Buffer.alloc(16*1024*1024,0x5a)
  await page.setInputFiles('#picker',{name:'取消测试.bin',mimeType:'application/octet-stream',buffer:aborted})
  await page.waitForFunction(()=>window.uploadCancelAck===true,null,{timeout:6000})
  assert.equal(await page.locator('#fileProgressBox').isHidden(),true,'fileProgressBox stayed visible after upload cancel')
  assert.equal(await page.isDisabled('#sendFile'),false,'sendFile stayed disabled after upload cancel')
  assert.equal(await page.innerText('#fileStatus'),'已取消发送')
  const addedAfterUploadCancel=(fs.existsSync('build/bench-inbox')?fs.readdirSync('build/bench-inbox'):[]).filter(n=>!inboxBefore.has(n))
  assert.deepEqual(addedAfterUploadCancel,[],'cancelled upload leaked files into inbox: '+addedAfterUploadCancel.join(','))

  // Real Mac -> iPad downlink transfer cancel (cancel-dl:<seq> -> Go OfferFile abort -> UI recovery).
  await page.evaluate(()=>{
    window.dlCancelReplies=[]
    const onControl=({data})=>{
      if(typeof data==='string' && data.startsWith('{'))window.dlCancelReplies.push(JSON.parse(data))
    }
    call.dc.addEventListener('message',onControl)
    window._cleanupDlControl=()=>call.dc.removeEventListener('message',onControl)
    window.dlCancelledClick=false
    const onMsg=({data})=>{
      if(typeof data==='string' && data.startsWith('{') && data.includes('下行取消测试.bin') && !window.dlCancelledClick){
        window.dlCancelledClick=true
        call.files.removeEventListener('message',onMsg)
        // Click #cancelFile synchronously on next tick right after header opens progress box.
        setTimeout(()=>{document.querySelector('#cancelFile').click()},0)
      }
    }
    call.files.addEventListener('message',onMsg)
    send({t:'testSendFile',size:12*1024*1024})
  })
  await page.waitForFunction(()=>window.dlCancelReplies.some(m=>m.t==='file-cancelled'),null,{timeout:6000})
  await page.evaluate(()=>{window._cleanupDlControl?.()})
  assert.equal(await page.locator('#fileProgressBox').isHidden(),true,'fileProgressBox stayed visible after cancel-dl')
  assert.equal(await page.isDisabled('#sendFile'),false,'sendFile stayed disabled after cancel-dl')
  assert.equal(await page.locator('#save').isHidden(),true,'save button shown after cancel-dl')
  assert.equal(await page.innerText('#fileStatus'),'已取消接收')
  try{fs.rmSync('build/bench-inbox/下行取消测试.bin',{force:true})}catch{}
  record({uploadCancelVerified:true,downlinkCancelVerified:true})

  // LAN HTTP clipboard fallback: simulate navigator.clipboard === undefined & execCommand returning false -> must NOT hang.
  const clipResult=await page.evaluate(()=>{
    const origClipDesc=Object.getOwnPropertyDescriptor(Navigator.prototype,'clipboard')
    const origExec=document.execCommand
    Object.defineProperty(navigator,'clipboard',{value:undefined,configurable:true})
    document.execCommand=()=>false
    window._restoreClip=()=>{
      if(origClipDesc)Object.defineProperty(navigator,'clipboard',origClipDesc)
      else delete navigator.clipboard
      document.execCommand=origExec
    }
    document.querySelector('#clipPull').click()
    return document.querySelector('#clipStatus').textContent
  })
  assert.equal(clipResult,'正在读取 Mac 剪贴板…')
  await page.waitForFunction(()=>document.querySelector('#typing').value==='轻控 HTTP 剪贴板测试 123')
  const clipFallbackState=await page.evaluate(()=>{
    const state={
      status:document.querySelector('#clipStatus').textContent,
      footerHidden:document.querySelector('footer').hidden,
      typingVal:document.querySelector('#typing').value,
      selStart:document.querySelector('#typing').selectionStart,
      selEnd:document.querySelector('#typing').selectionEnd
    }
    window._restoreClip()
    document.querySelector('#done').click()
    document.querySelector('#typing').value=''
    return state
  })
  assert.notEqual(clipFallbackState.status,'正在读取 Mac 剪贴板…','HTTP clipboard hung in loading state')
  assert.equal(clipFallbackState.footerHidden,false,'keyboard fallback input did not open')
  assert.equal(clipFallbackState.selStart,0)
  assert.equal(clipFallbackState.selEnd,clipFallbackState.typingVal.length)
  // Also verify execCommand('copy') success path when navigator.clipboard is undefined.
  await page.evaluate(()=>{
    const origClipDesc=Object.getOwnPropertyDescriptor(Navigator.prototype,'clipboard')
    const origExec=document.execCommand
    Object.defineProperty(navigator,'clipboard',{value:undefined,configurable:true})
    document.execCommand=cmd=>cmd==='copy'
    window._restoreClip2=()=>{
      if(origClipDesc)Object.defineProperty(navigator,'clipboard',origClipDesc)
      else delete navigator.clipboard
      document.execCommand=origExec
    }
    document.querySelector('#clipPull').click()
  })
  await page.waitForFunction(()=>document.querySelector('#clipStatus').textContent.includes('已复制到 iPad 剪贴板'))
  await page.evaluate(()=>{window._restoreClip2()})
  // Multi-line LAN HTTP clipboard: async execCommand fails -> #clipCopyBtn preserves exact newlines on synchronous tap.
  await page.evaluate(()=>{
    const origClipDesc=Object.getOwnPropertyDescriptor(Navigator.prototype,'clipboard')
    const origExec=document.execCommand
    let allowCopy=false
    window._copiedViaTap=''
    Object.defineProperty(navigator,'clipboard',{value:undefined,configurable:true})
    document.execCommand=cmd=>{
      if(!allowCopy || cmd!=='copy')return false
      const ta=document.activeElement
      window._copiedViaTap=ta?ta.value:''
      return true
    }
    window._enableClipTap=()=>{allowCopy=true}
    window._restoreClip3=()=>{
      if(origClipDesc)Object.defineProperty(navigator,'clipboard',origClipDesc)
      else delete navigator.clipboard
      document.execCommand=origExec
    }
    send({t:'clipGet',multiline:true})
  })
  await page.waitForSelector('#clipCopyBtn:not([hidden])')
  const multiState=await page.evaluate(()=>{
    const t=document.querySelector('#typing')
    window._enableClipTap()
    return {selStart:t.selectionStart,selEnd:t.selectionEnd,len:t.value.length}
  })
  assert.equal(multiState.selStart,0)
  assert.equal(multiState.selEnd,multiState.len)
  await page.click('#clipCopyBtn')
  const copiedMulti=await page.evaluate(()=>{
    const out={copied:window._copiedViaTap,btnHidden:document.querySelector('#clipCopyBtn').hidden,status:document.querySelector('#clipStatus').textContent}
    window._restoreClip3()
    document.querySelector('#done').click()
    document.querySelector('#typing').value=''
    return out
  })
  assert.equal(copiedMulti.copied,'第一行\n第二行\n轻控测试','clipCopyBtn lost newlines: '+JSON.stringify(copiedMulti.copied))
  assert.equal(copiedMulti.btnHidden,true)
  assert.ok(copiedMulti.status.includes('已复制到 iPad 剪贴板'))
  record({httpClipboardFallback:clipFallbackState,httpExecCopyOk:true,httpMultilineTapCopyOk:true})

  // Verify subsequent round-trip file transfer succeeds cleanly after both upload & download cancels.
  const file=Buffer.alloc(320*1024)
  for(let i=0;i<file.length;i++)file[i]=i%251
  await page.setInputFiles('#picker',{name:'往返测试.bin',mimeType:'application/octet-stream',buffer:file})
  await page.waitForSelector('#save:not([hidden])')
  const got=page.waitForEvent('download')
  await page.click('#save')
  const dl=await got
  assert.deepEqual(fs.readFileSync(await dl.path()),file)
  const leftover=fs.readdirSync('build/bench-inbox').filter(n=>n.startsWith('.incomplete-'))
  assert.deepEqual(leftover,[],'leaked incomplete files after cancel: '+leftover.join(','))
  record({verifiedBytes:file.length,cancelRaceClean:true})

  // One-tap PNG screenshot download check.
  const snapDL=page.waitForEvent('download')
  await page.click('#snapBtn')
  const snapFile=await snapDL
  const snapBytes=fs.readFileSync(await snapFile.path())
  assert.equal(snapBytes[0],0x89);assert.equal(snapBytes[1],0x50);assert.equal(snapBytes[2],0x4e);assert.equal(snapBytes[3],0x47)
  record({screenshotBytes:snapBytes.length})

  await page.click('#full')
  await page.waitForFunction(()=>!!document.fullscreenElement || !document.querySelector('#tips').hidden)
  const full=await page.evaluate(()=>!!document.fullscreenElement)
  record({full})
  if(full){
    await page.tap('#handle')
    await page.tap('[data-nav="tools"]')
    await page.click('#full')
    await page.waitForFunction(()=>!document.fullscreenElement)
  }else {
    await page.tap('#page-tools [data-back="home"]')
    await page.tap('#close')
  }
  await page.evaluate(()=>{const root=document.documentElement;root.requestFullscreen=undefined;root.webkitRequestFullscreen=undefined})
  await page.tap('#handle')
  await page.tap('[data-nav="tools"]')
  await page.tap('#full')
  assert.ok((await page.innerText('#tips')).includes('添加到主屏幕'))
  await page.tap('#page-tools [data-back="home"]')
  await page.tap('#close')

  // Draggable floating handle.
  const pos=await page.locator('#handle').boundingBox()
  await page.mouse.move(pos.x+25,pos.y+23)
  await page.mouse.down()
  await page.mouse.move(24,126,{steps:6})
  await page.mouse.up()
  assert.ok((await page.locator('#handle').boundingBox()).x<40)
  assert.ok(await page.locator('#tools').isHidden())
  // Verify stopCall() emits active drag 'up' BEFORE sending 'bye' for BOTH real touch drag (mode==='drag') AND virtualDragging.
  const stopRealDragOrder=await page.evaluate(()=>{
    const sent=[]
    const origSend=call.dc.send.bind(call.dc)
    call.dc.send=msg=>{sent.push(msg);return origSend(msg)}
    video.dispatchEvent(new PointerEvent('pointerdown',{pointerType:'touch',pointerId:9,clientX:500,clientY:325,button:0,cancelable:true}))
    video.dispatchEvent(new PointerEvent('pointermove',{pointerType:'touch',pointerId:9,clientX:560,clientY:340,button:0,cancelable:true}))
    end('已断开')
    return {sent,recheck,zoomHidden:document.querySelector('#zoomBar').hidden}
  })
  const realUpIdx=stopRealDragOrder.sent.findIndex(s=>typeof s==='string' && s.includes('"t":"up"'))
  const realByeIdx=stopRealDragOrder.sent.indexOf('bye')
  assert.ok(realUpIdx>=0 && realByeIdx>realUpIdx,'stopCall did not emit real drag up before bye: '+JSON.stringify(stopRealDragOrder.sent))
  assert.equal(stopRealDragOrder.recheck,0,'stopCall left detail recheck timer armed')
  // Reconnect briefly to also verify virtualDragging release order before bye.
  await page.waitForTimeout(200)
  await page.tap('#join')
  await page.waitForFunction(()=>call?.shown&&video.videoWidth>0)
  const stopOrder=await page.evaluate(()=>{
    const sent=[]
    const origSend=call.dc.send.bind(call.dc)
    call.dc.send=msg=>{sent.push(msg);return origSend(msg)}
    touch.setDragCursor(true)
    stopCall()
    return sent
  })
  const upIdx=stopOrder.findIndex(s=>typeof s==='string' && s.includes('"t":"up"'))
  const byeIdx=stopOrder.indexOf('bye')
  assert.ok(upIdx>=0 && byeIdx>upIdx,'stopCall did not emit virtual drag up before bye: '+JSON.stringify(stopOrder))
  record({stopRealDragOrder:stopRealDragOrder.sent,stopCallOrder:stopOrder})
  assert.deepEqual(errors,[])
  record('PASS settings, gestures, HUD, HTTP clipboard, downlink cancel, lock confirm, stopCall release, and fallback')
 }finally{await browser?.close();b.kill()}
})().catch(e=>{log(e.stack);console.error(e);process.exitCode=1})
