'use strict'
const $ = s => document.querySelector(s), byId = id => document.getElementById(id)
const mk = (tag, a, ...kids) => {
  const n = document.createElement(tag)
  for (const [k, v] of Object.entries(a || {})) {
    if (k === 'text') n.textContent = v; else if (k === 'cls') n.className = v
    else if (k === 'html') n.innerHTML = v; else if (k === 'on') Object.assign(n, v)
    else if (v !== undefined) n.setAttribute(k, v)
  }
  n.append(...kids); return n
}
const mkBtn = (text, a, ...kids) => mk('button', {type: 'button', ...(text ? {text} : {}), ...a}, ...kids)
const ico = (body, sz = 18, fill = 'none', sw = 1.8) => `<svg viewBox="0 0 24 24" width="${sz}" height="${sz}" fill="${fill}" ${fill === 'none' ? `stroke="currentColor" stroke-width="${sw}" stroke-linecap="round" stroke-linejoin="round"` : ''} aria-hidden="true">${body}</svg>`
const IC = {
  ops:'<path d="M4 7h4m6 0h6M4 17h8m6 0h2"/><circle cx="11" cy="7" r="2.5"/><circle cx="15" cy="17" r="2.5"/>', kb:'<rect x="3" y="6" width="18" height="12" rx="2"/><path d="M7 10h.01M11 10h.01M15 10h.01M17 10h.01M7 14h10"/>',
  desk:'<rect x="3" y="4" width="18" height="13" rx="2"/><path d="M8 20h8M12 17v3"/>', miss:'<rect x="3" y="4" width="8" height="7" rx="1.5"/><rect x="13" y="4" width="8" height="7" rx="1.5"/><rect x="3" y="13" width="8" height="7" rx="1.5"/><rect x="13" y="13" width="8" height="7" rx="1.5"/>',
  macro:'<rect x="4" y="4" width="16" height="16" rx="3"/><path d="M9 15l3-7 3 7M10.2 12.6h3.6"/>', sw:'<rect x="3" y="5" width="12" height="9" rx="1.8"/><path d="M17 9h2a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2H9a2 2 0 0 1-2-2v-1"/>',
  leave:'<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><path d="M16 17l5-5-5-5M21 12H9"/>', rot:'<rect x="4" y="6" width="10" height="14" rx="2"/><path d="M17 6a4 4 0 0 1 3 4v1m0 0-2-2m2 2 2-2"/>',
  snd:'<path d="M11 5L6 9H3v6h3l5 4V5z"/><path d="M15.5 8.5a5 5 0 0 1 0 7M18.5 5.5a9 9 0 0 1 0 13"/>', eye:'<path d="M2 12s3.5-6 10-6 10 6 10 6-3.5 6-10 6S2 12 2 12z"/><circle cx="12" cy="12" r="2.8"/>',
  qual:'<rect x="3" y="4" width="18" height="16" rx="2.5"/><path d="M8 14l2.5-3 2.5 3 2-2 3 4"/>', per:'<path d="M12 3v14M7 11l5-4 5 4M9 20h6"/><circle cx="12" cy="18" r="1.5"/>',
  sec:'<path d="M12 3l7 3v6c0 4.5-3 7.5-7 9-4-1.5-7-4.5-7-9V6l7-3z"/>', box:'<path d="M12 3l8 4.5v9L12 21l-8-4.5v-9L12 3z"/><path d="M12 12l8-4.5M12 12v9M12 12L4 7.5"/>',
  more:'<circle cx="7.5" cy="7.5" r="2.5"/><circle cx="16.5" cy="7.5" r="2.5"/><circle cx="7.5" cy="16.5" r="2.5"/><circle cx="16.5" cy="16.5" r="2.5"/>',
  apple:'<path d="M16.4 12.6c0-2.1 1.7-3.1 1.8-3.2-1-1.4-2.5-1.6-3-1.6-1.3-.1-2.5.8-3.1.8-.6 0-1.6-.8-2.7-.7-1.4 0-2.6.8-3.3 2-1.4 2.4-.4 6 1 8 .7 1 1.5 2 2.5 2 1 0 1.4-.6 2.6-.6s1.6.6 2.6.6c1.1 0 1.8-1 2.4-2 .8-1.1 1.1-2.2 1.1-2.3-.1 0-1.9-.7-1.9-3zM14.3 6.2c.6-.7.9-1.6.8-2.5-.8 0-1.8.5-2.4 1.2-.5.6-.9 1.5-.8 2.4.9.1 1.8-.4 2.4-1.1z"/>'
}

// Hydrate declarative chrome, drawer pages, switches, menus & keyboard.
byId('handleIcon').outerHTML = ico(IC.ops, 18, 'none', 2)
byId('secBanner').insertAdjacentHTML('afterbegin', ico(IC.sec, 14, 'none', 2))
byId('macroLabel').insertAdjacentHTML('afterbegin', ico(IC.macro, 17))
$('#sysEntry .m-left').insertAdjacentHTML('afterbegin', ico(IC.apple, 18, 'currentColor'))
for (const p of document.querySelectorAll('.page[data-title]')) {
  p.prepend(mk('header', {cls:'sub-head'}, mkBtn('‹', {cls:'back','data-back':p.dataset.back,'aria-label':'返回'}), mk('strong', {text:p.dataset.title}), mk('span', {cls:'spacer'})))
  delete p.dataset.back
}
byId('quickDock').append(...[['dockOps','操作面板','ops','操作'],['dockKey','打开键盘','kb','键盘'],['dockDesktop','显示桌面','desk','显示桌面'],['dockMission','展开所有窗口','miss','所有窗口'],['dockMacro','快捷悬浮按键','macro','快捷键',{'aria-pressed':'false'}],['dockSwitchDisplay','切换屏幕','sw','切屏',{hidden:''}]]
  .map(([id, al, k, t, ex]) => mkBtn('', {id, 'aria-label': al, html: ico(IC[k], 20) + `<span>${t}</span>`, ...ex})))
byId('homeTiles').append(...[['leave','tile danger','leave','退出远控'],['rotateBtn','tile','rot','旋转屏幕'],['sound','tile','snd','声音',{'aria-pressed':'true'}],['viewOnlyBtn','tile','eye','仅观看',{'aria-pressed':'false'}]]
  .map(([id, cls, k, t, ex]) => mkBtn('', {id, cls, html: ico(IC[k], 20, 'none', 1.9) + `<span>${t}</span>`, ...ex})))
byId('homeMenu').append(...[['quality','qual','画质','sumQuality','自动 · 60帧'],['screen','desk','屏幕','sumScreen','原生比例'],['peripherals','per','外设与触控','sumPeriph','灵敏度 · 滚轮'],['security','sec','安全','sumSecurity','防窥 · 锁屏'],['tools','box','工具',null,'文件 · 截屏 · 小窗'],['more','more','更多','sumNet','网络与指南']]
  .map(([nav, k, t, sid, sum]) => mkBtn('', {cls:'menu-row','data-nav':nav, html:`<span class="m-left">${ico(IC[k])}${t}</span><span class="m-right"><em${sid?` id="${sid}"`:''}>${sum}</em><i>›</i></span>`})))
for (const [sel, items] of [
  ['qualitySwitches',[['preferHevc','优先 H.265 / HEVC 编码','更高画质与压缩率 · 不支持设备自动回退 H.264',1],['fast','低延迟编码','极速响应 · 零 B 帧硬件编码'],['detailToggle','放大文字无损原图增强','放大停稳 0.3s 后自动补发无损 PNG 细节',1]]],
  ['screenSwitches',[['quickSwitchDisplay','快速切换屏幕','多屏时在侧边栏显示一键切屏'],['nativeDisplay','原生匹配 iPad 屏幕比例','原生比例匹配',0,'nativeState']]],
  ['periphSwitches',[['naturalScroll','自然滚动方向','关闭后按传统鼠标滚轮方向滚动',1],['smartCursor','智能鼠标','触控时隐光标，动 Mac 鼠标时显现',1],['swapCmdCtrl','外接键盘 ⌘ / ⌃ 互换','使用 Windows 或通用蓝牙键盘时更顺手']]],
  ['secSwitches',[['privacyToggle','防窥屏（Mac 隐私黑屏）','遮挡 Mac 物理屏幕，iPad 画面不受影响'],['autoLockToggle','断开时自动锁屏','退出远控或断连后立即锁定 Mac']]],
  ['moreSwitches',[['autoHideBar','自动隐藏侧边快捷栏','关闭后侧边快捷栏常驻边缘',1],['zoomLock','锁定缩放','禁止双指缩放，防止误放大']]],
  ['netSwitches',[['showHud','常驻显示网络状态','浮窗支持自由拖动避开菜单栏']]]
]) byId(sel).append(...items.map(([id, t, sub, chk, sid]) => mk('label', {cls:'switch-row'}, mk('span', {html:`${t}<small${sid?` id="${sid}"`:''}>${sub}</small>`}), mk('input', {type:'checkbox', id, ...(chk?{checked:''}:{})}))))
byId('toolBtns').append(...[['sendFile','发送文件到 Mac','高速直传 · 256 MB'],['snapBtn','截屏保存到 iPad','高清 PNG'],['pipBtn','小窗模式','画中画','pipState'],['full','全屏','按钮切换 · 零误触'],['fit','还原 1× 缩放','']].map(([id, t, r, rid]) =>
  mkBtn('', {id, cls:'menu-row inner', html:`<span class="m-left">${t}</span><span class="m-right">${r?`<em${rid?` id="${rid}"`:''}>${r}</em>`:''}<i>›</i></span>`})))
byId('moreBtns').append(...[['help','操控指南'],['color','原彩与色彩说明'],['resetPrefs','恢复默认偏好']].map(([id, t]) => mkBtn('', {id, cls:'menu-row', html:`<span class="m-left">${t}</span><span class="m-right"><i>›</i></span>`})))
byId('macroBar').append(...[['⌘C','cmd+KeyC'],['⌘V','cmd+KeyV'],['⌘Z','cmd+KeyZ'],['⌘A','cmd+KeyA'],['右键','rightClick'],['拖拽','dragLock','macroDrag'],['⏎','key:Enter'],['Esc','key:Escape']].map(([t, m, id]) => mkBtn(t, {'data-macro':m, ...(id?{id,'aria-pressed':'false'}:{})})), mkBtn('×', {id:'macroClose','aria-label':'关闭快捷按键'}))
byId('sysActions').append(...'desktop:显示桌面|mission:展开所有窗口|appWindows:应用窗口|spotlight:聚焦搜索 ⌘␣|switcher:切换应用 ⌘⇥|inputSource:切输入法 ⌃␣|screenshot:截图工具 ⇧⌘5|newTab:新建标签 ⌘T|spaceLeft:上一桌面 ⌃←|spaceRight:下一桌面 ⌃→|hideApp:隐藏应用 ⌘H|closeWin:关闭窗口 ⌘W|minWin:最小化 ⌘M|quitApp:退出应用 ⌘Q|lock:锁屏 ⌃⌘Q|forceQuit:强制退出 ⌥⌘⎋|volDown:音量 −|volMute:静音|volUp:音量 +'.split('|').map(x => { const [s, t] = x.split(':'); return mkBtn(t, {'data-sys':s}) }))
byId('netRows').append(...[['帧延时','timings','测量中'],['帧率','rates','测量中'],['带宽占用','netBitrate','—'],['丢包率','loss','正在测量网络'],['画面分辨率','netRes','—'],['连接时间','netDuration','00:00:00'],['加密通道','netPath','UDP 内网直连'],['被控端 IP','netHostIp','—'],['控制端 IP','netClientIp','—'],['客户端版本',null,'v1.2.0'],['客户端系统','netClientSys','—'],['编码模式','netCodec','H.264 硬编 / 硬解'],['采集方式',null,'ScreenCaptureKit']].map(([l, id, v]) => mk('div', {cls:'net-row'}, mk('span', {text:l}), mk('b', {text:v, ...(id?{id}:{})}))))
byId('shortcuts').append(...'Escape:Esc|Tab:Tab|KeyA:全选|KeyC:复制|KeyV:粘贴|KeyZ:撤销|ArrowLeft:←|ArrowUp:↑|ArrowDown:↓|ArrowRight:→|Backspace:退格|Enter:回车'.split('|').map(x => { const [k, t] = x.split(':'); return mkBtn(t, {'data-key':k}) }))
byId('kbPc').append(
  mk('div', {cls:'kb-row'}, ...[['cmd','⌘ Cmd'],['alt','⌥ Opt'],['ctrl','⌃ Ctrl'],['shift','⇧ Shift']].map(([m, t]) => mkBtn(t, {'data-mod':m,'aria-pressed':'false',title:'单击单次生效，双击锁定'})), ...[['Escape','Esc'],['Tab','Tab'],['Space','Space'],['Backspace','⌫',1],['Delete','Del',1],['Enter','⏎']].map(([k, t, r]) => mkBtn(t, {'data-pckey':k, ...(r?{'data-repeat':'1'}:{})}))),
  mk('div', {cls:'kb-row'}, ...'cmd+KeyC:⌘C|cmd+KeyV:⌘V|cmd+KeyX:⌘X|cmd+KeyA:⌘A|cmd+KeyZ:⌘Z|cmd+shift+KeyZ:⌘⇧Z|cmd+KeyS:⌘S|cmd+KeyW:⌘W|cmd+Tab:⌘Tab|cmd+Space:⌘Space'.split('|').map(x => { const [c, t] = x.split(':'); return mkBtn(t, {'data-combo':c}) }), mkBtn('F1–F12', {id:'toggleFn','aria-pressed':'false'})),
  mk('div', {cls:'kb-row',id:'kbFn',hidden:''}, ...Array.from({length:12}, (_, i) => mkBtn('F'+(i+1), {'data-pckey':'F'+(i+1)}))),
  mk('div', {cls:'kb-row'}, ...[['Home','Home'],['End','End'],['PageUp','PgUp'],['PageDown','PgDn'],['BracketLeft','['],['BracketRight',']'],['Semicolon',';'],['Quote',"'"],['Backslash','\\'],['Backquote','`'],['ArrowLeft','←',1],['ArrowUp','↑',1],['ArrowDown','↓',1],['ArrowRight','→',1]].map(([k, t, r]) => mkBtn(t, {'data-pckey':k, ...(r?{'data-repeat':'1'}:{})}))),
  mk('div', {cls:'kb-grid',id:'kbQwerty'}, ...['1234567890','QWERTYUIOP','ASDFGHJKL','ZXCVBNM'].map((r, i) => mk('div', {cls:'kb-keys'}, ...r.split('').map(c => mkBtn(c, {'data-pckey':(i?'Key':'Digit')+c})), ...(i===3?[['Comma',','],['Period','.'],['Slash','/']].map(([k, t]) => mkBtn(t, {'data-pckey':k})):[]))))
)

// Core DOM refs & session state (keep video, nav, hint, detail, call, sound, gain, mute, codecLabel, recheck, touch, send, end, stopCall top-level for tests).
const video = $('video'), home = $('main'), hint = byId('hint'), keyField = byId('secret'), button = byId('join'), hostsBox = byId('hosts')
const nav = $('nav'), handle = byId('handle'), quickDock = byId('quickDock'), help = byId('tips'), footer = $('footer'), typing = byId('typing')
const zoomBar = byId('zoomBar'), zoomBox = byId('zoomBox'), quickFit = byId('quickFit'), vmouse = byId('vmouse'), macroBar = byId('macroBar')
const toastEl = byId('toast'), gestureHud = byId('gestureHud'), netHud = byId('netHud'), netHudText = byId('netHudText')
const themeMeta = $('meta[name="theme-color"]'), picker = byId('picker'), save = byId('save'), detail = byId('detail'), topShield = byId('topShield')
const fileStatus = byId('fileStatus'), clipStatus = byId('clipStatus'), clipCopyBtn = byId('clipCopyBtn')
const fileProgBox = byId('fileProgressBox'), fileProgLabel = byId('fileProgLabel'), fileProgFill = byId('fileProgFill')
video.disableRemotePlayback = true
const syncStandalone = () => document.documentElement.classList.toggle('standalone', !!(navigator.standalone || window.matchMedia?.('(display-mode: standalone), (display-mode: fullscreen)').matches))
syncStandalone()
try { window.matchMedia?.('(display-mode: standalone)').addEventListener?.('change', syncStandalone) } catch {}

let secret = location.hash.slice(1).toUpperCase(); if (secret) history.replaceState(null, '', '/')
const valid = s => /^[A-HJ-NP-Z2-9]{20}$/.test(s); if (!valid(secret)) secret = ''
let hostInfo = null, hostPoll = 0, toastTimer = 0, handleIdleTimer = 0, hudFadeTimer = 0, hudHideTimer = 0, lockConfirmTimer = 0, lockConfirmTarget = null
let call = null, sound = null, gain = null, mute = false, tries = 0, retry, wake = null, viewOnly = false, selectedDisplay = 0, displays = [], codecLabel = 'H.264'
let lastView = {w:0,h:0}, resizeTimer = 0, isZoomed = false, pausedByHide = false, stopping = false, cancelCurrentFile = null, snapObjectURL = null, lastClipText = ''
let hevcAutoFallback = false, pointerDown = false, pointerSeq = 0, hoverSettleTimer = 0, lastHoverMsg = null
let dragFlushTimer = 0, lastDragMsg = null, lastVideoTopCss = '', lastDragAria = 'false'
let lastZoomHidden = true, lastZoomLabel = '', lastZoomLeft = null, lastZoomDocked = null

const hideGestureHud = () => { clearTimeout(hudFadeTimer); clearTimeout(hudHideTimer); hudFadeTimer = hudHideTimer = 0; gestureHud.classList.remove('show'); gestureHud.hidden = true; gestureHud.textContent = '' }
const showToast = (text, ms = 2200) => { hideGestureHud(); clearTimeout(toastTimer); toastEl.textContent = text; toastEl.hidden = false; toastTimer = setTimeout(() => { toastEl.hidden = true }, ms) }
const showGestureHud = (text, ms = 850) => {
  clearTimeout(hudFadeTimer); clearTimeout(hudHideTimer); if (gestureHud.textContent !== text) gestureHud.textContent = text
  gestureHud.hidden = false; gestureHud.classList.add('show')
  hudFadeTimer = setTimeout(() => { hudFadeTimer = 0; gestureHud.classList.remove('show'); hudHideTimer = setTimeout(() => { hudHideTimer = 0; gestureHud.hidden = true }, 200) }, ms)
}
const bumpHandleIdle = () => { handle.classList.remove('idle'); clearTimeout(handleIdleTimer); if (!handle.hidden) handleIdleTimer = setTimeout(() => handle.classList.add('idle'), 3500) }

function renderHostCard(info) {
  hostInfo = info; hostsBox.hidden = false; hostsBox.textContent = ''
  const card = mkBtn('', {cls:'host-card', role:'radio', 'aria-checked':'true', html:`<span class="host-icon" aria-hidden="true">${ico(IC.desk,22,'none',1.9)}</span><span class="host-meta"><strong></strong><span><i class="host-dot${info.busy?' busy':''}"></i><em></em></span></span><span class="host-radio" aria-hidden="true"></span>`})
  card.querySelector('strong').textContent = info.name || '我的 Mac'
  card.querySelector('em').textContent = `${info.ip} · ${info.busy ? '已有设备连接中' : (info.direct ? '在线 · 免码直连' : '在线 · 需要连接码')}`
  card.onclick = () => { if (!call && !button.disabled) { if (info.direct || valid(secret)) { tries = 0; connect() } else { keyField.hidden = false; keyField.focus() } } }
  hostsBox.appendChild(card)
  if (info.direct) { keyField.hidden = true; if (!call && !button.disabled) { button.textContent = '控制 ' + (info.name || '这台 Mac'); hint.textContent = info.busy ? '当前已有设备正在控制这台电脑。' : '点选电脑即可直接控制，无需连接码。' } }
  else if (!valid(secret)) { keyField.hidden = false; if (!call && !button.disabled) hint.textContent = 'Mac 已开启连接码验证，请在电脑轻控窗口查看。' }
}
async function refreshHost() {
  if (call || document.hidden) return
  try { const r = await fetch('/host', {cache:'no-store'}); if (!r.ok) throw 0; const info = await r.json(); if (!call) renderHostCard(info) }
  catch { if (!call && !hostInfo && !valid(secret)) { hostsBox.hidden = true; hint.textContent = '未检测到电脑端「轻控」，打开 Mac 软件后自动出现…' } }
}
const startHostPoll = () => { clearInterval(hostPoll); refreshHost(); hostPoll = setInterval(refreshHost, 2500) }

const readPref = (k, choices, num = false) => { try { const r = localStorage.getItem('qingkong.' + k), v = num ? +r : r; if (r !== null && choices.includes(v)) return v } catch {} return choices[0] }
const readFloat = (k, def, lo, hi) => { try { const r = localStorage.getItem('qingkong.' + k), v = Number(r); if (r !== null && Number.isFinite(v) && v >= lo && v <= hi) return v } catch {} return def }
const saveSetting = (k, v) => { try { localStorage.setItem('qingkong.' + k, String(v)) } catch {} }

let quality = readPref('width',[0,1920,2560,3840],true), target = readPref('fps',[60,120,90,30],true), bitrateMode = readPref('bmode',['preset','custom'])
let customBitrate = Math.round(readFloat('bitrate',16,4,60)), inputMode = readPref('inputMode',['pad','pointer']), fitMode = readPref('fit',['contain','cover','fill'])
let pointerSens = readFloat('sens',1,0.5,2.5), scrollSpeed = readFloat('scrollSpeed',1,0.5,2.5), handleLeft = readPref('handleLeft',[0,1],true) === 1

const TOGGLES = [
  ['preferHevc','hevc',1,el => { hevcAutoFallback = false; if (call?.shown) { showToast(el.checked ? '正在切换至 H.265 / HEVC…' : '正在切换至 H.264 High…'); tries = 0; connect() } }],
  ['fast','fast',1,() => selectVideo()], ['zoomLock','lock',0,el => touch.lockZoom(el.checked)], ['nativeDisplay','native',1,() => selectVideo()],
  ['detailToggle','detail',1,el => el.checked ? requestDetail() : clearDetail()], ['autoHideBar','autoHide',1,() => syncChrome()],
  ['smartCursor','smartCursor',1,el => touch.setSmartCursor(el.checked)], ['liveIme','liveIme',1,() => updateModeUI()],
  ['naturalScroll','naturalScroll',1,el => { touch.setNaturalScroll(el.checked); updatePeripheralsUI() }],
  ['swapCmdCtrl','swapCmdCtrl',0,el => { touch.setSwapCmdCtrl(el.checked); updatePeripheralsUI() }],
  ['showHud','showHud',0,() => syncChrome()], ['quickSwitchDisplay','quickSwitch',0,() => syncChrome()]
]
const loadTogglePrefs = () => {
  for (const [id, k, d] of TOGGLES) byId(id).checked = readPref(k, d ? [1, 0] : [0, 1], true) === 1
  byId('bitrateSlider').value = String(customBitrate); byId('sensSlider').value = String(pointerSens); byId('scrollSlider').value = String(scrollSpeed)
}
loadTogglePrefs()
for (const [id, k, , fn] of TOGGLES) { const el = byId(id); el.onchange = () => { saveSetting(k, +el.checked); fn(el) } }

const pwaTopInset = () => topShield?.offsetHeight || 0
const viewportSize = () => ({w: Math.max(320, Math.round(document.documentElement.clientWidth || innerWidth || screen.width || 1024)), h: Math.max(320, Math.round((document.documentElement.clientHeight || innerHeight || screen.height || 768) - pwaTopInset())), dpr: Math.min(2, Math.max(1, Math.round(devicePixelRatio || 1)))})
function syncVideoLayout() {
  const pwaTop = pwaTopInset()
  if (!pwaTop) {
    if (lastVideoTopCss !== '') { lastVideoTopCss = ''; video.style.top = ''; video.style.height = ''; touch?.invalidateLayout?.() }
    return
  }
  const W = Math.max(1, document.documentElement.clientWidth || innerWidth), H = Math.max(1, document.documentElement.clientHeight || innerHeight)
  let top = pwaTop
  if (fitMode === 'contain' && video.videoWidth > 0 && video.videoHeight > 0) {
    const fh = Math.min(H, W * video.videoHeight / video.videoWidth)
    top = Math.max(0, Math.min(pwaTop, Math.ceil(2 * pwaTop - (H - fh))))
  }
  const nextTop = top + 'px'
  if (nextTop !== lastVideoTopCss) {
    lastVideoTopCss = nextTop
    video.style.top = nextTop
    video.style.height = top ? `calc(100vh - ${top}px)` : '100vh'
    touch?.invalidateLayout?.()
  }
}
const getWidth = () => quality || (Math.min(3840, Math.max(1920, Math.round(Math.max(screen.width, screen.height) * devicePixelRatio))) & ~1)
const detailResetTypes = new Set(['wheel', 'tap', 'down', 'up', 'text', 'key'])
const nextPointerSeq = () => { pointerSeq = (pointerSeq + 1) >>> 0; if (!pointerSeq) pointerSeq = 1; return pointerSeq }
const clearDragSettle = () => { if (dragFlushTimer) { clearTimeout(dragFlushTimer); dragFlushTimer = 0 } lastDragMsg = null }
const flushPendingDrag = () => {
  if (dragFlushTimer) { clearTimeout(dragFlushTimer); dragFlushTimer = 0 }
  if (lastDragMsg && call?.dc.readyState === 'open') {
    const m = lastDragMsg; lastDragMsg = null
    try { call.dc.send(JSON.stringify({t:'move', x:m.x, y:m.y, seq:nextPointerSeq()})) } catch {}
  } else lastDragMsg = null
}
const clearHoverSettle = () => { if (hoverSettleTimer) { clearTimeout(hoverSettleTimer); hoverSettleTimer = 0 } lastHoverMsg = null; clearDragSettle() }
function send(msg) {
  if (!stopping && detailResetTypes.has(msg.t) && (isZoomed || recheck || !detail.hidden)) requestDetail()
  if (msg.t === 'down') { flushPendingDrag(); pointerDown = true; clearHoverSettle() }
  else if (msg.t === 'up' || msg.t === 'tap') { flushPendingDrag(); pointerDown = false; clearHoverSettle() }
  const isPureMove = msg.t === 'move' && Object.keys(msg).length === 3
  if (isPureMove && !pointerDown && call?.mouse?.readyState === 'open') {
    const payload = {t:'move', x:msg.x, y:msg.y, seq:nextPointerSeq()}
    if ((call.mouse.bufferedAmount || 0) === 0) {
      try { call.mouse.send(JSON.stringify(payload)) } catch {}
    }
    lastHoverMsg = {x:msg.x, y:msg.y}
    if (hoverSettleTimer) clearTimeout(hoverSettleTimer)
    hoverSettleTimer = setTimeout(() => {
      hoverSettleTimer = 0
      if (!pointerDown && lastHoverMsg && call?.mouse?.readyState === 'open' && (call.mouse.bufferedAmount || 0) === 0) {
        try { call.mouse.send(JSON.stringify({t:'move', x:lastHoverMsg.x, y:lastHoverMsg.y, seq:nextPointerSeq()})) } catch {}
      }
      lastHoverMsg = null
    }, 35)
    return
  }
  if (isPureMove && pointerDown && call?.dc.readyState === 'open' && (call.dc.bufferedAmount || 0) > 16384) {
    lastDragMsg = {x:msg.x, y:msg.y}
    if (!dragFlushTimer) dragFlushTimer = setTimeout(() => {
      dragFlushTimer = 0
      if (pointerDown && lastDragMsg && call?.dc.readyState === 'open') {
        if ((call.dc.bufferedAmount || 0) <= 32768) flushPendingDrag()
        else dragFlushTimer = setTimeout(flushPendingDrag, 12)
      }
    }, 10)
    return
  }
  if (call?.dc.readyState === 'open') {
    if (isPureMove && lastDragMsg) clearDragSettle()
    const out = (msg.t === 'move' || msg.t === 'down' || msg.t === 'up' || msg.t === 'tap') ? {...msg, seq:nextPointerSeq()} : msg
    try { call.dc.send(JSON.stringify(out)) } catch {}
  }
}

const setPressed = (attr, val) => { for (const el of document.querySelectorAll(`[data-${attr}]`)) el.setAttribute('aria-pressed', String(el.dataset[attr] === String(val))) }
function updateQualityUI() {
  setPressed('width', quality); setPressed('fps', target); setPressed('bmode', bitrateMode)
  byId('customBitrateBox').hidden = bitrateMode !== 'custom'; byId('bitrateVal').textContent = customBitrate + ' Mbps'
  const w = getWidth(), h = Math.round(w * 9 / 16)
  const mbps = bitrateMode === 'custom' ? customBitrate : Math.round((byId('fast').checked ? Math.min(26e6, Math.max(8e6, w * h * 4)) : Math.min(36e6, Math.max(12e6, w * h * 5))) / 1e6)
  byId('trafficEst').textContent = `局域网直连免流量 · 峰值速率约 ${mbps} Mbps (${Math.round(mbps * 60 / 8)} MB/分钟)`
  byId('sumQuality').textContent = `${bitrateMode === 'custom' ? customBitrate + 'M' : ({0:'自动',3840:'4K',2560:'1440p'}[quality] || '1080p')} · ${target}帧`
}
const updatePeripheralsUI = () => {
  byId('sensVal').textContent = pointerSens.toFixed(1) + '×'; byId('scrollVal').textContent = scrollSpeed.toFixed(1) + '×'
  byId('sumPeriph').textContent = [pointerSens.toFixed(1) + '×', ...(!byId('naturalScroll').checked ? ['传统滚轮'] : []), ...(byId('swapCmdCtrl').checked ? ['⌘↔⌃'] : [])].join(' · ')
}
const updateModeUI = () => {
  setPressed('mode', inputMode); setPressed('fit', fitMode); video.dataset.fit = fitMode; syncVideoLayout()
  byId('modeHint').textContent = (inputMode === 'pad' ? '轻点左键' : '单指移光标') + ' · 放大单指滑方向 · 双指同向翻页'
  byId('sumScreen').textContent = {cover:'等比铺满', fill:'拉伸填满'}[fitMode] || '原生比例'
  byId('sound').setAttribute('aria-pressed', String(!mute)); byId('viewOnlyBtn').setAttribute('aria-pressed', String(viewOnly))
  typing.placeholder = byId('liveIme').checked ? '直接打字实时同步到 Mac（选词即上屏）' : '输入中文或英文后点发送'
}
const updateSecuritySummary = () => {
  const priv = byId('privacyToggle').checked, autoL = byId('autoLockToggle').checked
  byId('sumSecurity').textContent = [...(priv ? ['防窥中'] : []), ...(autoL ? ['断连锁屏'] : [])].join(' · ') || '防窥 · 锁屏'
  byId('secBanner').classList.toggle('protected', priv)
  byId('secBannerText').textContent = priv ? '防窥屏保护中 · Mac 物理屏幕已遮挡' : 'UDP 局域网加密直连' + (Number.isFinite(call?.rtt) ? ' · ' + call.rtt + ' ms' : '')
}
function syncChrome() {
  const conn = !!call?.shown, open = !nav.hidden, showDock = conn && (open || !byId('autoHideBar').checked)
  quickDock.hidden = !showDock; quickDock.classList.toggle('left', handleLeft); nav.classList.toggle('left', handleLeft)
  handle.hidden = !conn || showDock; handle.setAttribute('aria-expanded', String(open))
  handle.style.left = handleLeft ? 'max(8px,env(safe-area-inset-left))' : ''; handle.style.right = handleLeft ? 'auto' : ''
  if (!handle.hidden) bumpHandleIdle()
  byId('dockOps').setAttribute('aria-pressed', String(open)); byId('dockMacro').setAttribute('aria-pressed', String(!macroBar.hidden))
  byId('dockSwitchDisplay').hidden = !(byId('quickSwitchDisplay').checked && displays.length > 1)
  netHud.hidden = !(conn && byId('showHud').checked); if (!netHud.hidden && !netHudText.textContent) netHudText.textContent = byId('actual').textContent
  syncZoomBar()
}
function syncZoomBar(state) {
  const s = state || touch.getState(), showBar = !!(call?.shown && nav.hidden && s.scale > 1.01)
  if (lastZoomHidden !== !showBar) { lastZoomHidden = !showBar; zoomBar.hidden = !showBar }
  if (!showBar) return
  if (lastZoomLeft !== handleLeft) { lastZoomLeft = handleLeft; zoomBar.classList.toggle('left', handleLeft) }
  const docked = !quickDock.hidden
  if (lastZoomDocked !== docked) { lastZoomDocked = docked; zoomBar.classList.toggle('docked', docked) }
  const label = s.scale.toFixed(1) + '× 还原'
  if (label !== lastZoomLabel) { lastZoomLabel = label; quickFit.textContent = label }
  const tW = (s.fw || innerWidth) * s.scale, tH = (s.fh || innerHeight) * s.scale
  if (tW > 0 && tH > 0) {
    const vW = Math.min(1, (s.w || innerWidth) / tW), vH = Math.min(1, (s.h || innerHeight) / tH)
    zoomBox.style.width = Math.max(8, vW * 54) + 'px'; zoomBox.style.height = Math.max(6, vH * 34) + 'px'
    zoomBox.style.transform = `translate3d(${Math.max(0, Math.min(1 - vW, 0.5 - s.dx / tW - vW / 2)) * 54}px,${Math.max(0, Math.min(1 - vH, 0.5 - s.dy / tH - vH / 2)) * 34}px,0)`
  }
}
const openPage = name => { clearLockConfirm(); help.hidden = true; nav.scrollTop = 0; for (const p of nav.querySelectorAll('.page')) p.hidden = p.id !== 'page-' + name; if (name === 'screen' || name === 'resolution') send({t:'displays'}) }
const setTools = (show, page = 'home') => { nav.hidden = !show; if (show) { typing.blur(); footer.hidden = true; openPage(page) } else { clearLockConfirm(); help.hidden = true } syncChrome() }
const toggleTools = () => setTools(nav.hidden, 'home')
function selectVideo() {
  updateQualityUI(); updateModeUI(); const v = viewportSize(), nat = byId('nativeDisplay').checked; lastView = {w:v.w, h:v.h}
  const msg = {t:'play', width:getWidth(), fps:target, fast:byId('fast').checked, native:nat, viewW:v.w, viewH:v.h, dpr:v.dpr}
  if (bitrateMode === 'custom') msg.bitrate = customBitrate
  if (selectedDisplay > 0 && !nat) msg.display = selectedDisplay
  send(msg)
}

video.addEventListener('pointerdown', e => { if (sound?.state !== 'running') sound?.resume().catch(() => {}); if (!nav.hidden) { e.stopImmediatePropagation(); e.preventDefault(); setTools(false) } })
const touch = window.installTouch(video, send)
const syncTouchPrefs = () => {
  touch.setInputMode(inputMode); touch.setFit(fitMode); touch.lockZoom(byId('zoomLock').checked); touch.setSmartCursor(byId('smartCursor').checked)
  touch.setPointerSensitivity(pointerSens); touch.setScrollSpeed(scrollSpeed); touch.setNaturalScroll(byId('naturalScroll').checked); touch.setSwapCmdCtrl(byId('swapCmdCtrl').checked)
}
syncTouchPrefs(); updateQualityUI(); updatePeripheralsUI(); updateModeUI(); updateSecuritySummary()

// Lossless PNG still-crop overlay when zoomed & idle.
let sequence = 0, recheck = 0, detailDueAt = 0, detailInFlight = false, part = null, view = null, objectURL = null
function dropDetailOverlay() {
  ++sequence; detailInFlight = false; part = view = null
  if (!detail.hidden) { detail.hidden = true; byId('enhanced').hidden = true }
  if (objectURL) { URL.revokeObjectURL(objectURL); objectURL = null }
  if (detail.hasAttribute('src')) detail.removeAttribute('src')
}
function clearDetail() {
  detailDueAt = 0; if (recheck) { clearTimeout(recheck); recheck = 0 }
  dropDetailOverlay()
}
function fireDetailCheck(c) {
  recheck = 0
  if (call !== c || !byId('detailToggle').checked || touch.getState().scale < 1.08 || !video.videoWidth) { detailDueAt = 0; return }
  const rem = detailDueAt - performance.now()
  if (rem > 12) { recheck = setTimeout(() => fireDetailCheck(c), Math.ceil(rem)); return }
  detailDueAt = 0
  const r = video.getBoundingClientRect(), vw = video.videoWidth, vh = video.videoHeight
  const fit = fitMode === 'cover' ? Math.max(r.width / vw, r.height / vh) : Math.min(r.width / vw, r.height / vh)
  const sx = fitMode === 'fill' ? r.width / vw : fit, sy = fitMode === 'fill' ? r.height / vh : fit
  const left = r.left + (r.width - vw * sx) / 2, top = r.top + (r.height - vh * sy) / 2
  const x = Math.max(0, Math.floor(-left / sx)), y = Math.max(0, Math.floor(-top / sy))
  const w = Math.min(vw, Math.ceil((innerWidth - left) / sx)) - x, h = Math.min(vh, Math.ceil((innerHeight - top) / sy)) - y
  if (w <= 0 || h <= 0) return
  view = {left:left+x*sx, top:top+y*sy, width:w*sx, height:h*sy}; detailInFlight = true
  send({t:'detail', seq:sequence, x, y, w, h})
  detailDueAt = performance.now() + 1600
  recheck = setTimeout(() => { recheck = 0; requestDetail() }, 1600)
}
function requestDetail() {
  const c = call
  if (!byId('detailToggle').checked || !c?.shown || c.detail.readyState !== 'open' || !video.videoWidth || touch.getState().scale < 1.08) {
    if (recheck || detailInFlight || !detail.hidden || objectURL) clearDetail()
    return
  }
  if (detailInFlight || part || view || !detail.hidden || objectURL) dropDetailOverlay()
  detailDueAt = performance.now() + 300
  if (!recheck) recheck = setTimeout(() => fireDetailCheck(c), 300)
}
function attachDetail(c) {
  const ch = c.detail; ch.binaryType = 'arraybuffer'; ch.onopen = () => { if (c === call) requestDetail() }
  ch.onmessage = ({data}) => {
    if (c !== call) return
    if (typeof data === 'string') { const [seq, sz] = data.split(' ').map(Number); part = seq === sequence && sz > 0 && sz <= 5242880 && view ? {seq, size:sz, items:[], bytes:0} : null; return }
    if (!part || part.seq !== sequence) return
    part.bytes += data.byteLength; if (part.bytes > part.size) return clearDetail()
    part.items.push(data); if (part.bytes !== part.size) return
    const seq = sequence; detailInFlight = false; detailDueAt = 0; clearTimeout(recheck); recheck = 0; objectURL = URL.createObjectURL(new Blob(part.items, {type:'image/png'})); part = null
    const showDetail = () => { if (seq !== sequence || !view) return; for (const [k, n] of Object.entries(view)) detail.style[k] = n + 'px'; detail.hidden = false; byId('enhanced').hidden = false }
    detail.onload = () => { if (typeof detail.decode === 'function') detail.decode().then(showDetail, showDetail); else showDetail() }
    detail.onerror = () => { if (seq === sequence) clearDetail() }; detail.src = objectURL
  }
}
video.addEventListener('gesturehint', e => { if (call?.shown && e.detail?.text) showGestureHud(e.detail.text, e.detail.kind === 'zoom' ? 1100 : 850) })
video.addEventListener('viewportchange', e => {
  if (stopping) return
  isZoomed = e.detail.scale >= 1.08
  const d = String(!!e.detail.virtualDragging)
  if (d !== lastDragAria) { lastDragAria = d; byId('vmDrag').setAttribute('aria-pressed', d); byId('macroDrag').setAttribute('aria-pressed', d) }
  syncZoomBar(e.detail); if (isZoomed || recheck || !detail.hidden) requestDetail()
})

// Multi-display & resolutions.
const currentDisplayObj = () => displays.find(d => d.id === selectedDisplay) || displays.find(d => d.main) || displays[0] || null
const switchDisplay = d => { selectedDisplay = d.id; if (byId('nativeDisplay').checked) { byId('nativeDisplay').checked = false; saveSetting('native', 0) } renderDisplays(); selectVideo(); showToast('已切换至 ' + d.name) }
function renderDisplays() {
  const list = byId('displayList'); list.textContent = ''
  if (!displays.length) { list.append(mk('div', {cls:'subhint', text:'当前使用 Mac 主显示屏'})); byId('curResLabel').textContent = '跟随被控端'; return syncChrome() }
  const cur = currentDisplayObj(); if (cur && (!selectedDisplay || !displays.some(d => d.id === selectedDisplay))) selectedDisplay = cur.id
  displays.forEach((d, i) => list.append(mkBtn('', {cls:'disp-item', role:'radio', 'aria-checked':String(cur?.id === d.id), on:{onclick:() => { if (selectedDisplay !== d.id) switchDisplay(d) }}}, mk('span', {cls:'disp-dot'}), mk('span', {text:`显示屏 ${i+1} (${d.name})`}))))
  if (cur) {
    byId('curResLabel').textContent = `${cur.custom ? '' : '跟随被控端 '}${cur.w}×${cur.h}${cur.hidpi ? ' (HiDPI)' : ''}`
    const box = byId('resList'); box.textContent = ''
    box.append(mkBtn('', {cls:'res-item', 'aria-checked':String(!cur.custom), on:{onclick:() => { send({t:'setMode', display:cur.id, restore:true}); showToast('正在恢复 Mac 原分辨率…'); openPage('screen') }}}, mk('span', {text:'跟随被控端 (原分辨率)'}), mk('em', {text:cur.custom ? '' : '✓'})))
    const vR = Math.max(innerWidth, innerHeight) / Math.max(1, Math.min(innerWidth, innerHeight))
    for (const [title, items] of [['HiDPI 视网膜清晰', (cur.modes||[]).filter(m => m.hidpi)], ['标准分辨率', (cur.modes||[]).filter(m => !m.hidpi)]]) {
      if (!items.length) continue; box.append(mk('div', {cls:'res-group', text:title}))
      for (const m of items) {
        const isCur = cur.custom && cur.w === m.w && cur.h === m.h && !!cur.hidpi === !!m.hidpi
        const left = mk('span', {text:`${m.w} × ${m.h}${m.hidpi ? ' (HiDPI)' : ''}`})
        if (Math.abs(Math.max(m.w, m.h) / Math.max(1, Math.min(m.w, m.h)) - vR) / vR < 0.06) left.append(mk('small', {text:'适配比例'}))
        box.append(mkBtn('', {cls:'res-item', 'aria-checked':String(isCur), on:{onclick:() => {
          if (byId('nativeDisplay').checked) { byId('nativeDisplay').checked = false; saveSetting('native', 0) }
          send({t:'setMode', display:cur.id, w:m.w, h:m.h, hidpi:!!m.hidpi}); showToast(`正在切换为 ${m.w} × ${m.h}${m.hidpi ? ' (HiDPI)' : ''}…`); openPage('screen')
        }}}, left, mk('em', {text:isCur ? '✓' : (m.hz > 0 ? m.hz + 'Hz' : '')})))
      }
    }
  }
  syncChrome()
}

// 32 KiB chunked file transfer & PNG screenshot.
const resetFileUI = () => { cancelCurrentFile = null; fileProgBox.hidden = true; fileProgFill.style.width = '0%'; byId('sendFile').disabled = false }
const clearFiles = c => { if (c?.download) URL.revokeObjectURL(c.download); resetFileUI(); save.hidden = true; save.removeAttribute('href'); picker.value = ''; fileStatus.textContent = '' }
const fmtSpd = (b, ms) => ms >= 80 && (b / (ms / 1000)) / 1048576 >= 0.1 ? ' · ' + ((b / (ms / 1000)) / 1048576).toFixed(1) + ' MB/s' : ''
function filesFor(c) {
  const dc = c.files; dc.binaryType = 'arraybuffer'
  let upload, uploadId = 0, uploadSeq = 0, incoming, inCancelled = false, startedAt = 0
  const finish = msg => { if (c !== call) return; upload = null; uploadId = 0; clearTimeout(c.fileTimer); if (!incoming) resetFileUI(); fileStatus.textContent = msg }
  const finishIn = msg => { if (c !== call) return; incoming = null; if (!upload) resetFileUI(); if (msg !== undefined) fileStatus.textContent = msg }
  const timeout = () => { clearTimeout(c.fileTimer); c.fileTimer = setTimeout(() => { if (upload) finish('传输超时，请重试') }, 20000) }
  const sendCancelDl = seq => { if (dc.readyState === 'open') try { dc.send(seq ? 'cancel-dl:' + seq : 'cancel-dl') } catch {} }
  picker.onchange = () => {
    const file = picker.files?.[0]; picker.value = ''; if (!file || c !== call || upload || incoming) return
    if (file.size > 256 * 1024 * 1024) return finish('每次最多 256 MB')
    if (dc.readyState !== 'open') return finish('文件通道未就绪，请重试')
    upload = file; const myId = ++uploadSeq; uploadId = myId; startedAt = performance.now()
    byId('sendFile').disabled = true; fileProgBox.hidden = false; fileProgFill.style.width = '0%'; fileProgLabel.textContent = '准备发送 ' + file.name; fileStatus.textContent = ''
    cancelCurrentFile = () => { if (dc.readyState === 'open') try { dc.send('cancel:' + myId) } catch {}; finish('已取消发送') }
    dc.send(JSON.stringify({name:file.name, size:file.size})); timeout()
  }
  async function push(file, myId) {
    try {
      for (let off = 0; off < file.size;) {
        if (c !== call || file !== upload || myId !== uploadId || dc.readyState !== 'open') return
        if (dc.bufferedAmount > 524288) { await new Promise(r => setTimeout(r, 4)); continue }
        const block = await file.slice(off, off + 32768).arrayBuffer()
        if (c !== call || file !== upload || myId !== uploadId || dc.readyState !== 'open') return
        dc.send(block); off += block.byteLength
        const pct = Math.floor(100 * off / file.size); fileProgFill.style.width = pct + '%'; fileProgLabel.textContent = `发送中 ${pct}%${fmtSpd(off, performance.now() - startedAt)}`; timeout()
        if (dc.bufferedAmount > 262144) await new Promise(r => setTimeout(r, 1))
      }
      if (c === call && file === upload && myId === uploadId && dc.readyState === 'open') dc.send('end')
    } catch { if (file === upload && myId === uploadId) finish('发送中断') }
  }
  dc.onmessage = ({data}) => {
    if (call !== c) return
    if (typeof data !== 'string') {
      if (!incoming) return
      incoming.got += data.byteLength; if (incoming.got > incoming.size) return finishIn('文件异常')
      incoming.chunks.push(data); const pct = Math.floor(incoming.got * 100 / Math.max(1, incoming.size))
      fileProgFill.style.width = pct + '%'; fileProgLabel.textContent = `接收中 ${pct}%${fmtSpd(incoming.got, performance.now() - incoming.at)}`; return
    }
    if (data === 'accept' && upload) return void push(upload, uploadId)
    if (data === 'saved') { finish('已存入 Mac 的轻控收件箱'); return showToast('文件已存入轻控收件箱') }
    if (data === 'cancelled' || data.startsWith('cancelled:')) { const id = data.includes(':') ? Number(data.slice(10)) : 0; if (upload && (!id || id === uploadId)) finish('已取消发送'); return }
    if (data === 'error') return finish('Mac 无法保存，请检查文件名或权限')
    if (data === 'cancel') return !incoming && inCancelled ? void (inCancelled = false) : finishIn('接收中断')
    if (data === 'end') {
      if (!incoming && inCancelled) return void (inCancelled = false)
      if (!incoming || incoming.got !== incoming.size) return finishIn('文件不完整')
      if (c.download) URL.revokeObjectURL(c.download)
      c.download = URL.createObjectURL(new Blob(incoming.chunks, {type:'application/octet-stream'}))
      save.href = c.download; save.download = incoming.name; save.textContent = '保存到 iPad · ' + incoming.name; save.hidden = false
      finishIn(''); setTools(true, 'tools'); save.scrollIntoView({block:'nearest'}); return
    }
    try {
      const {name, size, seq} = JSON.parse(data); if (typeof name !== 'string' || !Number.isSafeInteger(size) || size < 0 || size > 268435456) return
      const dlSeq = Number.isSafeInteger(seq) && seq > 0 ? seq : 0
      if (upload) { inCancelled = true; sendCancelDl(dlSeq); return showToast('正在发送文件，请稍后再从 Mac 发送') }
      inCancelled = false; incoming = {name, size, seq:dlSeq, got:0, chunks:[], at:performance.now()}; byId('sendFile').disabled = true
      cancelCurrentFile = () => { inCancelled = true; sendCancelDl(dlSeq); finishIn('已取消接收') }
      setTools(true, 'tools'); fileProgBox.hidden = false; fileProgFill.style.width = '0%'; fileProgLabel.textContent = '正在接收 ' + name
    } catch {}
  }
  dc.onclose = () => { if (c === call) { if (upload) finish('传输中断'); if (incoming) finishIn('接收中断') } }
}
byId('sendFile').onclick = () => picker.click(); byId('cancelFile').onclick = () => cancelCurrentFile?.()
byId('snapBtn').onclick = () => {
  if (!call?.shown || !video.videoWidth) return showToast('当前无可用画面')
  try {
    const cv = document.createElement('canvas'); cv.width = video.videoWidth; cv.height = video.videoHeight; cv.getContext('2d').drawImage(video, 0, 0, cv.width, cv.height)
    cv.toBlob(blob => {
      if (!blob) return showToast('截屏失败')
      if (snapObjectURL) URL.revokeObjectURL(snapObjectURL); const url = snapObjectURL = URL.createObjectURL(blob)
      mk('a', {href:url, download:'轻控截屏-' + new Date().toISOString().replace(/[:T]/g, '-').slice(0, 19) + '.png'}).click()
      setTimeout(() => { if (snapObjectURL === url) { URL.revokeObjectURL(url); snapObjectURL = null } }, 60000)
      showToast(`已保存高清截屏 (${cv.width}×${cv.height})`)
    }, 'image/png')
  } catch { showToast('截屏失败，请重试') }
}

const fmtDur = s => [Math.floor(s/3600), Math.floor((s%3600)/60), s%60].map(n => String(n).padStart(2,'0')).join(':')
const fmtBps = b => !Number.isFinite(b) || b < 0 ? '—' : b >= 1e6 ? (b/1e6).toFixed(2) + ' Mbps' : Math.round(b/1e3) + ' Kbps'

function stopCall() {
  const old = call; stopping = true
  try {
    clearFiles(old); if (old) clearTimeout(old.fileTimer)
    clearTimeout(resizeTimer); clearTimeout(handleIdleTimer); resizeTimer = handleIdleTimer = 0
    pointerDown = false; clearHoverSettle()
    clearLockConfirm(); hideGestureHud(); stopKeyRepeat(); isZoomed = false; clearDetail()
    if (old) { touch.setVirtualMouse(false); touch.reset(true) }
    call = null; clearTimeout(retry)
    if (old) {
      clearInterval(old.stats); if (old.frameToken) video.cancelVideoFrameCallback?.(old.frameToken)
      clearTimeout(old.timer); clearTimeout(old.stable); clearTimeout(old.recover)
      old.abort.abort(); old.source?.disconnect(); if (old.player) old.player.srcObject = null
      if (old.dc.readyState === 'open') try { old.dc.send('bye') } catch {}
      try { old.pc.close() } catch {}
    }
    wake?.release().catch(() => {}); wake = null
    if (document.pictureInPictureElement === video) document.exitPictureInPicture?.().catch(() => {})
    else if (video.webkitPresentationMode === 'picture-in-picture') try { video.webkitSetPresentationMode?.('inline') } catch {}
    video.srcObject = null; viewOnly = false; codecLabel = 'H.264'
    for (const id of ['virtualMouse','macroBarToggle','privacyToggle','autoLockToggle']) byId(id).checked = false
    lastDragAria = 'false'
    for (const id of ['vmDrag','macroDrag']) byId(id).setAttribute('aria-pressed', 'false')
    touch.setViewOnly(false); if (!old) touch.reset(true)
    if (themeMeta) themeMeta.content = '#eff4ff'
    for (const [id, txt] of [['mini','操作'],['actual','— FPS'],['netHudText',''],['loss','正在测量网络'],['netRtt','— ms'],['moreRtt','测量中'],['netBitrate','—'],['netDuration','00:00:00'],['netPath','UDP 内网直连'],['sumNet','网络与指南'],['netCodec','H.264 硬编 / 硬解'],['nativeState','原生比例匹配'],['clipStatus','']]) byId(id).textContent = txt
    netHud.className = ''; byId('rttLine').setAttribute('points', '0,36 240,36')
    lastClipText = ''; clipCopyBtn.hidden = true; displays = []; selectedDisplay = 0
    updateModeUI(); updateSecuritySummary(); typing.blur(); typing.value = ''; clearMods()
    for (const el of [nav, help, footer, handle, quickDock, zoomBar, netHud, vmouse, macroBar]) el.hidden = true
    lastZoomHidden = true; lastZoomLabel = ''; lastZoomLeft = lastZoomDocked = null
    home.hidden = false; startHostPoll()
  } finally { stopping = false }
}
function end(msg, again = false) {
  stopCall(); hint.textContent = msg; button.disabled = false; button.textContent = '重新连接'
  if (again && tries < 3 && !document.hidden) { button.textContent = '正在重连…'; retry = setTimeout(connect, [900, 2500, 5200][tries++]) }
  else if (sound) { sound.close().catch(() => {}); sound = gain = null }
}
const unlockSound = () => { if (!sound) { sound = new (window.AudioContext || window.webkitAudioContext)({latencyHint:'interactive'}); gain = sound.createGain(); gain.gain.value = mute ? 0 : 1; gain.connect(sound.destination) } sound.resume().catch(() => {}) }
const resolution = () => { if (video.videoWidth) byId('size').textContent = byId('netRes').textContent = `${video.videoWidth} × ${video.videoHeight}`; syncVideoLayout() }
video.addEventListener('resize', resolution)

const H264_LEVELS = [[0x1f,3600,108000],[0x20,5120,216000],[0x28,8192,245760],[0x2a,8704,522240],[0x32,22080,589824],[0x33,36864,983040],[0x34,36864,2073600]]
const HEVC_LEVELS = [[93,983040,33177600],[120,2228224,66846720],[123,2228224,133693440],[150,8912896,267386880],[153,8912896,534773760],[156,8912896,1069547520],[180,35651584,1069547520],[183,35651584,2139095040]]
async function checkWebRTCDecoding(key, videoCfg, requirePowerEfficient = false) {
  if (!navigator.mediaCapabilities?.decodingInfo) return false
  try {
    const raw = localStorage.getItem('qingkong.mc.v2')
    const cache = raw ? JSON.parse(raw) : null
    if (cache?.ua === navigator.userAgent && typeof cache.map?.[key] === 'boolean') return cache.map[key]
  } catch {}
  const info = await navigator.mediaCapabilities.decodingInfo({type:'webrtc', video:videoCfg}).catch(() => null)
  const ok = !!(info?.supported && info?.smooth && (!requirePowerEfficient || info.powerEfficient))
  try {
    const raw = localStorage.getItem('qingkong.mc.v2')
    const prev = raw ? JSON.parse(raw) : null
    const fresh = prev?.ua === navigator.userAgent && prev.map ? prev : {ua:navigator.userAgent, map:{}}
    fresh.map[key] = ok
    localStorage.setItem('qingkong.mc.v2', JSON.stringify(fresh))
  } catch {}
  return ok
}
async function upgradeOfferSDP(sdp, width, fps) {
  if (!navigator.mediaCapabilities?.decodingInfo) return sdp
  const height = Math.max(240, Math.round(width * 9 / 16) & ~1), blocks = Math.ceil(width / 16) * Math.ceil(height / 16), pixels = width * height
  const idx = H264_LEVELS.findIndex(([, f, s]) => blocks <= f && blocks * fps <= s), maxIdx = idx < 0 ? H264_LEVELS.length - 1 : idx
  const targetLvl = H264_LEVELS[maxIdx][0]
  const ids = new Set([...sdp.matchAll(/profile-level-id=((?:42e0|640c|6400)[0-9a-f]{2})\b/gi)].map(m => m[1]))
  const reps = new Map()
  const h264Work = Promise.all([...ids].map(async id => {
    const cur = parseInt(id.slice(-2), 16); if (cur >= targetLvl) return
    for (let i = maxIdx; i >= 0; i--) {
      const [lvl] = H264_LEVELS[i]; if (lvl <= cur) break
      const next = id.slice(0, 4) + lvl.toString(16).padStart(2, '0')
      const cfg = {contentType:'video/H264;packetization-mode=1;profile-level-id=' + next, width, height, framerate:fps, bitrate:Math.min(48000000, Math.round(pixels * fps * 0.1))}
      if (await checkWebRTCDecoding(`h264:${next}:${width}x${height}@${fps}`, cfg)) { reps.set(id, next); break }
    }
  }))
  const h265PTs = new Set([...sdp.matchAll(/^a=rtpmap:(\d+)\s+(?:H265|HEVC)\/90000\b/gim)].map(m => m[1]))
  let hevcLvl = null
  const hevcWork = (async () => {
    if (!h265PTs.size) return
    const hIdx = HEVC_LEVELS.findIndex(([, f, s]) => pixels <= f && pixels * fps <= s), hMax = hIdx < 0 ? HEVC_LEVELS.length - 1 : hIdx
    for (let i = hMax; i >= 0; i--) {
      const [lvl] = HEVC_LEVELS[i]
      const cfg = {contentType:'video/H265;profile-id=1;tx-mode=SRST;level-id=' + lvl, width, height, framerate:fps, bitrate:Math.min(40000000, Math.round(pixels * fps * 0.08))}
      if (await checkWebRTCDecoding(`hevc:${lvl}:${width}x${height}@${fps}`, cfg, true)) { hevcLvl = lvl; break }
    }
  })()
  await Promise.all([h264Work, hevcWork])
  if (!reps.size && !hevcLvl) return sdp
  return sdp.split('\r\n').map(l => {
    if (reps.size && l.startsWith('a=fmtp:') && l.includes('packetization-mode=1')) {
      return l.replace(/profile-level-id=([0-9a-f]{6})\b/i, (m, id) => reps.has(id) ? 'profile-level-id=' + reps.get(id) : m)
    }
    if (hevcLvl) {
      const m = /^a=fmtp:(\d+)\s+(.*)$/.exec(l)
      if (m && h265PTs.has(m[1])) {
        const curM = /\blevel-id=(\d+)\b/i.exec(l), curL = curM ? Number(curM[1]) : 93
        if (hevcLvl > curL) return curM ? l.replace(/\blevel-id=\d+\b/i, 'level-id=' + hevcLvl) : `${l};level-id=${hevcLvl}`
      }
    }
    return l
  }).join('\r\n')
}
function applyAdaptiveJitter(c, rttMs) {
  const recv = c?.videoReceiver; if (!recv || !Number.isFinite(rttMs)) return
  c.rttEma = Number.isFinite(c.rttEma) ? (c.rttEma * 0.7 + rttMs * 0.3) : rttMs
  const now = performance.now()
  if (c.jitterSetAt && now - c.jitterSetAt < 3500) return
  const r = c.rttEma, is4K = (video.videoWidth || getWidth()) >= 3200 || !byId('fast').checked, isHighFps = target >= 90
  // Keep 120Hz LAN ultra-crisp while letting WebKit manage jitter natively on normal Wi-Fi so 4K multi-packet frames are never clipped.
  const targetMs = is4K
    ? (r < 4 ? (isHighFps ? 4 : 8) : (r < 22 ? null : (r < 50 ? 35 : 55)))
    : (r < 4 ? 0 : (r < 18 ? null : (r < 45 ? 25 : 45)))
  if (c.jitterMs === targetMs) return
  c.jitterMs = targetMs; c.jitterSetAt = now
  try {
    if ('jitterBufferTarget' in recv) recv.jitterBufferTarget = targetMs
    else if ('playoutDelayHint' in recv) recv.playoutDelayHint = targetMs === null ? null : targetMs / 1000
  } catch {}
}

function watch(c) {
  resolution(); byId('netHostIp').textContent = hostInfo?.ip || location.hostname; byId('netClientIp').textContent = hostInfo?.clientIP || '局域网本机'
  if (!hostInfo?.clientIP) fetch('/host', {cache:'no-store'}).then(r => r.ok ? r.json() : null).then(i => { if (i && c === call) { hostInfo = i; byId('netHostIp').textContent = i.ip || location.hostname; if (i.clientIP) byId('netClientIp').textContent = i.clientIP } }).catch(() => {})
  const ua = navigator.userAgent || ''
  byId('netClientSys').textContent = `${(/iPad/.test(ua)||(navigator.platform==='MacIntel'&&navigator.maxTouchPoints>1))?'iPadOS':/iPhone/.test(ua)?'iOS':/Mac/.test(ua)?'macOS':/Android/.test(ua)?'Android':'Web'} · ${/CriOS|Chrome/.test(ua)?'Chrome':/Safari/.test(ua)?'Safari':'Browser'}`
  let last = null, ratio = 1, good = 0, lastLossAt = 0, frames = 0, prevF = 0, prevT = performance.now(), hevcStallTicks = 0, hevcSlowTicks = 0
  const startedAt = Date.now(), rttHist = []
  const counted = (_, i) => { if (c === call) { frames = i.presentedFrames; c.frameToken = video.requestVideoFrameCallback(counted) } }
  if (video.requestVideoFrameCallback) c.frameToken = video.requestVideoFrameCallback(counted)
  const showFPS = f => { if (Number.isFinite(f)) byId('mini').textContent = byId('actual').textContent = Math.max(0, Math.round(f)) + ' FPS' }
  c.stats = setInterval(async () => {
    if (c !== call) return
    if (c.dc.readyState === 'open') send({t:'ping', ms:Math.round(performance.now())})
    if (!nav.hidden) byId('netDuration').textContent = fmtDur(Math.floor((Date.now() - startedAt) / 1000))
    const now = performance.now(); if (!video.requestVideoFrameCallback) frames = video.getVideoPlaybackQuality?.().totalVideoFrames || 0
    const presFps = prevF > 0 ? (frames - prevF) * 1000 / Math.max(100, now - prevT) : NaN
    if (prevF > 0) showFPS(presFps); prevF = frames; prevT = now
    if (Number.isFinite(c.rtt)) {
      applyAdaptiveJitter(c, c.rtt)
      rttHist.push(c.rtt); if (rttHist.length > 30) rttHist.shift()
      if (!nav.hidden && rttHist.length >= 2) {
        const max = Math.max(20, ...rttHist), st = 240 / (rttHist.length - 1), ln = byId('rttLine')
        ln.setAttribute('points', rttHist.map((v, i) => `${Math.round(i*st)},${Math.round(38-(v/max)*32)}`).join(' '))
        ln.setAttribute('stroke', c.rtt > 45 ? '#ff7a72' : c.rtt > 18 ? '#f5b942' : '#38e5a7')
      }
      if (!nav.hidden) updateSecuritySummary()
    }
    try {
      const stats = await c.pc.getStats(), cands = new Map()
      let pair = null
      stats.forEach(r => {
        if (r.type === 'local-candidate' || r.type === 'remote-candidate') cands.set(r.id, r)
        else if (r.type === 'candidate-pair' && (r.nominated || r.selected) && r.state === 'succeeded') pair = r
      })
      if (pair && c === call) {
        if (!Number.isFinite(c.rtt) && Number.isFinite(pair.currentRoundTripTime)) applyAdaptiveJitter(c, pair.currentRoundTripTime * 1000)
        if (!nav.hidden) {
          const lc = cands.get(pair.localCandidateId), rc = cands.get(pair.remoteCandidateId)
          const lip = lc?.address || lc?.ip || '', rip = rc?.address || rc?.ip || ''
          const vpnLike = /^(198\.18\.|198\.19\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/.test(lip)
          const highLanRtt = rttHist.length >= 4 && rttHist.slice(-4).every(v => v >= 22)
          byId('netPath').textContent = vpnLike ? '疑似经 VPN 网卡（请开绕过局域网）' : highLanRtt ? 'UDP 直连 · 延迟偏高（检查 VPN 绕过）' : `UDP 内网直连${rip ? ' · ' + rip : ''}`
        }
      }
      stats.forEach(r => {
        if (r.type !== 'inbound-rtp' || (r.kind || r.mediaType) !== 'video' || c !== call) return
        const isHevc = byId('preferHevc').checked && !hevcAutoFallback && /h\.?265|hevc/i.test(codecLabel)
        if (isHevc && (r.packetsReceived || 0) >= 30 && (r.packetsLost || 0) === 0 && (r.framesDecoded || 0) === 0) {
          if (++hevcStallTicks >= 2) { hevcAutoFallback = true; showToast('当前设备 HEVC 解码异常，已自动切换至 H.264'); tries = 0; connect(); return }
        } else hevcStallTicks = 0
        if (last) {
          const dt = Math.max(0.1, (r.timestamp - last.timestamp) / 1000), lost = Math.max(0, r.packetsLost - last.packetsLost), cnt = Math.max(0, r.packetsReceived - last.packetsReceived)
          const loss = lost / Math.max(1, cnt + lost), decN = Math.max(0, (r.framesDecoded || 0) - (last.framesDecoded || 0)), dec = decN / dt
          const rxN = Math.max(0, (r.framesReceived || 0) - (last.framesReceived || 0)), dropN = Math.max(0, (r.framesDropped || 0) - (last.framesDropped || 0))
          const bpsRaw = ((r.bytesReceived || 0) - (last.bytesReceived || 0)) * 8 / dt, bpsT = fmtBps(bpsRaw)
          const avgDecMs = decN > 0 ? 1000 * ((r.totalDecodeTime || 0) - (last.totalDecodeTime || 0)) / decN : 0
          if (isHevc && (video.videoWidth || 0) >= 3200 && rxN / dt >= 15 && dec < 25 && (avgDecMs > 28 || dropN / dt >= 10)) {
            if (++hevcSlowTicks >= 4) { hevcAutoFallback = true; showToast('4K HEVC 解码负载过高，已自动切至 H.264 High'); tries = 0; connect(); return }
          } else hevcSlowTicks = 0
          if (!frames) showFPS(dec)
          const stillIdle = dec <= 6 && dropN === 0 && bpsRaw < 2e6
          if (!nav.hidden) {
            if (Number.isFinite(dec)) byId('rates').textContent = stillIdle ? `静帧节能 · 0 掉帧` : `解码 ${Math.round(dec)} · 显示 ${byId('actual').textContent}${dropN > 0 ? ' · 掉帧 ' + dropN : ''}`
            byId('netBitrate').textContent = bpsT; byId('loss').textContent = Number.isFinite(loss) ? (loss * 100).toFixed(1) + '%' : '—'
            if (Number.isFinite(c.rtt)) { const sev = c.rtt > 45 ? ' bad' : c.rtt > 18 ? ' warn' : ''; byId('netRtt').textContent = byId('moreRtt').textContent = byId('sumNet').textContent = c.rtt + ' ms'; byId('netSig').className = 'sig' + sev; netHud.className = sev.trim() }
            byId('timings').textContent = [['缓冲','jitterBufferDelay','jitterBufferEmittedCount'],['解码','totalDecodeTime','framesDecoded']].map(([l, tot, n]) => { const sm = r[n] - last[n], ms = 1000 * (r[tot] - last[tot]) / sm; return sm > 0 && Number.isFinite(ms) && ms >= 0 ? `${l} ${Math.round(ms)} ms` : '' }).filter(Boolean).join(' · ') || '—'
          }
          if (byId('showHud').checked) {
            if (Number.isFinite(c.rtt)) netHud.className = c.rtt > 45 ? 'bad' : c.rtt > 18 ? 'warn' : ''
            netHudText.textContent = `${Number.isFinite(c.rtt) ? c.rtt + ' ms · ' : ''}${stillIdle ? '静帧节能' : byId('actual').textContent} · ${bpsT}`
          }
          const prev = ratio
          if (loss > 0.025 && lost >= 6) { ratio = Math.max(0.28, ratio * 0.82); good = 0; lastLossAt = now }
          else if (loss < 0.005 && lost === 0 && (cnt >= 8 || now - lastLossAt > 6000) && ++good >= 2) { ratio = Math.min(1, ratio + 0.10); good = 0 }
          if (prev !== ratio) send({t:'rate', ratio})
        }
        last = r
      })
    } catch {}
  }, 1000)
}
const show = c => {
  if (c !== call || c.shown) return
  c.shown = true; clearTimeout(c.timer); button.blur(); home.hidden = true; if (themeMeta) themeMeta.content = '#090b11'; syncChrome()
  c.stable = setTimeout(() => { if (c === call) tries = 0 }, 10000)
  navigator.wakeLock?.request('screen').then(w => { if (call === c) wake = w; else w.release() }).catch(() => {}); watch(c)
}

async function connect() {
  pausedByHide = false; stopCall(); clearInterval(hostPoll)
  if (!secret && !keyField.hidden) secret = keyField.value.toUpperCase().replace(/[\s-]/g, '')
  if (secret && !valid(secret)) secret = ''
  if (!secret && !hostInfo?.direct) try { const hr = await fetch('/host', {cache:'no-store'}); if (hr.ok) renderHostCard(await hr.json()) } catch {}
  const useDirect = !secret && !!hostInfo?.direct
  if (!secret && !useDirect) { keyField.hidden = false; hint.textContent = '请检查 20 位连接码，或在 Mac 开启免码直连。'; return startHostPoll() }
  if (!window.RTCPeerConnection) return end('请用新版 Safari 打开此页面。')
  button.disabled = true; button.textContent = '连接中…'; hint.textContent = `正在连接 ${hostInfo?.name || '家里的 Mac'}…`
  let c
  try {
    unlockSound()
    const pc = new RTCPeerConnection({iceServers:[], bundlePolicy:'max-bundle'}), dc = pc.createDataChannel('control')
    const mouse = pc.createDataChannel('mouse', {ordered:false, maxRetransmits:0})
    c = call = {pc, dc, mouse, detail:pc.createDataChannel('detail'), files:pc.createDataChannel('files'), abort:new AbortController(), videoReceiver:null, jitterMs:null}
    attachDetail(c); filesFor(c); c.timer = setTimeout(() => { if (c === call) end('连接超时，请检查同一 Wi-Fi 和 Mac 权限。', true) }, 14000)
    pc.ontrack = ({track, receiver}) => {
      if (c !== call) return
      const isVid = track.kind === 'video'
      if (isVid) { c.videoReceiver = receiver; c.jitterMs = undefined }
      try {
        if ('jitterBufferTarget' in receiver) receiver.jitterBufferTarget = isVid ? null : 0
        else if ('playoutDelayHint' in receiver) receiver.playoutDelayHint = isVid ? null : 0
      } catch {}
      const stream = new MediaStream([track])
      if (isVid) { video.srcObject = stream; video.onplaying = () => show(c); video.play().catch(() => { if (c === call) end('请轻点重新连接以播放画面。') }) }
      else { c.player = new Audio(); c.player.muted = true; c.player.srcObject = stream; c.player.play().catch(() => {}); c.source = sound.createMediaStreamSource(stream); c.source.connect(gain) }
    }
    dc.onmessage = ({data}) => {
      if (c !== call || typeof data !== 'string') return
      if (data === 'ready') { selectVideo(); send({t:'displays'}) }
      else if (data === 'failed') end('请在 Mac 检查录屏权限，然后重新连接。')
      else if (data === 'dirty ' + sequence) requestDetail()
      else if (data === 'native 1' || data === 'native 0') byId('nativeState').textContent = data === 'native 1' ? '已匹配 iPad 原生比例' : '当前使用 Mac 主屏比例'
      else if (data === 'privacy 0') { byId('privacyToggle').checked = false; updateSecuritySummary(); showToast('Mac 本机已解除防窥屏') }
      else if (data === 'clip-ok') { clipStatus.textContent = '已写入 Mac 剪贴板'; showToast('已发送到 Mac 剪贴板') }
      else if (data.startsWith('codec ')) { codecLabel = data.slice(6); byId('netCodec').textContent = codecLabel + ' · 硬编 / 硬解' }
      else if (data.startsWith('pong ')) { c.rtt = Math.max(0, Math.round(performance.now() - Number(data.slice(5)))); applyAdaptiveJitter(c, c.rtt) }
      else if (data.startsWith('cursor ')) { const parts = data.split(' '), x = Number(parts[1]), y = Number(parts[2]), shape = parts[3]; if (x >= 0 && x <= 1 && y >= 0 && y <= 1) touch.remoteCursor(shape ? {x, y, shape} : {x, y}) }
      else if (data.startsWith('{')) try {
        const m = JSON.parse(data)
        if (m.t === 'displays' && Array.isArray(m.items)) { displays = m.items; if (m.active) selectedDisplay = m.active; renderDisplays() }
        else if (m.t === 'modeResult') showToast(m.ok ? (m.restore ? '已恢复 Mac 原分辨率' : '已切换为 ' + m.label) : (m.restore ? '无需恢复原分辨率' : '该分辨率暂不支持切换'))
        else if (m.t === 'clip' && typeof m.text === 'string') { if (!m.text) { lastClipText = ''; clipCopyBtn.hidden = true; clipStatus.textContent = 'Mac 剪贴板为空'; showToast('Mac 剪贴板为空') } else applyClipboardText(m.text) }
      } catch {}
    }
    dc.onclose = () => { if (call === c) end('连接已断开。', true) }
    pc.oniceconnectionstatechange = () => { if (c !== call) return; clearTimeout(c.recover); if (pc.iceConnectionState === 'failed') end('网络连接中断。', true); if (pc.iceConnectionState === 'disconnected') c.recover = setTimeout(() => { if (c === call) end('网络连接中断。', true) }, 3000) }
    const v = pc.addTransceiver('video', {direction:'recvonly'}), caps = RTCRtpReceiver.getCapabilities?.('video')?.codecs || []
    const hevc = (byId('preferHevc').checked && !hevcAutoFallback) ? caps.filter(x => { const f = (x.sdpFmtpLine||'').toLowerCase(); return x.mimeType.toLowerCase()==='video/h265' && (!/profile-id=/.test(f)||/profile-id=1\b/.test(f)) && (!/tier-flag=/.test(f)||/tier-flag=0\b/.test(f)) }) : []
    const rank = s => /profile-level-id=640c/i.test(s.sdpFmtpLine) ? 0 : /profile-level-id=6400/i.test(s.sdpFmtpLine) ? 1 : /profile-level-id=42e0/i.test(s.sdpFmtpLine) ? 2 : 3
    const pref = [...hevc, ...caps.filter(x => x.mimeType.toLowerCase()==='video/h264' && /packetization-mode=1/.test(x.sdpFmtpLine||'')).sort((a,b) => rank(a)-rank(b))]
    if (pref.length && v.setCodecPreferences) v.setCodecPreferences(pref)
    pc.addTransceiver('audio', {direction:'recvonly'})
    const post = (p, b) => fetch(p, {method:'POST', body:b, signal:c.abort.signal, cache:'no-store'})
    const challenge = await (await post('/challenge')).text(), offer = await pc.createOffer()
    const baseSdp = offer.sdp.replace(/(a=fmtp:\d+ [^\r\n]*useinbandfec=1[^\r\n]*)/g, '$1;stereo=1;sprop-stereo=1')
    const upgradedSdp = await upgradeOfferSDP(baseSdp, getWidth(), target)
    try { await pc.setLocalDescription({type:offer.type, sdp:upgradedSdp}) }
    catch (err) { if (err?.name !== 'InvalidModificationError') throw err; await pc.setLocalDescription({type:offer.type, sdp:baseSdp}) }
    const sdp = pc.localDescription.sdp, r = await post('/connect', JSON.stringify({sdp, challenge, proof:useDirect ? '' : sign(secret, 'offer'+challenge+sdp)}))
    if (c !== call) return
    if (r.status === 403) { secret = ''; keyField.hidden = false; return end('需要连接码或连接码已失效，请在 Mac 检查设置。') }
    if (r.status === 409) return end('Mac 上已有连接，请先断开原设备。', tries > 0)
    if (!r.ok) throw Error('连接未建立')
    const ans = await r.json(); if (!useDirect && ans.proof !== sign(secret, 'answer'+challenge+ans.sdp)) return end('无法确认 Mac 身份，请重新扫码。')
    await pc.setRemoteDescription({type:'answer', sdp:ans.sdp})
  } catch (e) { if (!c || c === call) { console.error(e); end('未能连接，请检查 Mac 是否已打开「轻控」。', true) } }
}

$('form').onsubmit = e => { e.preventDefault(); tries = 0; connect() }
byId('leave').onclick = () => { pausedByHide = false; end('已断开。轻点下方按钮可再次连接。') }

// Floating drag, handle, dock, macro bar, settings & virtual mouse.
function makeDraggable(el, grip) {
  let d = null
  grip.onpointerdown = e => { if (e.target.closest('button')) return; const r = el.getBoundingClientRect(); d = {id:e.pointerId, ox:e.clientX-r.left, oy:e.clientY-r.top}; try { grip.setPointerCapture(e.pointerId) } catch {} }
  grip.onpointermove = e => { if (d?.id !== e.pointerId) return; el.style.left = Math.max(4, Math.min(innerWidth-el.offsetWidth-4, e.clientX-d.ox))+'px'; el.style.top = Math.max(4, Math.min(innerHeight-el.offsetHeight-4, e.clientY-d.oy))+'px'; el.style.right = el.style.bottom = 'auto'; el.style.transform = 'none' }
  grip.onpointerup = grip.onpointercancel = () => { d = null }
}
makeDraggable(netHud, netHud); makeDraggable(macroBar, byId('macroGrip')); makeDraggable(vmouse, byId('vmHead'))
let dragH = null, movedH = false
const placeHandle = (x, y) => { handleLeft = x < innerWidth/2; saveSetting('handleLeft', +handleLeft); handle.style.left = handleLeft ? 'max(8px,env(safe-area-inset-left))' : ''; handle.style.right = handleLeft ? 'auto' : ''; handle.style.top = Math.max(14, pwaTopInset() + 6, Math.min(innerHeight-62, y-23))+'px'; syncChrome() }
handle.onpointerdown = e => { bumpHandleIdle(); movedH = false; dragH = {id:e.pointerId, x:e.clientX, y:e.clientY}; try { handle.setPointerCapture(e.pointerId) } catch {} }
handle.onpointermove = e => { if (dragH?.id !== e.pointerId) return; if (Math.hypot(dragH.x-e.clientX, dragH.y-e.clientY) > 6) movedH = true; if (movedH) placeHandle(e.clientX, e.clientY) }
handle.onpointerup = handle.onpointercancel = () => { dragH = null; bumpHandleIdle() }
handle.onclick = e => { if (!movedH || !e.detail) toggleTools(); movedH = false }

const guard = fn => () => viewOnly ? showToast('当前为仅观看模式') : fn()
const setMacro = on => { byId('macroBarToggle').checked = !!on; macroBar.hidden = !on; syncChrome() }
const syncDragLock = n => { const s = String(!!n); lastDragAria = s; byId('vmDrag').setAttribute('aria-pressed', s); byId('macroDrag').setAttribute('aria-pressed', s); touch.setDragCursor(n) }
const sendCombo = str => { const p = str.split('+'), code = p.pop(); send({t:'key', code, cmd:p.includes('cmd'), alt:p.includes('alt'), ctrl:p.includes('ctrl'), shift:p.includes('shift')}) }
byId('dockOps').onclick = toggleTools; byId('dockKey').onclick = () => { setTools(false); footer.hidden = false; openKbTab('ime') }
byId('dockDesktop').onclick = guard(() => send({t:'sys', action:'desktop'})); byId('dockMission').onclick = guard(() => send({t:'sys', action:'mission'}))
byId('dockMacro').onclick = () => setMacro(macroBar.hidden); byId('macroBarToggle').onchange = () => setMacro(byId('macroBarToggle').checked); byId('macroClose').onclick = () => setMacro(false)
byId('dockSwitchDisplay').onclick = () => { if (displays.length > 1) switchDisplay(displays[(displays.findIndex(d => d.id === selectedDisplay) + 1) % displays.length]) }
macroBar.onclick = e => {
  const b = e.target.closest('[data-macro]'); if (!b) return; if (viewOnly) return showToast('当前为仅观看模式')
  const a = b.dataset.macro
  if (a === 'rightClick') touch.clickCursor(true)
  else if (a === 'dragLock') { const n = byId('macroDrag').getAttribute('aria-pressed') !== 'true'; syncDragLock(n); showToast(n ? '拖拽锁已开启' : '拖拽锁已关闭', 1400) }
  else if (a.startsWith('key:')) send({t:'key', code:a.slice(4)}); else sendCombo(a)
}
nav.addEventListener('click', e => { const t = e.target.closest('button[data-nav],button[data-back]'); if (t) openPage(t.dataset.nav || t.dataset.back) })
const scheduleViewportSync = () => {
  if (!call?.shown || !byId('nativeDisplay').checked) return
  const v = viewportSize(); if (Math.abs(v.w-lastView.w)<8 && Math.abs(v.h-lastView.h)<8) return
  clearTimeout(resizeTimer); resizeTimer = setTimeout(() => { resizeTimer = 0; if (call?.shown && byId('nativeDisplay').checked) selectVideo() }, 360)
}
window.addEventListener('resize', () => {
  syncVideoLayout()
  if (handle.style.top) placeHandle(handleLeft ? 0 : innerWidth, parseFloat(handle.style.top) + 23)
  for (const el of [vmouse, macroBar, netHud]) if (!el.hidden && el.style.left) { el.style.left = Math.max(4, Math.min(innerWidth-el.offsetWidth-4, parseFloat(el.style.left)||4))+'px'; el.style.top = Math.max(4, Math.min(innerHeight-el.offsetHeight-4, parseFloat(el.style.top)||4))+'px' }
  scheduleViewportSync()
})
byId('close').onclick = () => setTools(false); byId('how').onclick = () => { byId('howText').hidden = !byId('howText').hidden }
byId('fit').onclick = () => { touch.zoomReset(); setTools(false) }; quickFit.onclick = () => touch.zoomReset()
byId('sound').onclick = () => { if (sound?.state !== 'running') { unlockSound(); mute = false } else mute = !mute; if (gain) gain.gain.value = mute ? 0 : 1; updateModeUI(); showToast(mute ? '已静音' : '已开启声音') }
byId('rotateBtn').onclick = async () => { try { if (screen.orientation?.lock) { const n = innerWidth>=innerHeight?'portrait':'landscape'; await screen.orientation.lock(n); return showToast(n==='portrait'?'已切换竖屏':'已切换横屏') } } catch {} showToast('请手动旋转屏幕') }
byId('viewOnlyBtn').onclick = () => { clearLockConfirm(); viewOnly = !viewOnly; touch.setViewOnly(viewOnly); updateModeUI(); showToast(viewOnly ? '已开启仅观看（防误触）' : '已恢复操控') }
const bindSeg = (id, attr, fn) => { byId(id).onclick = e => { const b = e.target.closest(`[data-${attr}]`); if (b) fn(b.dataset[attr]) } }
bindSeg('inputMode','mode',v => { inputMode = v; saveSetting('inputMode', v); touch.setInputMode(v); updateModeUI() })
bindSeg('displayMode','fit',v => { fitMode = v; saveSetting('fit', v); touch.setFit(v); updateModeUI() })
bindSeg('quality','width',v => { quality = +v; saveSetting('width', quality); selectVideo() })
bindSeg('framerate','fps',v => { target = +v; saveSetting('fps', target); selectVideo() })
bindSeg('bitrateMode','bmode',v => { bitrateMode = v; saveSetting('bmode', v); selectVideo() })
const bindSlider = (id, onIn, onCh) => { const el = byId(id); el.oninput = e => onIn(+e.target.value); el.onchange = e => onCh(+e.target.value) }
bindSlider('bitrateSlider', v => { customBitrate = v; updateQualityUI() }, v => { customBitrate = v; saveSetting('bitrate', v); if (bitrateMode === 'custom') selectVideo() })
bindSlider('sensSlider', v => { pointerSens = v; touch.setPointerSensitivity(v); updatePeripheralsUI() }, v => saveSetting('sens', v))
bindSlider('scrollSlider', v => { scrollSpeed = v; touch.setScrollSpeed(v); updatePeripheralsUI() }, v => saveSetting('scrollSpeed', v))
byId('resetPrefs').onclick = () => {
  try { for (const k of Object.keys(localStorage)) if (k.startsWith('qingkong.')) localStorage.removeItem(k) } catch {}
  quality = 0; target = 60; bitrateMode = 'preset'; customBitrate = 16; inputMode = 'pad'; fitMode = 'contain'; pointerSens = scrollSpeed = 1; handleLeft = false
  loadTogglePrefs(); syncTouchPrefs(); updateQualityUI(); updatePeripheralsUI(); updateModeUI(); syncChrome(); if (call?.shown) selectVideo(); showToast('已恢复全部默认偏好')
}
const setVM = on => { byId('virtualMouse').checked = !!on; vmouse.hidden = !on; touch.setVirtualMouse(!!on); if (!on) syncDragLock(false) }
byId('virtualMouse').onchange = () => setVM(byId('virtualMouse').checked); byId('vmClose').onclick = () => setVM(false)
let vmPadT = null, vmScrT = null; const vmPad = byId('vmPad'), vmScr = byId('vmScroll')
vmPad.onpointerdown = e => { e.preventDefault(); vmPadT = {id:e.pointerId, x:e.clientX, y:e.clientY, t:performance.now(), m:false}; try { vmPad.setPointerCapture(e.pointerId) } catch {} }
vmPad.onpointermove = e => { if (vmPadT?.id !== e.pointerId) return; e.preventDefault(); const now = performance.now(), mx = e.clientX-vmPadT.x, my = e.clientY-vmPadT.y; if (Math.hypot(mx,my)>3) vmPadT.m = true; touch.moveRelative(mx, my, Math.max(4, now-vmPadT.t)); vmPadT.x = e.clientX; vmPadT.y = e.clientY; vmPadT.t = now }
vmPad.onpointerup = e => { if (vmPadT?.id !== e.pointerId) return; const tap = !vmPadT.m; vmPadT = null; if (tap) touch.clickCursor(false) }
vmPad.onpointercancel = () => { vmPadT = null }
vmScr.onpointerdown = e => { e.preventDefault(); vmScrT = {id:e.pointerId, y:e.clientY}; try { vmScr.setPointerCapture(e.pointerId) } catch {} }
vmScr.onpointermove = e => { if (vmScrT?.id !== e.pointerId) return; e.preventDefault(); const dy = e.clientY-vmScrT.y; vmScrT.y = e.clientY; if (dy) touch.wheelCursor(0, 2.5*dy) }
vmScr.onpointerup = vmScr.onpointercancel = () => { vmScrT = null }
byId('vmLeft').onclick = () => touch.clickCursor(false); byId('vmRight').onclick = () => touch.clickCursor(true); byId('vmDrag').onclick = () => syncDragLock(byId('vmDrag').getAttribute('aria-pressed') !== 'true')

// Clipboard sync with LAN HTTP fallback & multi-line tap-to-copy.
function copyViaExecCommand(text) {
  if (typeof document.execCommand !== 'function') return false
  let ok = false; const prev = document.activeElement, ta = mk('textarea', {readonly:'', style:'position:fixed;top:0;left:0;width:1px;height:1px;padding:0;border:0;opacity:0;pointer-events:none;font-size:16px'})
  ta.value = text; document.body.appendChild(ta)
  try { ta.focus({preventScroll:true}); ta.select(); ta.setSelectionRange(0, text.length); ok = document.execCommand('copy') } catch {}
  ta.remove(); if (prev && prev !== document.body && prev.isConnected) try { prev.focus?.({preventScroll:true}) } catch {}
  return ok
}
const markClipCopied = (len, toast) => { lastClipText = ''; clipCopyBtn.hidden = true; clipStatus.textContent = `已复制到 iPad 剪贴板 (${len} 字)`; showToast(toast) }
function applyClipboardText(text) {
  const ok = () => markClipCopied(text.length, '已读取 Mac 剪贴板')
  const fb = () => {
    if (copyViaExecCommand(text)) return ok()
    lastClipText = text; clipCopyBtn.textContent = `一键复制完整内容 (${text.length} 字)`; clipCopyBtn.hidden = false; footer.hidden = false; openKbTab('ime'); typing.value = text
    try { typing.setSelectionRange(0, text.length) } catch { try { typing.select() } catch {} }
    clipStatus.textContent = `局域网 HTTP 需手动确认：可点下方「一键复制」或从输入框复制 (${text.length} 字)`; showToast('已读取 Mac 剪贴板，请点一键复制或从输入框复制')
  }
  if (typeof navigator.clipboard?.writeText === 'function') navigator.clipboard.writeText(text).then(ok).catch(fb); else fb()
}
clipCopyBtn.onclick = () => !lastClipText ? (clipCopyBtn.hidden = true) : copyViaExecCommand(lastClipText) ? markClipCopied(lastClipText.length, '已复制到 iPad 剪贴板') : showToast('请长按下方已选中的输入框点「拷贝」')
byId('clipPush').onclick = async () => {
  try { if (typeof navigator.clipboard?.readText !== 'function') throw 0; const t = await navigator.clipboard.readText(); if (!t) { clipStatus.textContent = 'iPad 剪贴板为空'; return showToast('iPad 剪贴板为空') } send({t:'clipSet', text:t.slice(0, 65536)}) }
  catch { clipStatus.textContent = 'Safari 限制读取剪贴板，请使用键盘输入框粘贴发送'; showToast('请通过键盘输入框粘贴发送') }
}
byId('clipPull').onclick = () => { if (call?.dc.readyState !== 'open') { clipStatus.textContent = '连接未就绪'; return } clipStatus.textContent = '正在读取 Mac 剪贴板…'; send({t:'clipGet'}) }

// Lock confirmation, system actions, tips, security, PiP & fullscreen.
function clearLockConfirm() {
  clearTimeout(lockConfirmTimer); lockConfirmTimer = 0; if (!lockConfirmTarget) return
  lockConfirmTarget.classList.remove('confirming')
  if (lockConfirmTarget.id === 'lockNow') byId('lockNowHint').textContent = '⌃⌘Q'; else if (lockConfirmTarget.dataset.sys === 'lock') lockConfirmTarget.textContent = '锁屏 ⌃⌘Q'
  lockConfirmTarget = null
}
function requestLockMac(btn) {
  if (viewOnly) return showToast('当前为仅观看模式')
  if (lockConfirmTarget === btn) { clearLockConfirm(); send({t:'sys', action:'lock'}); setTools(false); return showToast('已锁定 Mac 屏幕（共享将停止）') }
  clearLockConfirm(); lockConfirmTarget = btn; btn.classList.add('confirming')
  if (btn.id === 'lockNow') byId('lockNowHint').textContent = '再点确认'; else btn.textContent = '再点确认锁屏'
  showToast('锁屏后将断开并停止共享，4 秒内再点确认', 3200); lockConfirmTimer = setTimeout(clearLockConfirm, 4000)
}
byId('sysActions').onclick = e => { const b = e.target.closest('[data-sys]'); if (!b) return; if (b.dataset.sys === 'lock') return requestLockMac(b); if (viewOnly) return showToast('当前为仅观看模式'); send({t:'sys', action:b.dataset.sys}); setTools(false) }
const tip = text => { help.hidden = help.textContent === text && !help.hidden; help.textContent = text; if (!help.hidden) help.scrollIntoView({block:'nearest'}) }
byId('help').onclick = () => tip('• 放大 / 缩小：双指反方向拉开放大（最高 5×），双指内拉缩小还原，贴近 1× 自动归位。\n• 放大后滑方向：放大后单指直接滑动平滑移动观看方向（支持 120Hz 惯性滑行），绝不误点 Mac。\n• 翻页滚动：双指同向上下或同向左右滑动滚动 Mac 页面（原大小与放大后通用，带惯性）。\n• 点击与拖拽：轻点左键，长按右键；原比例单指直接拖拽，放大后轻点再按住或开快捷拖拽锁。\n• 全屏防误触：全屏仅通过「工具 → 全屏/退出全屏」按钮切换，无任何手势误退全屏。')
byId('color').onclick = () => tip('画面采用 ITU-R BT.709 sRGB 标准色彩与硬件高画质编码。原彩显示由 iPadOS 管理，校色时建议在 iPad「设置 → 显示与亮度」中关闭原彩和夜览。')
byId('privacyToggle').onchange = e => { send({t:'privacy', on:e.target.checked}); updateSecuritySummary(); showToast(e.target.checked ? '已开启 Mac 防窥屏' : '已关闭 Mac 防窥屏') }
byId('autoLockToggle').onchange = e => { send({t:'autoLock', on:e.target.checked}); updateSecuritySummary(); showToast(e.target.checked ? '已开启断开自动锁屏' : '已关闭断开自动锁屏') }
byId('lockNow').onclick = () => requestLockMac(byId('lockNow'))

const isInPiP = () => document.pictureInPictureElement === video || video.webkitPresentationMode === 'picture-in-picture'
for (const ev of ['enterpictureinpicture','leavepictureinpicture','webkitpresentationmodechanged']) video.addEventListener(ev, () => { byId('pipState').textContent = isInPiP() ? '退出小窗' : '画中画' })
byId('pipBtn').onclick = async () => {
  try {
    if (document.pictureInPictureElement === video) await document.exitPictureInPicture()
    else if (video.webkitPresentationMode === 'picture-in-picture' && video.webkitSetPresentationMode) video.webkitSetPresentationMode('inline')
    else if (document.pictureInPictureEnabled && video.requestPictureInPicture) { await video.requestPictureInPicture(); setTools(false) }
    else if (video.webkitSupportsPresentationMode?.('picture-in-picture')) { video.webkitSetPresentationMode('picture-in-picture'); setTools(false) }
    else showToast('当前浏览器不支持画中画小窗')
  } catch { showToast('无法开启小窗模式，请稍后重试') }
}
const isFull = () => document.fullscreenElement || document.webkitFullscreenElement
for (const ev of ['fullscreenchange','webkitfullscreenchange']) document.addEventListener(ev, () => { $('#full .m-left').textContent = isFull() ? '退出全屏' : '全屏'; scheduleViewportSync() })
byId('full').onclick = async () => {
  const root = document.documentElement, fb = '浏览器未进入全屏。' + byId('howText').textContent
  try {
    if (isFull()) await (document.exitFullscreen || document.webkitExitFullscreen).call(document)
    else { const enter = root.requestFullscreen || root.webkitRequestFullscreen; if (!enter) return tip(fb); await enter.call(root, {navigationUI:'hide'}); if (!isFull()) await new Promise(r => setTimeout(r, 350)); if (!isFull()) return tip(fb) }
    setTools(false)
  } catch { tip(fb) }
}

// Dual-tab Keyboard & Lifecycle.
const activeMods = {cmd:false, alt:false, ctrl:false, shift:false}, lockedMods = {cmd:false, alt:false, ctrl:false, shift:false}
let lastModTap = {k:'', t:0}, imeComp = false, imeJust = '', imeAt = 0, lastBs = 0, repW = 0, repT = 0, repFired = false, repBtn = null
const stopKeyRepeat = () => { clearTimeout(repW); clearInterval(repT); repW = repT = 0; if (repFired) setTimeout(() => { repFired = false; repBtn = null }, 0); else repBtn = null }
const syncMods = () => { for (const b of document.querySelectorAll('[data-mod]')) { const k = b.dataset.mod; b.setAttribute('aria-pressed', String(activeMods[k])); b.classList.toggle('locked', lockedMods[k]) } }
const clearMods = (all = true) => { for (const k of Object.keys(activeMods)) if (all || !lockedMods[k]) activeMods[k] = lockedMods[k] = false; syncMods() }
const adjustKb = () => { const v = window.visualViewport; if (!v || footer.hidden) return; const lift = innerHeight - v.offsetTop - v.height; footer.style.bottom = lift > 4 ? Math.round(lift + 8) + 'px' : '' }
const openKbTab = tab => { const ime = tab !== 'pc'; for (const b of document.querySelectorAll('[data-ktab]')) b.setAttribute('aria-selected', String(b.dataset.ktab === (ime ? 'ime' : 'pc'))); byId('kbIme').hidden = !ime; byId('kbPc').hidden = ime; byId('liveImeWrap').hidden = !ime; if (ime) typing.focus(); else typing.blur(); adjustKb() }
for (const ev of ['resize','scroll']) window.visualViewport?.addEventListener(ev, adjustKb)
byId('kbHead').onclick = e => { const b = e.target.closest('[data-ktab]'); if (b) openKbTab(b.dataset.ktab) }
byId('done').onclick = () => { footer.hidden = true; typing.blur(); clearMods(true); stopKeyRepeat() }
byId('shortcuts').onclick = e => { const c = e.target.dataset.key; if (c && !viewOnly) send({t:'key', code:c, cmd:c.startsWith('Key')}) }
byId('toggleFn').onclick = () => { const box = byId('kbFn'); box.hidden = !box.hidden; byId('toggleFn').setAttribute('aria-pressed', String(!box.hidden)) }
const sendPcKey = code => { if (viewOnly) showToast('当前为仅观看模式'); else { send({t:'key', code, ...activeMods}); clearMods(false) } }
byId('kbPc').addEventListener('pointerdown', e => { const rep = e.target.closest('[data-repeat]'); if (!rep) return; stopKeyRepeat(); repFired = false; repBtn = rep; const code = rep.dataset.pckey; repW = setTimeout(() => { repFired = true; sendPcKey(code); repT = setInterval(() => sendPcKey(code), 55) }, 360) })
for (const ev of ['pointerup','pointercancel','blur']) window.addEventListener(ev, stopKeyRepeat)
byId('kbPc').onclick = e => {
  if (viewOnly) return showToast('当前为仅观看模式')
  if (repFired && e.target.closest('[data-repeat]') === repBtn) { repFired = false; repBtn = null; return }
  const mod = e.target.closest('[data-mod]')
  if (mod) { const k = mod.dataset.mod, now = performance.now(); if (lockedMods[k]) activeMods[k] = lockedMods[k] = false; else if (activeMods[k] && lastModTap.k === k && now - lastModTap.t < 380) lockedMods[k] = true; else activeMods[k] = !activeMods[k]; lastModTap = {k, t:now}; return syncMods() }
  const key = e.target.closest('[data-pckey]'); if (key) return sendPcKey(key.dataset.pckey)
  const combo = e.target.closest('[data-combo]'); if (combo) { sendCombo(combo.dataset.combo); clearMods(false) }
}
footer.onpointerdown = e => { if (e.target.tagName === 'BUTTON') e.preventDefault() }
const flushLive = (fromEnd = false) => {
  if (!byId('liveIme').checked || imeComp || viewOnly || !typing.value) return
  const v = typing.value; if (!fromEnd && v === imeJust && performance.now() - imeAt < 60) { typing.value = ''; imeJust = ''; return }
  send({t:'text', text:v}); imeJust = fromEnd ? v : ''; if (fromEnd) imeAt = performance.now(); typing.value = ''
}
const sendLiveBs = e => { e.preventDefault(); const now = performance.now(); if (!viewOnly && now - lastBs > 25) { lastBs = now; send({t:'key', code:'Backspace'}) } }
typing.addEventListener('compositionstart', () => { imeComp = true; imeJust = '' })
typing.addEventListener('compositionend', () => { imeComp = false; setTimeout(() => { if (!imeComp) flushLive(true) }, 0) })
typing.addEventListener('input', e => { if (!e.isComposing && !imeComp && e.inputType !== 'insertCompositionText') flushLive(false) })
typing.addEventListener('beforeinput', e => { if (byId('liveIme').checked && !e.isComposing && !imeComp && e.inputType === 'deleteContentBackward' && !typing.value) sendLiveBs(e) })
const typeText = () => { if (viewOnly) return showToast('当前为仅观看模式'); send(typing.value ? {t:'text', text:typing.value} : {t:'key', code:'Enter'}); typing.value = ''; typing.focus() }
byId('type').onclick = typeText
typing.onkeydown = e => { if (e.isComposing || imeComp) return; if (e.key === 'Enter') { e.preventDefault(); typeText() } else if (e.key === 'Backspace' && byId('liveIme').checked && !typing.value) sendLiveBs(e) }

window.addEventListener('pagehide', () => { pausedByHide = false; end('连接已断开。') })
document.addEventListener('visibilitychange', () => {
  if (document.hidden) { clearInterval(hostPoll); if (call && !isInPiP()) { pausedByHide = true; end('切到后台后已暂停，返回自动恢复…') } }
  else if (!call) { if (pausedByHide && (valid(secret) || hostInfo?.direct)) { pausedByHide = false; tries = 0; connect() } else { pausedByHide = false; startHostPoll() } }
})
window.addEventListener('online', () => { if (!call && !document.hidden && (valid(secret) || hostInfo?.direct) && tries > 0) { clearTimeout(retry); tries = 0; connect() } })
startHostPoll()
