'use strict';

window.installTouch = function installTouch(video, transmit) {
  const pointers = new Map(), cursor = document.querySelector('#cursor');
  const clamp = (n, lo, hi) => Math.min(hi, Math.max(lo, n)), dist = (a, b) => Math.hypot(a.x - b.x, a.y - b.y), pt = e => ({x: e.clientX, y: e.clientY});
  const active = () => !!video.srcObject && video.videoWidth > 0 && video.videoHeight > 0;

  let scale = 1, dx = 0, dy = 0, mode = 'idle', origin = null, start = null, last = null, pending = null;
  let flushTimer = 0, pairRAF = 0, panRAF = 0, holdTimer = 0, pairWait = 0, panPrev = null, panPX = 0, panPY = 0;
  let relPrev = null, relTime = 0, position = null, localUntil = 0, sentAt = -Infinity;
  let zoomLocked = false, viewOnly = false, smartCursor = true, virtualMouse = false, fitMode = 'contain', inputMode = 'touch';
  let pointerSens = 1, scrollSpeed = 1, naturalScroll = true, swapCmdCtrl = false, mouseCursor = false, lastRemotePos = null;
  let touchQuietUntil = 0, baseRect = null, lastTapTime = 0, lastTapPt = null, tapDragReady = false, virtualDragging = false;
  let absorbTap = false, lastZoomHint = '', momentumAnchor = null, liftScrollAnchor = null, liftScrollTime = 0;
  let cursorHidden = true, zoomedClass = false;

  const emitHint = (kind, text) => video.dispatchEvent(new CustomEvent('gesturehint', {detail: {kind, text}}));
  const emitZoomHint = z => { const l = z <= 1.01 ? '缩放 1.0×' : '缩放 ' + z.toFixed(1) + '×'; if (l !== lastZoomHint) { lastZoomHint = l; emitHint('zoom', l); } };

  function makeInertia(cfg) {
    let vx = 0, vy = 0, t = 0, n = 0, travel = 0, raf = 0, prev = 0;
    const stop = () => { if (raf) { cancelAnimationFrame(raf); raf = 0; } };
    return {
      active: () => raf !== 0, stop, reset() { vx = vy = n = travel = 0; t = performance.now(); },
      sample(mx, my) {
        const now = performance.now(), dt = now - t; travel += Math.hypot(mx, my);
        if (dt >= 4 && dt <= cfg.maxDt) { vx = n ? vx * (1 - cfg.a) + (mx / dt) * cfg.a : mx / dt; vy = n ? vy * (1 - cfg.a) + (my / dt) * cfg.a : my / dt; n++; }
        else if (dt > cfg.maxDt) vx = vy = n = 0;
        t = now;
      },
      start(onStep) {
        stop(); if (performance.now() - t > cfg.stale || n < 2 || travel < cfg.minT || Math.hypot(vx, vy) < cfg.minS) return;
        prev = performance.now(); let cx = clamp(vx, -cfg.maxV, cfg.maxV), cy = clamp(vy, -cfg.maxV, cfg.maxV);
        const step = now => {
          raf = 0; const dt = Math.min(34, Math.max(4, now - prev)); prev = now;
          const d = Math.pow(cfg.decay, dt / 16.67); cx *= d; cy *= d;
          if (Math.hypot(cx, cy) < cfg.minV) return void cfg.onEnd?.();
          const next = onStep(cx, cy, dt); if (!next) return void cfg.onEnd?.();
          [cx, cy] = next; if (Math.hypot(cx, cy) >= cfg.minV) raf = requestAnimationFrame(step); else cfg.onEnd?.();
        };
        raf = requestAnimationFrame(step);
      }
    };
  }
  const panIn = makeInertia({maxDt: 100, a: 0.58, decay: 0.935, maxV: 5.5, minV: 0.03, minT: 24, minS: 0.4, stale: 55});
  const scrIn = makeInertia({maxDt: 120, a: 0.55, decay: 0.92, maxV: 4.5, minV: 0.04, minT: 18, minS: 0.35, stale: 80, onEnd: () => { momentumAnchor = null; }});
  const stopMomentum = () => { panIn.stop(); scrIn.stop(); momentumAnchor = liftScrollAnchor = null; };
  const startPanMomentum = () => {
    panIn.stop(); if (!active() || scale <= 1.001) return;
    panIn.start((vx, vy, dt) => {
      if (!active() || scale <= 1.001 || pointers.size) return null;
      const pdx = dx, pdy = dy; zoom(scale, dx + vx * dt, dy + vy * dt);
      return [Math.abs(dx - pdx) < 0.05 ? 0 : vx, Math.abs(dy - pdy) < 0.05 ? 0 : vy];
    });
  };
  const startMomentum = anchor => {
    stopMomentum(); if (viewOnly || !anchor || !active()) return;
    momentumAnchor = anchor;
    scrIn.start((vx, vy, dt) => {
      if (viewOnly || !active() || pointers.size || !momentumAnchor) return null;
      const m = (naturalScroll ? 2 : -2) * scrollSpeed, wx = m * vx * dt, wy = m * vy * dt;
      if (Math.abs(wx) >= 0.5 || Math.abs(wy) >= 0.5) { touchQuietUntil = performance.now() + 350; send({t: 'wheel', ...momentumAnchor, dx: wx, dy: wy}); }
      return [vx, vy];
    });
  };

  const cursorVisible = () => inputMode === 'pointer' || virtualMouse || virtualDragging || mouseCursor;
  const curPos = () => ({...(position || (position = {x: 0.5, y: 0.5}))});
  function frame() {
    let b = baseRect;
    if (!b) {
      const ow = video.offsetWidth, oh = video.offsetHeight, ot = video.offsetTop, r = video.getBoundingClientRect();
      if (ow > 0 && oh > 0) {
        b = baseRect = {left: r.left + r.width / 2 - dx - ow / 2, top: r.top + r.height / 2 - dy - oh / 2, w: ow, h: oh, ot};
      } else {
        const w = r.width / scale, h = r.height / scale;
        b = {left: r.left + r.width / 2 - dx - w / 2, top: r.top + r.height / 2 - dy - h / 2, w, h};
      }
    }
    const fit = fitMode === 'cover' ? Math.max(b.w / video.videoWidth, b.h / video.videoHeight) : Math.min(b.w / video.videoWidth, b.h / video.videoHeight);
    return {cx: b.left + b.w / 2, cy: b.top + b.h / 2, fw: fitMode === 'fill' ? b.w : video.videoWidth * fit, fh: fitMode === 'fill' ? b.h : video.videoHeight * fit, w: b.w, h: b.h};
  }
  const boundsOf = f => ({maxX: Math.max(0, (f.fw * scale - f.w) / 2), maxY: Math.max(0, (f.fh * scale - f.h) / 2)});
  const notifyViewport = dims => {
    const f = dims || (active() ? frame() : {fw: 0, fh: 0, w: 0, h: 0});
    video.dispatchEvent(new CustomEvent('viewportchange', {detail: {scale, dx, dy, ...(active() ? boundsOf(f) : {maxX: 0, maxY: 0}), fw: f.fw, fh: f.fh, w: f.w, h: f.h, fitMode, zoomLocked, inputMode, viewOnly, virtualMouse, virtualDragging}}));
  };
  const CURSOR_SHAPES = {
    default: {w: 22, h: 29, hx: 2, hy: 2, body: '<path d="M2 2L2 23L7.6 17.6L12 27L16.3 25L12 16H20Z" stroke="white" stroke-width="1.65" stroke-linejoin="round" fill="#111722"/>'},
    text: {w: 18, h: 24, hx: 9, hy: 12, body: '<path d="M6 3H12M9 3V21M6 21H12" stroke="white" stroke-width="3.6" stroke-linecap="round"/><path d="M6 3H12M9 3V21M6 21H12" stroke="#111722" stroke-width="1.7" stroke-linecap="round"/>'},
    pointer: {w: 24, h: 26, hx: 9, hy: 3, body: '<path d="M9 3.5V14.5L6.6 12.1A1.8 1.8 0 0 0 4 14.6L9.2 21.5C10.3 23 12 23.8 14 23.8H16.2C19.4 23.8 21.5 21.5 21.5 18.2V12.5A1.7 1.7 0 0 0 18.4 11.6A1.7 1.7 0 0 0 15.3 10.7A1.7 1.7 0 0 0 12.2 10.4V3.5A1.6 1.6 0 0 0 9 3.5Z" stroke="white" stroke-width="1.6" stroke-linejoin="round" fill="#111722"/>'},
    grab: {w: 24, h: 24, hx: 12, hy: 12, body: '<path d="M8.5 11.5V6.5A1.3 1.3 0 0 1 11.1 6.5V10.5M11.1 9.5V5.2A1.3 1.3 0 0 1 13.7 5.2V10.5M13.7 9.8V6.2A1.3 1.3 0 0 1 16.3 6.2V11.2M16.3 10.6V8.5A1.3 1.3 0 0 1 18.9 8.5V15.4C18.9 18.9 16.4 21 13.1 21H11.4C8.8 21 7 19.6 5.9 17.3L4.4 14A1.4 1.4 0 0 1 6.8 12.4L8.5 14.2Z" stroke="white" stroke-width="1.5" stroke-linejoin="round" fill="#111722"/>'},
    grabbing: {w: 24, h: 24, hx: 12, hy: 12, body: '<path d="M8.2 12V8.8A1.4 1.4 0 0 1 11 8.8V11.5M11 10.8V8A1.4 1.4 0 0 1 13.8 8V11.5M13.8 11V8.8A1.4 1.4 0 0 1 16.6 8.8V12M16.6 11.5V10.2A1.3 1.3 0 0 1 19.2 10.2V15.5C19.2 18.8 16.8 21 13.5 21H11.5C8.5 21 6.5 19.2 6.2 16.2L5.8 13.2A1.4 1.4 0 0 1 8.2 12Z" stroke="white" stroke-width="1.5" stroke-linejoin="round" fill="#111722"/>'},
    'ew-resize': {w: 26, h: 18, hx: 13, hy: 9, body: '<path d="M2.5 9L8 4.2V7.2H18V4.2L23.5 9L18 13.8V10.8H8V13.8Z" stroke="white" stroke-width="1.5" stroke-linejoin="round" fill="#111722"/>'},
    'ns-resize': {w: 18, h: 26, hx: 9, hy: 13, body: '<path d="M9 2.5L13.8 8H10.8V18H13.8L9 23.5L4.2 18H7.2V8H4.2Z" stroke="white" stroke-width="1.5" stroke-linejoin="round" fill="#111722"/>'},
    crosshair: {w: 24, h: 24, hx: 12, hy: 12, body: '<path d="M12 3V21M3 12H21" stroke="white" stroke-width="3.6" stroke-linecap="round"/><path d="M12 3V21M3 12H21" stroke="#111722" stroke-width="1.7" stroke-linecap="round"/>'},
    'not-allowed': {w: 24, h: 24, hx: 12, hy: 12, body: '<circle cx="12" cy="12" r="8.5" stroke="white" stroke-width="3.4" fill="none"/><path d="M6.2 6.2L17.8 17.8" stroke="white" stroke-width="3.4" stroke-linecap="round"/><circle cx="12" cy="12" r="8.5" stroke="#e53935" stroke-width="1.9" fill="none"/><path d="M6.2 6.2L17.8 17.8" stroke="#e53935" stroke-width="1.9" stroke-linecap="round"/>'}
  };
  let cursorShape = 'default', cursorHotX = 2, cursorHotY = 2, cursorRAF = 0;
  function setCursorShape(shape) {
    const key = Object.prototype.hasOwnProperty.call(CURSOR_SHAPES, shape) ? shape : 'default';
    if (key === cursorShape) return;
    cursorShape = key;
    const spec = CURSOR_SHAPES[key];
    cursorHotX = spec.hx; cursorHotY = spec.hy;
    if (cursor) {
      cursor.setAttribute('width', String(spec.w));
      cursor.setAttribute('height', String(spec.h));
      cursor.setAttribute('viewBox', `0 0 ${spec.w} ${spec.h}`);
      cursor.innerHTML = spec.body;
    }
    drawCursor();
  }
  const drawCursor = cachedFrame => {
    if (cursorRAF) { cancelAnimationFrame(cursorRAF); cursorRAF = 0; }
    if (!cursor) return;
    const hide = !position || !active() || !cursorVisible();
    if (hide !== cursorHidden) { cursorHidden = hide; cursor.toggleAttribute('hidden', hide); }
    if (hide) return;
    const {cx, cy, fw, fh} = (cachedFrame && typeof cachedFrame === 'object') ? cachedFrame : frame();
    cursor.style.transform = `translate3d(${cx + dx + (position.x - 0.5) * fw * scale - cursorHotX + 2}px,${cy + dy + (position.y - 0.5) * fh * scale - cursorHotY + 2}px,0)`;
  };
  const scheduleDrawCursor = () => { if (!cursorRAF) cursorRAF = requestAnimationFrame(drawCursor); };
  function remoteCursor(pos) {
    if (!active()) return;
    if (pos.shape) setCursorShape(pos.shape);
    const now = performance.now(), prev = lastRemotePos; lastRemotePos = pos;
    if (inputMode === 'touch' && !virtualMouse && !mouseCursor) {
      if (!smartCursor || pointers.size || now < touchQuietUntil || !prev || Math.hypot(pos.x - prev.x, pos.y - prev.y) < 0.0015) return;
      mouseCursor = true;
    } else if (now < localUntil || pointers.size) return;
    position = {x: pos.x, y: pos.y}; scheduleDrawCursor();
  }
  const localCursor = m => { if (m.x !== undefined && m.y !== undefined) { position = {x: m.x, y: m.y}; if (cursorVisible()) { localUntil = performance.now() + 220; drawCursor(); } } };
  const send = m => { if (!viewOnly) { if (m.t !== 'move') localCursor(m); transmit(m); } };
  video.style.transformOrigin = 'center'; video.style.touchAction = 'none';

  function normalized(p, allowEdge = false) {
    if (!active()) return;
    const {cx, cy, fw, fh} = frame(); if (!fw || !fh) return;
    const x = 0.5 + (p.x - cx - dx) / (scale * fw), y = 0.5 + (p.y - cy - dy) / (scale * fh);
    if (!allowEdge && (x < 0 || x > 1 || y < 0 || y > 1)) return;
    return {x: clamp(x, 0, 1), y: clamp(y, 0, 1)};
  }
  function zoom(z, x, y) {
    const f = frame(); scale = z; const {maxX, maxY} = boundsOf(f);
    dx = maxX > 0 ? clamp(x, -maxX, maxX) : 0; dy = maxY > 0 ? clamp(y, -maxY, maxY) : 0;
    const wantZoomed = scale > 1.001;
    if (wantZoomed !== zoomedClass) { zoomedClass = wantZoomed; video.classList.toggle('zoomed', wantZoomed); }
    video.style.transform = (scale === 1 && !dx && !dy) ? '' : `translate3d(${dx}px,${dy}px,0) scale(${scale})`;
    notifyViewport(f); drawCursor(f);
  }
  const flushPan = () => {
    if (panRAF) { cancelAnimationFrame(panRAF); panRAF = 0; }
    if (panPX || panPY) { const mx = panPX, my = panPY; panPX = panPY = 0; if (active() && scale > 1.001) zoom(scale, dx + mx, dy + my); }
  };
  const flush = () => { clearTimeout(flushTimer); flushTimer = 0; const m = pending; pending = null; if (m && active()) { sentAt = performance.now(); send(m); } };
  function queue(msg) {
    if (viewOnly) return;
    if (pending && pending.t !== msg.t) flush();
    if (pending && msg.t === 'wheel') { msg.dx += pending.dx; msg.dy += pending.dy; }
    pending = msg; if (msg.t === 'move') localCursor(msg);
    const delay = 4 - (performance.now() - sentAt);
    if (delay <= 0) flush(); else if (!flushTimer) flushTimer = setTimeout(flush, delay);
  }
  const release = () => {
    cancelAnimationFrame(pairRAF); pairRAF = 0; flushPan(); flush(); clearTimeout(holdTimer); clearTimeout(pairWait); holdTimer = pairWait = 0;
    if ((mode === 'drag' || mode === 'relDrag') && last) send({t: 'up', ...last});
    mode = 'idle'; tapDragReady = absorbTap = false; lastZoomHint = ''; panPrev = relPrev = null;
  };
  const releaseVirtualDrag = (raw = false) => { if (!virtualDragging) return false; virtualDragging = false; if (position) (raw ? transmit : send)({t: 'up', ...position}); return true; };
  function reset(clearCursor = false) {
    stopMomentum(); releaseVirtualDrag(); baseRect = lastRemotePos = lastTapPt = null; lastTapTime = 0; release(); pointers.clear();
    if (active() && !clearCursor) zoom(1, 0, 0);
    else { scale = 1; dx = dy = 0; if (zoomedClass) { zoomedClass = false; video.classList.remove('zoomed'); } video.style.transform = ''; if (clearCursor || !active()) { position = null; mouseCursor = false; setCursorShape('default'); } notifyViewport(); }
    drawCursor();
  }
  const pair = () => { const [a, b] = pointers.values(); return {a, b, x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, gap: Math.max(1, dist(a, b))}; };

  function down(e) {
    if (!active() || (e.button !== 0 && e.button !== 2)) return;
    e.preventDefault(); const wasGliding = panIn.active(); stopMomentum();
    const p = pt(e), blocked = mode === 'blocked' || pointers.size >= 2;
    pointers.set(e.pointerId, p); try { video.setPointerCapture(e.pointerId); } catch {}
    release(); if (releaseVirtualDrag()) { drawCursor(); notifyViewport(); }
    if (blocked) { mode = 'blocked'; return; }
    if (pointers.size === 1) {
      origin = panPrev = p; panIn.reset(); last = normalized(p);
      if (!last) { if (scale > 1.001) mode = 'pan'; return; }
      if (e.pointerType === 'mouse') { mouseCursor = true; if (viewOnly) { mode = 'held'; return; } mode = 'drag'; send({t: 'down', ...last, right: e.button === 2}); }
      else {
        mouseCursor = false; touchQuietUntil = performance.now() + 350; if (inputMode === 'pointer' && !position) position = {...last};
        drawCursor(); absorbTap = wasGliding;
        tapDragReady = !viewOnly && !wasGliding && !!lastTapPt && performance.now() - lastTapTime <= 280 && dist(p, lastTapPt) < 24;
        mode = 'tap';
        if (!viewOnly && !wasGliding) holdTimer = setTimeout(() => {
          if (mode !== 'tap' || !active()) return; mode = 'held';
          const t = (inputMode === 'pointer' && scale <= 1.001) ? curPos() : last;
          if (t) { send({t: 'tap', ...t, right: true}); emitHint('right', '右键'); }
        }, 500);
      }
    } else if (pointers.size === 2) { mouseCursor = false; touchQuietUntil = performance.now() + 350; drawCursor(); scrIn.reset(); mode = 'pair'; start = origin = {...pair(), scale}; }
  }
  function updatePair(final = false) {
    cancelAnimationFrame(pairRAF); pairRAF = 0; if (pointers.size !== 2 || !active()) return;
    const now = pair();
    if (mode === 'pair') {
      const vax = now.a.x - start.a.x, vay = now.a.y - start.a.y, vbx = now.b.x - start.b.x, vby = now.b.y - start.b.y;
      const da = Math.hypot(vax, vay), db = Math.hypot(vbx, vby), travel = dist(now, start), spread = Math.abs(now.gap - start.gap), dot = vax * vbx + vay * vby;
      if (Math.min(da, db) < 2 && !final) { if (!pairWait) pairWait = setTimeout(() => { pairWait = 0; updatePair(true); }, 48); return; }
      const opp = dot <= 0, cos = (da > 0 && db > 0) ? dot / (da * db) : 0;
      const pMin = opp ? Math.max(8, Math.min(14, start.gap * 0.04)) : Math.max(10, Math.min(18, start.gap * 0.05));
      if (!zoomLocked && spread >= pMin && (opp || spread >= travel * 1.15)) mode = 'zoom';
      else if ((cos > 0.55 && travel >= 6 && spread <= travel * 0.65) || (zoomLocked && travel >= 4.5)) mode = 'scroll';
      else if (final && !zoomLocked && spread >= pMin && spread > travel) mode = 'zoom';
      else if (travel >= 10 && travel > spread * 1.35) mode = 'scroll';
      else return;
      clearTimeout(pairWait); pairWait = 0; if (mode === 'scroll') emitHint('scroll', '滚动');
    }
    if (mode === 'zoom') {
      const z = clamp(start.scale * now.gap / start.gap, 1, 5), {cx, cy} = frame();
      zoom(z, now.x - cx - (origin.x - cx - dx) * z / scale, now.y - cy - (origin.y - cy - dy) * z / scale); emitZoomHint(scale);
    } else if (mode === 'scroll') {
      const dest = normalized(start, true); let mx = now.x - origin.x, my = now.y - origin.y;
      if (Math.abs(my) >= 6 && Math.abs(mx) <= 1.5 && Math.abs(mx) < Math.abs(my) * 0.15) mx = 0;
      else if (Math.abs(mx) >= 6 && Math.abs(my) <= 1.5 && Math.abs(my) < Math.abs(mx) * 0.15) my = 0;
      if (dest && (mx || my)) { touchQuietUntil = performance.now() + 350; scrIn.sample(mx, my); const m = (naturalScroll ? 2 : -2) * scrollSpeed; send({t: 'wheel', ...dest, dx: m * mx, dy: m * my}); }
    }
    if (mode !== 'pair') origin = now;
  }
  function moveRelativeDelta(mx, my, dtMs) {
    const {fw, fh} = frame(); if (!fw || !fh) return;
    const gain = (1 + Math.min(0.85, (dtMs > 0 ? Math.hypot(mx, my) / dtMs : 0) * 0.35)) * pointerSens, p = curPos();
    position = {x: clamp(p.x + (mx * gain) / (fw * scale), 0, 1), y: clamp(p.y + (my * gain) / (fh * scale), 0, 1)};
    last = {...position}; queue({t: 'move', ...position});
  }
  function move(e) {
    if (!active()) return;
    const p = pt(e);
    if (!pointers.has(e.pointerId)) {
      if (e.pointerType === 'mouse' && !pointers.size && !e.buttons) { mouseCursor = true; const d = normalized(p); if (d) { position = d; drawCursor(); queue({t: 'move', ...d}); } }
      return;
    }
    e.preventDefault(); pointers.set(e.pointerId, p); if (mode === 'blocked') return;
    if (pointers.size === 2 && (mode === 'pair' || mode === 'zoom' || mode === 'scroll')) { if (!pairRAF) pairRAF = requestAnimationFrame(() => updatePair()); return; }
    const slop = e.pointerType === 'mouse' ? 4 : e.pointerType === 'pen' ? 6 : (inputMode === 'pointer' && scale <= 1.001 && !tapDragReady ? 5 : 10);
    if (mode === 'tap' && dist(p, origin) > slop) {
      clearTimeout(holdTimer); holdTimer = 0;
      if (scale > 1.001 && !tapDragReady) { mode = 'pan'; panPrev = origin; panIn.reset(); emitHint('pan', '移动视野'); }
      else if (viewOnly) mode = 'held';
      else if (inputMode === 'pointer' && scale <= 1.001) {
        const cur = curPos(); relPrev = origin; relTime = performance.now();
        if (tapDragReady) { mode = 'relDrag'; last = cur; send({t: 'down', ...cur}); emitHint('drag', '拖动'); } else mode = 'relMove';
      } else { mode = 'drag'; send({t: 'down', ...last}); emitHint('drag', '拖动'); }
    }
    if (mode === 'pan' && panPrev) { const mx = p.x - panPrev.x, my = p.y - panPrev.y; panPX += mx; panPY += my; panPrev = p; panIn.sample(mx, my); if (!panRAF) panRAF = requestAnimationFrame(flushPan); }
    else if ((mode === 'relMove' || mode === 'relDrag') && relPrev) { const now = performance.now(), mx = p.x - relPrev.x, my = p.y - relPrev.y, dt = Math.max(4, Math.min(80, now - relTime)); relPrev = p; relTime = now; if (mx || my) moveRelativeDelta(mx, my, dt); }
    else if (mode === 'drag') { last = normalized(p, true) || last; queue({t: 'move', ...last}); }
  }
  function up(e) {
    if (!pointers.has(e.pointerId)) return;
    e.preventDefault(); if (pairRAF || mode === 'pair') updatePair(true); flushPan();
    const prevMode = mode, anchor = prevMode === 'scroll' && start ? normalized(start, true) : null; pointers.delete(e.pointerId);
    if (active()) {
      if (e.pointerType !== 'mouse') touchQuietUntil = performance.now() + 350;
      if (prevMode === 'tap' && !viewOnly && !absorbTap) { const t = (inputMode === 'pointer' && scale <= 1.001) ? curPos() : last; if (t) { send({t: 'tap', ...t}); lastTapTime = performance.now(); lastTapPt = pt(e); } }
      if (prevMode === 'drag') last = normalized(pt(e), true) || last;
    }
    const blocked = prevMode === 'blocked'; release();
    if (prevMode === 'zoom' && pointers.size < 2 && scale > 1 && scale < 1.08) { zoom(1, 0, 0); emitZoomHint(1); }
    if (prevMode === 'pan' && !pointers.size && scale > 1.001) startPanMomentum();
    if (prevMode === 'scroll' && anchor) { if (!pointers.size) startMomentum(anchor); else if (pointers.size === 1) { liftScrollAnchor = anchor; liftScrollTime = performance.now(); } }
    else if (!pointers.size && liftScrollAnchor) { const s = liftScrollAnchor; liftScrollAnchor = null; if (performance.now() - liftScrollTime <= 140) startMomentum(s); }
    if (blocked && pointers.size) mode = 'blocked';
  }
  const cancel = e => { if (pointers.delete(e.pointerId)) { stopMomentum(); release(); if (pointers.size) mode = 'blocked'; } };

  for (const [ev, fn] of [['pointerdown', down], ['pointermove', move], ['pointerup', up], ['pointercancel', cancel], ['lostpointercapture', cancel]]) video.addEventListener(ev, fn);
  video.addEventListener('touchstart', e => { if (e.cancelable && (e.touches.length >= 2 || active())) e.preventDefault(); }, {passive: false});
  video.addEventListener('touchmove', e => { if (e.cancelable && e.touches.length >= 1) e.preventDefault(); }, {passive: false});
  for (const ev of ['contextmenu', 'gesturestart', 'gesturechange', 'gestureend', 'dragstart']) video.addEventListener(ev, e => e.preventDefault(), {passive: false});
  video.addEventListener('wheel', e => {
    const p = pt(e), dest = normalized(p); if (!dest) return; e.preventDefault(); stopMomentum();
    if (e.ctrlKey) { if (!zoomLocked) { const z = clamp(scale * Math.exp(-0.01 * e.deltaY), 1, 5), {cx, cy} = frame(); zoom(z, p.x - cx - (p.x - cx - dx) * z / scale, p.y - cy - (p.y - cy - dy) * z / scale); emitZoomHint(scale); } }
    else { const u = (e.deltaMode === 0 ? 1 : e.deltaMode === 1 ? 16 : 400) * (naturalScroll ? -1 : 1) * scrollSpeed; queue({t: 'wheel', ...dest, dx: e.deltaX * u, dy: e.deltaY * u}); }
  }, {passive: false});

  const validKey = /^(Key[A-Z]|Digit[0-9]|Arrow(Left|Right|Up|Down)|Enter|Escape|Tab|Backspace|Delete|Space|Home|End|PageUp|PageDown|Minus|Equal|BracketLeft|BracketRight|Semicolon|Quote|Backquote|Comma|Period|Slash|Backslash|F([1-9]|1[0-2]))$/;
  window.addEventListener('keydown', e => {
    if (viewOnly || !active() || e.defaultPrevented || e.isComposing || e.target.isContentEditable || e.target.closest?.('input,textarea,select,[role=textbox]')) return;
    const code = e.code === 'NumpadEnter' ? 'Enter' : e.code; if (e.target.closest?.('button') && (code === 'Space' || code === 'Enter')) return;
    const cmdKey = swapCmdCtrl ? e.ctrlKey : e.metaKey, ctrlKey = swapCmdCtrl ? e.metaKey : e.ctrlKey;
    if (!(cmdKey || ctrlKey || e.altKey) && e.key && Array.from(e.key).length === 1 && code !== 'Space') { e.preventDefault(); send({t: 'text', text: e.key}); }
    else if (validKey.test(code)) { e.preventDefault(); send({t: 'key', code, cmd: cmdKey, shift: e.shiftKey, alt: e.altKey, ctrl: ctrlKey}); }
  });

  const zoomReset = () => { stopMomentum(); if (active()) zoom(1, 0, 0); else { scale = 1; dx = dy = 0; video.style.transform = ''; notifyViewport(); } };
  for (const ev of ['blur', 'pagehide']) window.addEventListener(ev, () => reset());
  document.addEventListener('visibilitychange', () => { if (document.hidden) reset(); });
  video.addEventListener('resize', () => reset());
  window.addEventListener('resize', () => { baseRect = null; if (active()) zoom(scale, dx, dy); else drawCursor(); });
  if (typeof ResizeObserver === 'function') { try { new ResizeObserver(() => { baseRect = null; }).observe(video); } catch {} }

  return {
    reset, zoomReset, remoteCursor, setCursorShape, invalidateLayout: () => { baseRect = null; }, lockZoom: v => { zoomLocked = !!v; notifyViewport(); },
    setViewOnly: v => { const n = !!v; if (n && !viewOnly) { stopMomentum(); releaseVirtualDrag(true); release(); } viewOnly = n; notifyViewport(); },
    setSmartCursor: v => { smartCursor = !!v; if (!smartCursor && inputMode === 'touch' && !virtualMouse) { mouseCursor = false; drawCursor(); } },
    setVirtualMouse: v => { virtualMouse = !!v; if (virtualMouse && !position) position = {x: 0.5, y: 0.5}; if (!virtualMouse) releaseVirtualDrag(); drawCursor(); notifyViewport(); },
    moveRelative: (mx, my, dt = 16) => { if (active() && !viewOnly) moveRelativeDelta(mx, my, dt); },
    clickCursor: (right = false) => { if (active() && !viewOnly) { send({t: 'tap', ...curPos(), right: !!right}); if (right) emitHint('right', '右键'); } },
    setDragCursor: downState => { if (!active() || viewOnly || !!downState === virtualDragging) return; virtualDragging = !!downState; send({t: virtualDragging ? 'down' : 'up', ...curPos()}); if (virtualDragging) emitHint('drag', '拖动'); drawCursor(); notifyViewport(); },
    wheelCursor: (wx, wy) => { if (active() && !viewOnly) { const s = (naturalScroll ? 1 : -1) * scrollSpeed; queue({t: 'wheel', ...curPos(), dx: wx * s, dy: wy * s}); } },
    setPointerSensitivity: v => { const n = Number(v); pointerSens = Number.isFinite(n) ? clamp(n, 0.5, 2.5) : 1; },
    setScrollSpeed: v => { const n = Number(v); scrollSpeed = Number.isFinite(n) ? clamp(n, 0.5, 2.5) : 1; },
    setNaturalScroll: v => { naturalScroll = !!v; }, setSwapCmdCtrl: v => { swapCmdCtrl = !!v; },
    setFit: f => { fitMode = (f === 'cover' || f === 'fill') ? f : 'contain'; baseRect = null; if (active()) zoom(scale, dx, dy); else notifyViewport(); },
    setInputMode: m => { inputMode = m === 'pointer' ? 'pointer' : 'touch'; lastTapTime = 0; lastTapPt = null; if (inputMode === 'touch') { mouseCursor = false; touchQuietUntil = performance.now() + 350; } else if (!position) position = {x: 0.5, y: 0.5}; drawCursor(); notifyViewport(); },
    getState: () => ({scale, dx, dy, ...(active() ? boundsOf(frame()) : {maxX: 0, maxY: 0}), fitMode, zoomLocked, inputMode, viewOnly, virtualMouse, virtualDragging})
  };
};
