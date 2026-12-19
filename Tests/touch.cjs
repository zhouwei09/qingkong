// Run from the project root with build/node_modules/playwright-core and local Chrome.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const dir = path.resolve('build/touch');
const logs = path.resolve('Tests/Logs/touch');
fs.mkdirSync(dir, {recursive: true});
fs.mkdirSync(logs, {recursive: true});
process.env.TMPDIR = dir;
const {chromium} = require('../build/node_modules/playwright-core');
const seed = 0xacf809;
const profile = fs.mkdtempSync(path.join(dir, 'profile-'));
const trace = [];
let context;
(async () => {
  context = await chromium.launchPersistentContext(profile, {
    executablePath: process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    args: ['--no-first-run', '--disable-background-networking', '--disable-sync', '--disable-component-update'],
    headless: true, offline: true, viewport: {width: 1000, height: 800}, hasTouch: true
  });
  const page = context.pages()[0];
  page.on('pageerror', err => trace.push({error: err.stack}));
  const markup = fs.readFileSync('Link/Web/index.html', 'utf8').replace(/<script .*?<\/script>|<link [^>]*>/g, '');
  await page.setContent(markup);
  await page.addStyleTag({path: 'Link/Web/style.css'});
  const layout = await page.evaluate(() => {
    document.querySelector('main').hidden = true;
    const video = getComputedStyle(document.querySelector('video'));
    const detail = getComputedStyle(document.querySelector('#detail'));
    return [video.position, video.objectFit, video.touchAction, detail.position, detail.pointerEvents];
  });
  trace.push({name: 'desktop and detail styles', input: ['index.html', 'style.css'], result: layout});
  assert.deepEqual(layout, ['fixed', 'contain', 'none', 'fixed', 'none']);
  await page.addScriptTag({path: 'Link/Web/touch.js'});
  await page.evaluate(() => {
    window.v = document.querySelector('video');
    const source = document.createElement('canvas');
    source.width = 1600;
    source.height = 900;
    v.srcObject = source.captureStream(1);
    Object.defineProperties(v, {videoWidth: {value: 1600}, videoHeight: {value: 900}});
    window.out = [];
    window.touch = installTouch(v, m => out.push(m));
    window.fire = ([type, id, x, y, device = 'touch', button = 0]) => {
      if (type === 'reset') return touch.reset();
      if (type === 'blur') return window.dispatchEvent(new Event('blur'));
      if (type === 'offline') { v.srcObject = null; return; }
      if (type === 'key') return document.querySelector(id).dispatchEvent(new KeyboardEvent('keydown',
        {key: x, code: y, bubbles: true, metaKey: device === 'cmd'}));
      v.dispatchEvent(new PointerEvent('pointer' + type, {pointerId: id, clientX: x, clientY: y, pointerType: device, button, cancelable: true}));
    };
  });
  async function run(name, input, kinds) {
    const result = await page.evaluate(async events => {
      out.length = 0;
      for (const event of events) {
        if (typeof event === 'number') await new Promise(done => setTimeout(done, event));
        else fire(event);
      }
      await new Promise(done => requestAnimationFrame(done));
      return {messages: out, transform: v.style.transform};
    }, input);
    trace.push({name, input, result});
    if (kinds) assert.deepEqual(result.messages.map(m => m.t), kinds, name);
    return result;
  }

  // Basic single-finger & mouse interactions at 1x (default touch mode).
  await page.touchscreen.tap(500, 400);
  const captured = await page.evaluate(() => out);
  trace.push({name: 'Chrome touchscreen tap', input: [500, 400], result: captured});
  assert.deepEqual(captured, [{t: 'tap', x: 0.5, y: 0.5}]);

  const d = ['down', 1, 500, 400], u = ['up', 1, 500, 400], m = ['move', 1, 630, 500];
  let r = await run('centre', [d, u], ['tap']);
  assert.deepEqual(r.messages[0], {t: 'tap', x: 0.5, y: 0.5});
  await run('letterbox', [['down', 1, 500, 100], ['up', 1, 500, 100]], []);
  r = await run('long-press', [d, 530, u], ['tap']);
  assert.equal(r.messages[0].right, true);
  // Touch fingertip micro-jitter (7px) during 500ms hold must still fire right-click, while 15px starts drag.
  await page.evaluate(() => {
    window.hints = [];
    v.addEventListener('gesturehint', e => hints.push(e.detail));
  });
  r = await run('long-press-with-jitter', [d, ['move', 1, 505, 405], 530, ['up', 1, 505, 405]], ['tap']);
  assert.equal(r.messages[0].right, true);
  assert.ok(await page.evaluate(() => hints.some(h => h.kind === 'right' && h.text === '右键')));
  await page.evaluate(() => { hints.length = 0; });
  await run('drag-above-touch-slop', [d, ['move', 1, 515, 400], ['up', 1, 515, 400]], ['down', 'move', 'up']);
  assert.ok(await page.evaluate(() => hints.some(h => h.kind === 'drag' && h.text === '拖动')));
  await run('unzoomed-single-finger-drag', [d, m, ['up', 1, 630, 500]], ['down', 'move', 'up']);
  await run('cancel-drag', [d, m, ['cancel', 1, 500, 500], u], ['down', 'move', 'up']);
  await run('blur-drag', [d, m, ['blur'], u], ['down', 'move', 'up']);
  await run('reset-hold', [d, ['reset'], 540, u], []);
  await run('mouse', [['down', 1, 500, 400, 'mouse', 2], ['up', 1, 500, 400, 'mouse', 2]], ['down', 'up']);

  // Two-finger parallel scroll at 1x (vertical AND horizontal).
  r = await run('wheel-vertical-1x', [d, ['down', 2, 700, 400], ['move', 1, 500, 375], ['move', 2, 700, 375], ['up', 2, 700, 375], u], ['wheel']);
  assert.equal(r.messages[0].dy, -50);
  r = await run('wheel-horizontal-1x', [d, ['down', 2, 700, 400], ['move', 1, 560, 400], ['move', 2, 760, 400], ['up', 2, 760, 400], u], ['wheel']);
  assert.equal(r.messages[0].dx, 120);
  await run('vertical-finger-scroll', [d, ['down', 2, 500, 600], ['move', 1, 500, 370], ['move', 2, 500, 570], ['up', 2, 500, 570], u], ['wheel']);
  await run('ignore-three-tap', [d, ['down', 2, 700, 400], ['down', 3, 300, 400], ['up', 2, 700, 400], ['up', 3, 300, 400], u], []);

  // Two-finger pinch apart = zoom IN.
  r = await run('pinch-out-zoom-in', [['down', 1, 400, 400], ['down', 2, 600, 400], ['move', 1, 300, 400], ['move', 2, 700, 400], ['up', 2, 700, 400], u], []);
  assert.ok(r.transform.includes('scale(2)'));
  r = await run('zoom-tap', [['down', 1, 250, 400], ['up', 1, 250, 400]], ['tap']);
  assert.equal(r.messages[0].x, 0.375);

  // While zoomed: single-finger swipe = PAN viewport ("滑方向"), ZERO remote messages!
  r = await run('zoomed-single-finger-pan', [['down', 1, 500, 400], ['move', 1, 580, 440], ['up', 1, 580, 440]], []);
  assert.ok(r.transform.includes('80px, 40px') && r.transform.includes('scale(2)'));
  r = await run('zoomed-single-finger-pan-reverse', [['down', 1, 500, 400], ['move', 1, 440, 360], ['up', 1, 440, 360]], []);
  assert.ok(r.transform.includes('20px, 0px') && r.transform.includes('scale(2)'));
  r = await run('zoomed-single-finger-pan-before-lift', [['down', 1, 500, 400], ['move', 1, 540, 450]], []);
  assert.ok(r.transform.includes('60px, 50px') && r.transform.includes('scale(2)'));
  await run('zoomed-pan-lift', [['up', 1, 540, 450]], []);
  // Tap-then-drag escape hatch while zoomed drags remote Mac.
  await run('zoomed-tap-and-drag', [d, u, 40, d, m, ['up', 1, 630, 500]], ['tap', 'down', 'move', 'up']);

  // While zoomed: two-finger parallel swipe UP/DOWN and LEFT/RIGHT = Mac scroll ("翻动")!
  const left = ['down', 1, 400, 400], right = ['down', 2, 600, 400];
  r = await run('zoomed-two-finger-scroll-vertical', [left, right, ['move', 1, 400, 350], ['move', 2, 600, 350], ['up', 2, 600, 350], ['up', 1, 400, 350]], ['wheel']);
  assert.equal(r.messages[0].dy, -100);
  assert.ok(r.transform.includes('scale(2)'));
  r = await run('zoomed-two-finger-scroll-horizontal', [left, right, ['move', 1, 340, 400], ['move', 2, 540, 400], ['up', 2, 540, 400], ['up', 1, 340, 400]], ['wheel']);
  assert.equal(r.messages[0].dx, -120);
  assert.ok(r.transform.includes('scale(2)'));

  // Two-finger pinch inward = zoom OUT back to 1x!
  r = await run('pinch-in-zoom-out', [['down', 1, 300, 400], ['down', 2, 700, 400], ['move', 1, 400, 400], ['move', 2, 600, 400], ['up', 2, 600, 400], ['up', 1, 400, 400]], []);
  assert.equal(r.transform, '');

  // Asymmetric thumb-anchored pinch-out & pinch-in must zoom (NOT get hijacked into scroll).
  r = await run('asymmetric-pinch-out', [['down', 1, 400, 400], ['down', 2, 560, 400], ['move', 1, 404, 400], ['move', 2, 582, 400], 20, ['move', 1, 406, 400], ['move', 2, 660, 400], ['up', 2, 660, 400], ['up', 1, 406, 400]], []);
  assert.ok(r.transform.includes('scale(') && !r.transform.includes('scale(1)'), 'asymmetric pinch-out failed: ' + r.transform);
  const afterAsymOut = await page.evaluate(() => touch.getState().scale);
  assert.ok(afterAsymOut > 1.4, 'expected scale > 1.4, got ' + afterAsymOut);
  r = await run('asymmetric-pinch-in', [['down', 1, 400, 400], ['down', 2, 660, 400], ['move', 1, 403, 400], ['move', 2, 635, 400], 20, ['move', 1, 404, 400], ['move', 2, 520, 400], ['up', 2, 520, 400], ['up', 1, 404, 400]], []);
  assert.ok(await page.evaluate(() => touch.getState().scale) < afterAsymOut);

  // Window resize (e.g., iPad soft keyboard or Safari bar) must preserve current zoom scale.
  await page.evaluate(() => { touch.reset(); });
  r = await run('window-resize-preserves-zoom', [['down', 1, 400, 400], ['down', 2, 600, 400], ['move', 1, 300, 400], ['move', 2, 700, 400], ['up', 2, 700, 400], ['up', 1, 300, 400]], []);
  assert.ok(r.transform.includes('scale(2)'));
  const resizedTransform = await page.evaluate(() => { window.dispatchEvent(new Event('resize')); return v.style.transform; });
  assert.ok(resizedTransform.includes('scale(2)'), 'window resize wiped zoom: ' + resizedTransform);
  await page.evaluate(() => touch.reset());

  // Fast two-finger flick must trigger inertial momentum scrolling after lifting both fingers.
  const mom = await page.evaluate(async () => {
    out.length = 0; touch.reset();
    fire(['down', 1, 400, 500]); fire(['down', 2, 600, 500]);
    for (let i = 1; i <= 4; i++) {
      fire(['move', 1, 400, 500 - i * 32]);
      fire(['move', 2, 600, 500 - i * 32]);
      await new Promise(done => setTimeout(done, 16));
    }
    const beforeLift = out.length;
    fire(['up', 2, 600, 372]);
    await new Promise(done => setTimeout(done, 12));
    fire(['up', 1, 400, 372]);
    await new Promise(done => setTimeout(done, 180));
    return {beforeLift, afterLift: out.length, allWheel: out.every(m => m.t === 'wheel')};
  });
  trace.push({name: 'two-finger-momentum-flick', result: mom});
  assert.ok(mom.allWheel && mom.afterLift > mom.beforeLift, 'momentum scroll did not fire: ' + JSON.stringify(mom));
  await page.evaluate(() => touch.reset());

  // Snap near-1x pinch cleanly to 1x.
  r = await run('snap-near-1x-up', [['down', 1, 300, 400], ['down', 2, 700, 400], ['move', 1, 200, 400], ['move', 2, 800, 400], ['up', 2, 800, 400], ['up', 1, 200, 400]], []);
  assert.ok(r.transform.includes('scale(1.5)'));
  r = await run('snap-near-1x-down', [['down', 1, 300, 400], ['down', 2, 700, 400], ['move', 1, 361, 400], ['move', 2, 639, 400], ['up', 2, 639, 400], ['up', 1, 361, 400]], []);
  assert.equal(r.transform, '');

  // Staggered dual-finger reports still scroll cleanly without false pinch.
  const two = ['down', 2, 700, 400];
  r = await run('scroll-lock-with-spread', [['reset'], d, two, ['move', 1, 500, 380], ['move', 2, 700, 380], 48, ['move', 1, 480, 340], ['move', 2, 720, 346], ['up', 2, 720, 346], u]);
  assert.ok(r.messages.length >= 2 && r.messages.every(m => m.t === 'wheel'));
  assert.equal(r.messages[0].dy, -40);
  assert.equal(r.messages[1].dy, -74);
  assert.equal(r.transform, '');
  r = await run('vertical-stagger', [d, ['down', 2, 500, 600], ['move', 1, 500, 365], 35, ['move', 2, 500, 565], ['up', 2, 500, 565], u], ['wheel']);
  assert.equal(r.transform, '');

  // Third finger cancels active gesture cleanly and NEVER triggers fullscreen exit.
  r = await run('third-finger-cancels-zoom', [['reset'], left, right, ['move', 1, 300, 400], ['move', 2, 700, 400], 32, ['down', 3, 800, 400], ['move', 1, 200, 400], ['up', 3, 800, 400], ['up', 2, 700, 400], ['up', 1, 200, 400]], []);
  assert.ok(r.transform.includes('scale(2)'));
  await page.evaluate(() => {
    window.tripleExits = 0;
    v.addEventListener('threefingerswipe', () => window.tripleExits++);
  });
  await run('three-finger-down-does-not-exit-fullscreen', [['down', 1, 300, 200], ['down', 2, 500, 200], ['down', 3, 700, 200], ['move', 1, 300, 500], ['move', 2, 500, 500], ['move', 3, 700, 500], ['up', 3, 700, 500], ['up', 2, 500, 500], ['up', 1, 300, 500]], []);
  assert.equal(await page.evaluate(() => window.tripleExits), 0);

  // Zoom lock blocks pinch while preserving 2-finger scroll.
  await page.evaluate(() => { touch.reset(); touch.lockZoom(true); });
  r = await run('zoom-lock-blocks-pinch', [d, two, ['move', 1, 450, 400], ['move', 2, 750, 400], ['up', 2, 750, 400], u], []);
  assert.equal(r.transform, '');
  r = await run('zoom-lock-allows-scroll', [left, right, ['move', 1, 400, 350], ['move', 2, 600, 350], ['up', 2, 600, 350], ['up', 1, 400, 350]], ['wheel']);
  assert.equal(r.messages[0].dy, -100);
  await page.evaluate(() => touch.lockZoom(false));

  // Smart cursor in touch mode.
  await page.evaluate(() => { touch.reset(); touch.setInputMode('touch'); touch.setSmartCursor(true); });
  await run('touch-hides-cursor', [d, u], ['tap']);
  assert.equal(await page.evaluate(() => document.querySelector('#cursor').hasAttribute('hidden')), true);
  await page.waitForTimeout(380);
  await page.evaluate(() => { touch.remoteCursor({x: 0.5, y: 0.5}); });
  assert.equal(await page.evaluate(() => document.querySelector('#cursor').hasAttribute('hidden')), true);
  await page.evaluate(() => { touch.remoteCursor({x: 0.65, y: 0.55}); });
  assert.equal(await page.evaluate(() => document.querySelector('#cursor').hasAttribute('hidden')), false);
  await run('touch-hides-cursor-again', [d, u], ['tap']);
  assert.equal(await page.evaluate(() => document.querySelector('#cursor').hasAttribute('hidden')), true);

  // Pointer (trackpad) mode: 1x moves cursor relatively (including crisp 7px micro-nudges); zoomed single-finger still pans viewport!
  await page.evaluate(() => { touch.reset(); touch.setInputMode('pointer'); });
  r = await run('pointer-relative-micro-nudge', [['down', 1, 500, 400], ['move', 1, 507, 400], ['up', 1, 507, 400]], ['move']);
  assert.ok(r.messages[0].x > 0.5 && r.messages[0].y === 0.5);
  await page.evaluate(() => { touch.reset(); touch.setInputMode('pointer'); });
  r = await run('pointer-relative-move', [['down', 1, 500, 400], ['move', 1, 550, 420], ['up', 1, 550, 420]], ['move']);
  assert.ok(r.messages[0].x > 0.5 && r.messages[0].y > 0.5);
  r = await run('pointer-zoomed-pan', [left, right, ['move', 1, 300, 400], ['move', 2, 700, 400], ['up', 2, 700, 400], ['up', 1, 300, 400], ['down', 1, 500, 400], ['move', 1, 560, 430], ['up', 1, 560, 430]], []);
  assert.ok(r.transform.includes('60px, 30px') && r.transform.includes('scale(2)'));

  // View-only mode blocks remote input while allowing local zoom & pan.
  await page.evaluate(() => { touch.reset(); touch.setInputMode('touch'); touch.setViewOnly(true); });
  await run('view-only-blocks-tap-and-key', [d, u, ['key', 'body', 'a', 'KeyA']], []);
  r = await run('view-only-allows-local-zoom-pan', [left, right, ['move', 1, 300, 400], ['move', 2, 700, 400], ['up', 2, 700, 400], ['up', 1, 300, 400], ['down', 1, 500, 400], ['move', 1, 550, 420], ['up', 1, 550, 420]], []);
  assert.ok(r.transform.includes('50px, 20px') && r.transform.includes('scale(2)'));
  await page.evaluate(() => { touch.setViewOnly(false); touch.reset(); });

  // Virtual Mouse & Macro Bar cursor accuracy + drag-lock sync.
  await page.evaluate(() => { touch.reset(); touch.setInputMode('touch'); });
  await run('touch-tap-records-cursor-pos', [['down', 1, 200, 250], ['up', 1, 200, 250]], ['tap']);
  const macroRight = await page.evaluate(() => {
    out.length = 0;
    touch.clickCursor(true);
    return out.slice();
  });
  trace.push({name: 'macro-right-click-uses-last-tap-pos', result: macroRight});
  assert.equal(macroRight.length, 1);
  assert.equal(macroRight[0].right, true);
  assert.ok(Math.abs(macroRight[0].x - 0.2) < 0.01 && Math.abs(macroRight[0].y - 0.2333) < 0.02,
    'right-click used stale/center position: ' + JSON.stringify(macroRight[0]));

  await page.evaluate(() => { touch.setVirtualMouse(true); });
  assert.equal(await page.evaluate(() => document.querySelector('#cursor').hasAttribute('hidden')), false);
  const vmMsgs = await page.evaluate(() => {
    out.length = 0;
    touch.moveRelative(40, 20, 16);
    touch.clickCursor(true);
    touch.setDragCursor(true);
    touch.setDragCursor(false);
    return out.map(m => ({t: m.t, right: !!m.right}));
  });
  assert.deepEqual(vmMsgs, [{t: 'move', right: false}, {t: 'tap', right: true}, {t: 'down', right: false}, {t: 'up', right: false}]);

  // Enabling viewOnly while drag-lock is active must emit virtualDragging=false and send 'up'.
  const dragViewOnly = await page.evaluate(() => {
    let lastDetail = null;
    const onChange = e => { lastDetail = e.detail; };
    v.addEventListener('viewportchange', onChange);
    out.length = 0;
    touch.setDragCursor(true);
    touch.setViewOnly(true);
    v.removeEventListener('viewportchange', onChange);
    touch.setViewOnly(false);
    return {kinds: out.map(m => m.t), virtualDragging: lastDetail?.virtualDragging};
  });
  trace.push({name: 'view-only-clears-drag-lock', result: dragViewOnly});
  assert.deepEqual(dragViewOnly, {kinds: ['down', 'up'], virtualDragging: false});
  await page.evaluate(() => { touch.setVirtualMouse(false); touch.reset(); });

  // Fit modes (cover & fill).
  await page.evaluate(() => { touch.setFit('cover'); });
  r = await run('cover-full-height-tap', [['down', 1, 500, 100], ['up', 1, 500, 100]], ['tap']);
  assert.ok(r.messages[0].y < 0.2);
  await page.evaluate(() => { touch.setFit('fill'); touch.reset(); });
  r = await run('fill-full-tap', [['down', 1, 500, 100], ['up', 1, 500, 100]], ['tap']);
  assert.ok(Math.abs(r.messages[0].y - 0.125) < 0.01);
  await page.evaluate(() => { touch.setFit('contain'); touch.reset(); });

  // Fast zoomed single-finger flick must trigger smooth inertial pan glide with zero remote messages,
  // and tapping mid-glide must stop the glide WITHOUT sending an accidental remote click.
  const panMom = await page.evaluate(async () => {
    out.length = 0; touch.reset();
    fire(['down', 1, 400, 400]); fire(['down', 2, 600, 400]);
    fire(['move', 1, 300, 400]); fire(['move', 2, 700, 400]);
    fire(['up', 2, 700, 400]); fire(['up', 1, 300, 400]);
    fire(['down', 1, 500, 400]);
    for (let i = 1; i <= 4; i++) {
      fire(['move', 1, 500 + i * 35, 400]);
      await new Promise(done => setTimeout(done, 16));
    }
    const atLift = touch.getState().dx;
    fire(['up', 1, 640, 400]);
    await new Promise(done => setTimeout(done, 160));
    const afterGlide = touch.getState().dx;
    // Now flick again and tap 30ms later to catch/stop glide without accidental Mac click.
    touch.reset();
    fire(['down', 1, 400, 400]); fire(['down', 2, 600, 400]);
    fire(['move', 1, 300, 400]); fire(['move', 2, 700, 400]);
    fire(['up', 2, 700, 400]); fire(['up', 1, 300, 400]);
    fire(['down', 1, 500, 400]);
    for (let i = 1; i <= 4; i++) {
      fire(['move', 1, 500 + i * 35, 400]);
      await new Promise(done => setTimeout(done, 16));
    }
    fire(['up', 1, 640, 400]);
    await new Promise(done => setTimeout(done, 30));
    fire(['down', 1, 500, 400]); fire(['up', 1, 500, 400]);
    const dxAtCatch = touch.getState().dx;
    await new Promise(done => setTimeout(done, 80));
    const dxAfterCatch = touch.getState().dx;
    return {atLift, afterGlide, count: out.length, dxAtCatch, dxAfterCatch};
  });
  trace.push({name: 'zoomed-single-finger-momentum-pan', result: panMom});
  assert.ok(panMom.count === 0 && panMom.afterGlide > panMom.atLift + 20, 'pan momentum did not glide: ' + JSON.stringify(panMom));
  assert.equal(panMom.dxAfterCatch, panMom.dxAtCatch, 'tap did not halt pan momentum');
  await page.evaluate(() => touch.reset());

  // Peripheral controls: sensitivity, scroll speed, natural scroll inversion, Cmd<->Ctrl swap, and orthogonal jitter filter.
  await page.evaluate(() => {
    touch.reset();
    touch.setInputMode('pointer');
    touch.moveRelative(-2000, 0, 16);
    touch.setPointerSensitivity(2.0);
  });
  const fastPtr = await run('pointer-sensitivity-2x', [['down', 1, 500, 400], ['move', 1, 540, 400], ['up', 1, 540, 400]], ['move']);
  await page.evaluate(() => {
    touch.reset();
    touch.moveRelative(-2000, 0, 16);
    touch.setPointerSensitivity(1.0);
  });
  const normalPtr = await run('pointer-sensitivity-1x', [['down', 1, 500, 400], ['move', 1, 540, 400], ['up', 1, 540, 400]], ['move']);
  assert.ok(fastPtr.messages[0].x > normalPtr.messages[0].x * 1.5, '2x pointer sensitivity did not increase travel');

  await page.evaluate(() => {
    touch.reset();
    touch.setInputMode('touch');
    touch.setNaturalScroll(false);
    touch.setScrollSpeed(2.0);
  });
  const revScroll = await run('scroll-inverted-and-2x', [left, right, ['move', 1, 400, 380], ['move', 2, 600, 380], ['up', 2, 600, 380], ['up', 1, 400, 380]], ['wheel']);
  assert.equal(revScroll.messages[0].dy, 80);
  await page.evaluate(() => {
    touch.setNaturalScroll(true);
    touch.setScrollSpeed(1.0);
  });
  const axisClean = await run('scroll-orthogonal-jitter-filter', [left, right, ['move', 1, 401, 370], ['move', 2, 601, 370], ['up', 2, 601, 370], ['up', 1, 401, 370]], ['wheel']);
  assert.equal(axisClean.messages[0].dx, 0);
  assert.equal(axisClean.messages[0].dy, -60);

  await page.evaluate(() => {
    touch.setSwapCmdCtrl(true);
    out.length = 0;
    document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'c', code: 'KeyC', ctrlKey: true, bubbles: true}));
    touch.setSwapCmdCtrl(false);
  });
  const swapped = await page.evaluate(() => out.slice());
  trace.push({name: 'external-keyboard-swap-cmd-ctrl', result: swapped});
  assert.equal(swapped.length, 1);
  assert.equal(swapped[0].cmd, true);
  assert.equal(swapped[0].ctrl, false);

  // Keyboard & 1000 interrupted fuzz gestures.
  await run('keys', [['reset'], ['key', 'input', 'x', 'KeyX'], ['key', 'body', 'a', 'KeyA'], ['key', 'body', 'c', 'KeyC', 'cmd'], ['key', 'body', 'Enter', 'Enter']], ['text', 'key', 'key']);
  let s = seed;
  const rng = n => ((s = (Math.imul(1664525, s) + 1013904223) >>> 0) % n);
  const events = [];
  for (let i = 0; i < 1000; i++) {
    events.push(d, ['move', 1, rng(1200) - 100, rng(1000) - 100], ['move', 1, rng(1200) - 100, rng(1000) - 100],
      [['cancel', 'up', 'blur', 'reset'][rng(4)], 1, 500, 400], ['reset']);
  }
  r = await run('1000 interrupted gestures', events);
  let pressed = false;
  for (const msg of r.messages) {
    assert.ok(msg.x >= 0 && msg.x <= 1 && msg.y >= 0 && msg.y <= 1);
    if (msg.t === 'down') { assert.ok(!pressed); pressed = true; }
    if (msg.t === 'up') { assert.ok(pressed); pressed = false; }
  }
  assert.ok(!pressed);

  // Dynamic remote cursor shapes update SVG geometry and reset cleanly.
  const cursorShapes = await page.evaluate(() => {
    const el = document.querySelector('#cursor');
    touch.setInputMode('pointer');
    touch.remoteCursor({x: 0.4, y: 0.4, shape: 'text'});
    const textVb = el.getAttribute('viewBox');
    touch.remoteCursor({x: 0.5, y: 0.5, shape: 'ew-resize'});
    const ewVb = el.getAttribute('viewBox');
    touch.reset(true);
    const resetVb = el.getAttribute('viewBox');
    touch.setInputMode('touch');
    return {textVb, ewVb, resetVb};
  });
  trace.push({name: 'dynamic-cursor-shapes', result: cursorShapes});
  assert.equal(cursorShapes.textVb, '0 0 18 24');
  assert.equal(cursorShapes.ewVb, '0 0 26 18');
  assert.equal(cursorShapes.resetVb, '0 0 22 29');

  await run('offline', [['offline'], d, m, u, ['key', 'body', 'a', 'KeyA']], []);
  // Calling reset() while offline must not throw or produce NaN in transform/state.
  const offlineReset = await page.evaluate(() => {
    touch.reset();
    return {state: touch.getState(), transform: v.style.transform};
  });
  assert.equal(offlineReset.transform, '');
  assert.equal(offlineReset.state.scale, 1);
  assert.ok(Number.isFinite(offlineReset.state.dx) && Number.isFinite(offlineReset.state.dy));
  assert.ok(trace.every(t => !t.error));
  const summary = {seed, passed: trace.map(t => t.name), browser: context.browser()?.version()};
  fs.writeFileSync(path.join(logs, 'browser.json'), JSON.stringify(summary, null, 2));
  console.log(summary);
})().catch(e => {
  const file = path.join(logs, 'failure-' + Date.now() + '.json');
  fs.writeFileSync(file, JSON.stringify({seed, error: e.stack, trace}, null, 2));
  console.error(e.stack, file); process.exitCode = 1;
}).finally(async () => {
  await context?.close();
  fs.rmSync(profile, {recursive: true, force: true});
});
