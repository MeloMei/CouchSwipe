#!/usr/bin/env node
// Headless Pixel 9 screenshots of web/index.html against the stand-in Mac, driven over CDP.
// One browser per run, an isolated profile directory, a random debugging port; always torn down on exit.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { startMockMac, DEFAULT_TOKEN } from './mock_mac.mjs';

export const CHROME = process.env.COUCHSWIPE_CHROME
  || path.join(os.homedir(), 'Library/Caches/ms-playwright/chromium_headless_shell-1248/chrome-headless-shell-mac-arm64/chrome-headless-shell');

export const PIXEL_9 = { width: 412, height: 915, deviceScaleFactor: 2.625 };
const TAP_HOLD_MS = 160;
// Backdrop-filtered glass needs a few compositor frames after a seek before its pixels are final.
const FRAME_SETTLE_MS = 90;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// ── CDP plumbing ──

class Cdp {
  constructor(url) {
    this.nextId = 0;
    this.pending = new Map();
    this.listeners = new Map();
    this.socket = new WebSocket(url);
    this.ready = new Promise((resolve, reject) => {
      this.socket.addEventListener('open', resolve, { once: true });
      this.socket.addEventListener('error', () => reject(new Error('CDP connection failed')), { once: true });
    });
    this.socket.addEventListener('message', (event) => this.dispatch(JSON.parse(event.data)));
    this.socket.addEventListener('close', () => {
      for (const { reject } of this.pending.values()) reject(new Error('CDP connection closed'));
      this.pending.clear();
    });
  }

  dispatch(message) {
    if (message.id) {
      const entry = this.pending.get(message.id);
      if (!entry) return;
      this.pending.delete(message.id);
      if (message.error) entry.reject(new Error(`${entry.method}: ${message.error.message}`));
      else entry.resolve(message.result);
    } else {
      for (const fn of this.listeners.get(message.method) || []) fn(message.params, message.sessionId);
    }
  }

  send(method, params = {}, sessionId) {
    const id = ++this.nextId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.socket.send(JSON.stringify({ id, method, params, sessionId }));
    });
  }

  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, new Set());
    this.listeners.get(method).add(fn);
  }

  close() { try { this.socket.close(); } catch { /* already closed */ } }
}

// Every live browser is killed however this process ends, including Ctrl-C and uncaught errors.
const liveBrowsers = new Set();
let exitHooksInstalled = false;
function installExitHooks() {
  if (exitHooksInstalled) return;
  exitHooksInstalled = true;
  process.on('exit', () => { for (const cleanup of liveBrowsers) cleanup(); });
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(130));
}

export async function launchBrowser() {
  if (!fs.existsSync(CHROME)) throw new Error(`找不到无头浏览器: ${CHROME}（可用 COUCHSWIPE_CHROME 指定）`);
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'couchswipe-shoot-'));
  // A headless shell is always headless; the flag is what makes a full Chrome (CI runners ship one) run without a window.
  const child = spawn('nice', ['-n', '10', CHROME, '--headless',
    '--remote-debugging-port=0', `--user-data-dir=${profile}`,
    // A full Chrome otherwise opens the login keychain for its cookie key and puts a password dialog on the user's screen.
    '--use-mock-keychain', '--password-store=basic',
    '--no-first-run', '--no-default-browser-check', '--hide-scrollbars', '--mute-audio',
    '--force-color-profile=srgb', '--disable-gpu', '--font-render-hinting=none', '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows', '--disable-features=Translate',
    'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], detached: true });

  let closed = false;
  const cleanup = () => {
    if (closed) return;
    closed = true;
    liveBrowsers.delete(cleanup);
    try { process.kill(-child.pid, 'SIGKILL'); } catch { /* already gone */ }
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch { /* best effort */ }
  };
  installExitHooks();
  liveBrowsers.add(cleanup);

  try {
    const endpoint = await new Promise((resolve, reject) => {
      let text = '';
      const timer = setTimeout(() => reject(new Error('无头浏览器启动超时')), 15000);
      child.stderr.on('data', (chunk) => {
        text += chunk;
        const match = /DevTools listening on (ws:\/\/\S+)/.exec(text);
        if (match) { clearTimeout(timer); resolve(match[1]); }
      });
      child.once('exit', () => reject(new Error(`无头浏览器提前退出: ${text.slice(-300)}`)));
    });
    const cdp = new Cdp(endpoint);
    await cdp.ready;
    const version = await cdp.send('Browser.getVersion');
    return { cdp, version: version.product, close: () => { cdp.close(); cleanup(); } };
  } catch (err) {
    cleanup();
    throw err;
  }
}

// ── one phone-sized page ──

const TOKEN_KEY = 'douyin_remote_token';

function seedScript({ token, theme, glass, seeds }) {
  const entries = { couchswipe_theme: theme, couchswipe_glass: String(glass), couchswipe_intro_seen: '1', ...seeds };
  if (token) entries[TOKEN_KEY] = token;
  // A seeded Math.random keeps anything the page randomises identical between runs.
  const seededRandom = 'let s = 0x2545F491; Math.random = () => { s = (s + 0x6D2B79F5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };';
  return `${seededRandom} (() => { try { const e = ${JSON.stringify(entries)}; for (const k in e) if (localStorage.getItem(k) === null) localStorage.setItem(k, e[k]); } catch {} })();`;
}

export class Phone {
  constructor(browser, session, options) {
    this.cdp = browser.cdp;
    this.sessionId = session.sessionId;
    this.targetId = session.targetId;
    this.contextId = session.contextId;
    this.options = options;
    this.touchId = 0;
    this.shots = [];
  }

  static async open(browser, options) {
    const { cdp } = browser;
    const { browserContextId } = await cdp.send('Target.createBrowserContext', { disposeOnDetach: true });
    const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank', browserContextId });
    const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    const phone = new Phone(browser, { sessionId, targetId, contextId: browserContextId }, options);
    await phone.configure();
    return phone;
  }

  send(method, params) { return this.cdp.send(method, params, this.sessionId); }

  async configure() {
    const { theme, glass, reducedMotion, token, seeds = {} } = this.options;
    const version = (await this.cdp.send('Browser.getVersion')).product.replace(/^.*\//, '');
    const userAgent = `Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${version} Mobile Safari/537.36`;
    await this.send('Page.enable');
    await this.send('Runtime.enable');
    await this.send('Emulation.setDeviceMetricsOverride', { ...PIXEL_9, mobile: true, screenOrientation: { type: 'portraitPrimary', angle: 0 } });
    await this.send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
    await this.send('Emulation.setUserAgentOverride', { userAgent, platform: 'Linux armv81', userAgentMetadata: undefined });
    await this.send('Emulation.setEmulatedMedia', {
      features: [
        { name: 'prefers-color-scheme', value: theme },
        { name: 'prefers-reduced-motion', value: reducedMotion ? 'reduce' : 'no-preference' },
      ],
    });
    await this.send('Page.addScriptToEvaluateOnNewDocument', { source: seedScript({ token, theme, glass, seeds }) });
    this.consoleErrors = [];
    this.cdp.on('Runtime.exceptionThrown', (params, sid) => {
      if (sid === this.sessionId) this.consoleErrors.push(params.exceptionDetails?.exception?.description || params.exceptionDetails?.text);
    });
  }

  async goto(url, { ready = true } = {}) {
    await this.send('Page.navigate', { url });
    await this.evalAsync('new Promise((r) => document.readyState === "complete" ? r() : addEventListener("load", r, { once: true }))');
    if (ready) await this.waitReady();
  }

  // The status line is the page's own sign that the first poll finished, whatever the answer was.
  async waitReady(timeout = 8000) {
    const deadline = Date.now() + timeout;
    while (Date.now() < deadline) {
      const text = await this.eval('(document.getElementById("conn") || {}).textContent');
      if (text && text !== '连接中') break;
      await sleep(60);
    }
    await this.settle();
  }

  async eval(expression) {
    const { result, exceptionDetails } = await this.send('Runtime.evaluate', { expression, returnByValue: true });
    if (exceptionDetails) throw new Error(`eval: ${exceptionDetails.exception?.description || exceptionDetails.text}`);
    return result.value;
  }

  async evalAsync(expression) {
    const { result, exceptionDetails } = await this.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (exceptionDetails) throw new Error(`eval: ${exceptionDetails.exception?.description || exceptionDetails.text}`);
    return result.value;
  }

  // Two animation frames plus decoded images and fonts: what "the screen has stopped changing" means for a still.
  async settle(imageTimeout = 2500) {
    await this.evalAsync(`(async () => {
      await document.fonts.ready;
      const end = performance.now() + ${imageTimeout};
      const busy = () => [...document.images].some((img) => !img.complete)
        || document.getAnimations().some((a) => a.playState === 'running' && Number.isFinite(a.effect?.getComputedTiming().endTime));
      while (busy() && performance.now() < end) await new Promise((r) => setTimeout(r, 30));
      await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    })()`);
  }

  async center(selector) {
    const box = await this.eval(`(() => {
      const el = document.querySelector(${JSON.stringify(selector)});
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return { x: r.left + r.width / 2, y: r.top + r.height / 2, w: r.width, h: r.height };
    })()`);
    if (!box || box.w === 0 || box.h === 0) throw new Error(`找不到可点击的元素: ${selector}`);
    return [box.x, box.y];
  }

  async resolvePoint(target) {
    return typeof target === 'string' ? this.center(target) : target;
  }

  // ── touch ──

  touch(type, point, timestamp) {
    const touchPoints = type === 'touchEnd' || type === 'touchCancel' ? [] : [{ x: point[0], y: point[1], id: this.touchId }];
    return this.send('Input.dispatchTouchEvent', { type, touchPoints, timestamp });
  }

  async touchDown(target) {
    this.touchId += 1;
    this.finger = await this.resolvePoint(target);
    this.fingerTime = Date.now() / 1000;
    await this.touch('touchStart', this.finger, this.fingerTime);
  }

  // Event timestamps advance by the nominal interval, so velocity-driven code sees the same gesture on every run.
  async touchMove(target, ms = 16) {
    this.finger = await this.resolvePoint(target);
    this.fingerTime += ms / 1000;
    await this.touch('touchMove', this.finger, this.fingerTime);
  }

  async touchUp(ms = 8) {
    this.fingerTime += ms / 1000;
    await this.touch('touchEnd', this.finger, this.fingerTime);
    this.finger = null;
  }

  async tap(target) {
    // Long enough for press-feedback transitions to finish, so frame capture never races them.
    await this.touchDown(target);
    await sleep(TAP_HOLD_MS);
    await this.touchUp(TAP_HOLD_MS);
  }

  // Down and up are queued back to back, so however slow the machine is no gesture timer of the page can fire between them.
  // `ago` backdates a tap the page only gets to see now.
  async quickTap(target, { ms = 50, ago = 0 } = {}) {
    const point = await this.resolvePoint(target), down = (Date.now() - ago) / 1000;
    this.touchId += 1;
    await Promise.all([this.touch('touchStart', point, down), this.touch('touchEnd', point, down + ms / 1000)]);
  }

  async touchCancel() {
    await this.touch('touchCancel', this.finger, this.fingerTime);
    this.finger = null;
  }

  // Touches leave on the gesture's own clock and are answered later: waiting for each answer makes a short swipe last long enough on a
  // busy machine for the page to read it as a hold.
  async swipe(from, to, { ms = 240, steps = Math.max(4, Math.round(ms / 16)), release = true } = {}) {
    const [start, end] = [await this.resolvePoint(from), await this.resolvePoint(to)];
    const began = performance.now(), touches = [this.touchDown(start)];
    for (let i = 1; i <= steps; i++) {
      const k = i / steps;
      touches.push(this.touchMove([start[0] + (end[0] - start[0]) * k, start[1] + (end[1] - start[1]) * k], ms / steps));
      await sleep(began + ms * k - performance.now());
    }
    if (release) touches.push(this.touchUp());
    await Promise.all(touches);
  }

  async hold(target, ms = 600, { release = true } = {}) {
    await this.touchDown(target);
    await sleep(ms);
    this.fingerTime += ms / 1000;
    if (release) await this.touchUp();
  }

  // ── pictures ──

  async screenshot(file, { selector, scale = 1 } = {}) {
    await this.settle();
    const params = { format: 'png', fromSurface: true, captureBeyondViewport: false };
    if (selector) {
      const box = await this.eval(`(() => { const r = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect(); return { x: r.left, y: r.top, width: r.width, height: r.height }; })()`);
      params.clip = { ...box, scale };
    } else if (scale !== 1) {
      params.clip = { x: 0, y: 0, width: PIXEL_9.width, height: PIXEL_9.height, scale };
    }
    const { data } = await this.send('Page.captureScreenshot', params);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, Buffer.from(data, 'base64'));
    this.shots.push(file);
    return file;
  }

  // ── animation frames ──
  // Runs `action`, freezes every CSS/Web animation at the instant the interaction lands, then seeks each to the
  // requested progress. A paused animation renders purely from its currentTime, so a frame does not depend on timing.
  // The freeze happens in-page right after the trigger event's handlers ran (not when the CDP call returns), so the
  // set of animations is the same on every run. trigger: 'click' for taps, 'pointerup' for swipes, 'poll' when the
  // action is scripted (waits for the first new unfinished animation).

  async frames(action, { at = [0, 25, 50, 75, 100], name, dir, trigger = 'click', startTimeout = 800 }) {
    await this.evalAsync(`(() => {
      const hold = () => {
        const all = document.getAnimations().filter((a) => a.effect && a.timeline === document.timeline);
        all.forEach((a) => a.pause());
        window.__frameHold = all;
        return all.filter((a) => Number.isFinite(a.effect.getComputedTiming().endTime)).length;
      };
      window.__frozen = new Promise((resolve) => {
        const known = new Set(document.getAnimations());
        const timeout = setTimeout(() => resolve(hold()), ${startTimeout});
        if (${JSON.stringify(trigger)} === 'poll') {
          const tick = () => {
            const fresh = document.getAnimations().some((a) => !known.has(a) && a.playState === 'running' && Number.isFinite(a.effect.getComputedTiming().endTime));
            if (fresh) { clearTimeout(timeout); resolve(hold()); } else requestAnimationFrame(tick);
          };
          requestAnimationFrame(tick);
        } else {
          window.addEventListener(${JSON.stringify(trigger)}, () => setTimeout(() => { clearTimeout(timeout); resolve(hold()); }, 0), { once: true, capture: true });
        }
      });
      window.__seekFrames = (p) => {
        for (const a of window.__frameHold) {
          const t = a.effect.getComputedTiming();
          const span = Number.isFinite(t.activeDuration) ? t.activeDuration : 0;
          a.currentTime = (t.delay || 0) + span * p;
        }
      };
    })()`);
    await action();
    const count = await this.evalAsync('window.__frozen');
    // The glass refraction maps are SVG filter images decoded lazily; a dry pass over every frame lets them settle.
    for (const percent of [...at, ...at]) {
      await this.eval(`window.__seekFrames(${percent / 100})`);
      await sleep(FRAME_SETTLE_MS);
    }
    const files = [];
    for (const percent of at) {
      await this.eval(`window.__seekFrames(${percent / 100})`);
      await sleep(FRAME_SETTLE_MS);
      files.push(await this.screenshot(path.join(dir, `${name}-${String(percent).padStart(3, '0')}.png`)));
    }
    await this.eval('(() => { for (const a of window.__frameHold || []) { if (Number.isFinite(a.effect?.getComputedTiming().endTime)) { try { a.finish(); } catch { a.cancel(); } } else a.play(); } window.__frameHold = null; })()');
    await this.settle();
    return { animations: count, files };
  }

  // Fixed-rate burst for eyeballing a whole motion; real time, so the achieved rate is returned with the files.
  async burst({ name, dir, fps = 20, ms = 600, scale = 0.5 }) {
    const interval = 1000 / fps;
    const files = [];
    const begin = performance.now();
    for (let frame = 0; performance.now() - begin < ms; frame++) {
      const due = begin + frame * interval;
      const delay = due - performance.now();
      if (delay > 0) await sleep(delay);
      const { data } = await this.send('Page.captureScreenshot', {
        format: 'png', fromSurface: true, clip: { x: 0, y: 0, width: PIXEL_9.width, height: PIXEL_9.height, scale },
      });
      const file = path.join(dir, `${name}-${String(frame).padStart(3, '0')}.png`);
      fs.mkdirSync(dir, { recursive: true });
      fs.writeFileSync(file, Buffer.from(data, 'base64'));
      files.push({ file, atMs: Math.round(performance.now() - begin) });
    }
    return files;
  }

  async close() {
    try { await this.cdp.send('Target.disposeBrowserContext', { browserContextId: this.contextId }); } catch { /* browser closing */ }
  }
}

// ── pixel diff, zero dependencies: both PNGs are decoded and compared by a canvas inside the browser ──

export async function diffImages(browser, fileA, fileB, outFile) {
  const { cdp } = browser;
  const { browserContextId } = await cdp.send('Target.createBrowserContext', { disposeOnDetach: true });
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank', browserContextId });
  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
  try {
    const toUrl = (file) => `data:image/png;base64,${fs.readFileSync(file).toString('base64')}`;
    const expression = `(async () => {
      const load = (src) => new Promise((resolve, reject) => { const i = new Image(); i.onload = () => resolve(i); i.onerror = reject; i.src = src; });
      const [a, b] = await Promise.all([load(${JSON.stringify(toUrl(fileA))}), load(${JSON.stringify(toUrl(fileB))})]);
      if (a.width !== b.width || a.height !== b.height) return { sizeMismatch: [a.width, a.height, b.width, b.height] };
      const read = (img) => { const c = document.createElement('canvas'); c.width = img.width; c.height = img.height; const x = c.getContext('2d'); x.drawImage(img, 0, 0); return x.getImageData(0, 0, img.width, img.height); };
      const [da, db] = [read(a), read(b)];
      const out = new ImageData(a.width, a.height);
      let different = 0, max = 0, x0 = a.width, y0 = a.height, x1 = -1, y1 = -1;
      for (let i = 0; i < da.data.length; i += 4) {
        const d = Math.max(Math.abs(da.data[i] - db.data[i]), Math.abs(da.data[i + 1] - db.data[i + 1]), Math.abs(da.data[i + 2] - db.data[i + 2]), Math.abs(da.data[i + 3] - db.data[i + 3]));
        if (d > 0) { different++; if (d > max) max = d; const px = (i / 4) % a.width, py = Math.floor(i / 4 / a.width); if (px < x0) x0 = px; if (px > x1) x1 = px; if (py < y0) y0 = py; if (py > y1) y1 = py; }
        const shade = d === 0 ? 255 - Math.round((da.data[i] + da.data[i + 1] + da.data[i + 2]) / 3 * 0.25) : 0;
        out.data[i] = d === 0 ? shade : 255; out.data[i + 1] = d === 0 ? shade : 40; out.data[i + 2] = d === 0 ? shade : 40; out.data[i + 3] = 255;
      }
      let image = null;
      if (${outFile ? 'true' : 'false'} && different) { const c = document.createElement('canvas'); c.width = a.width; c.height = a.height; c.getContext('2d').putImageData(out, 0, 0); image = c.toDataURL('image/png').split(',')[1]; }
      return { width: a.width, height: a.height, differentPixels: different, maxChannelDelta: max, bounds: different ? { x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1 } : null, image };
    })()`;
    const { result, exceptionDetails } = await cdp.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, sessionId);
    if (exceptionDetails) throw new Error(`diff: ${exceptionDetails.exception?.description || exceptionDetails.text}`);
    const report = result.value;
    if (report.image && outFile) {
      fs.mkdirSync(path.dirname(outFile), { recursive: true });
      fs.writeFileSync(outFile, Buffer.from(report.image, 'base64'));
    }
    delete report.image;
    return report;
  } finally {
    await cdp.send('Target.disposeBrowserContext', { browserContextId }).catch(() => {});
  }
}

// ── contact sheet: tiles with captions, composed on a canvas ──

export async function contactSheet(browser, entries, outFile, { columns = 6, tileWidth = 300, background = '#111', caption: captionColor = '#d8d8d8' } = {}) {
  const { cdp } = browser;
  const { browserContextId } = await cdp.send('Target.createBrowserContext', { disposeOnDetach: true });
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank', browserContextId });
  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
  try {
    const items = entries.map(({ file, label }) => ({ label, src: `data:image/png;base64,${fs.readFileSync(file).toString('base64')}` }));
    const expression = `(async () => {
      const items = ${JSON.stringify(items)};
      const load = (src) => new Promise((resolve, reject) => { const i = new Image(); i.onload = () => resolve(i); i.onerror = reject; i.src = src; });
      const images = await Promise.all(items.map((item) => load(item.src)));
      const tileW = ${tileWidth}, gap = 16, caption = 30, columns = ${columns};
      const tileH = Math.round(tileW * images[0].height / images[0].width);
      const rows = Math.ceil(items.length / columns);
      const canvas = document.createElement('canvas');
      canvas.width = gap + columns * (tileW + gap);
      canvas.height = gap + rows * (tileH + caption + gap);
      const g = canvas.getContext('2d');
      g.fillStyle = ${JSON.stringify(background)};
      g.fillRect(0, 0, canvas.width, canvas.height);
      g.font = '15px -apple-system, "PingFang SC", sans-serif';
      g.textBaseline = 'middle';
      images.forEach((img, i) => {
        const x = gap + (i % columns) * (tileW + gap), y = gap + Math.floor(i / columns) * (tileH + caption + gap);
        g.drawImage(img, x, y, tileW, tileH);
        g.fillStyle = ${JSON.stringify(captionColor)};
        g.fillText(items[i].label, x + 2, y + tileH + caption / 2);
      });
      return canvas.toDataURL('image/png').split(',')[1];
    })()`;
    const { result, exceptionDetails } = await cdp.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, sessionId);
    if (exceptionDetails) throw new Error(`sheet: ${exceptionDetails.exception?.description || exceptionDetails.text}`);
    fs.mkdirSync(path.dirname(outFile), { recursive: true });
    fs.writeFileSync(outFile, Buffer.from(result.value, 'base64'));
    return outFile;
  } finally {
    await cdp.send('Target.disposeBrowserContext', { browserContextId }).catch(() => {});
  }
}

// ── steps ──
// A step is an object such as { tap: [200, 400] } or the text form "tap 200 400". Selectors start with # . [ or a tag name.

const num = (value) => Number(value);

export function parseStepText(text) {
  const parts = text.trim().split(/\s+/);
  const [op, ...args] = parts;
  const rest = text.trim().slice(op.length).trim();
  switch (op) {
    case 'tap': return { tap: args.length === 2 && args.every((v) => /^-?[\d.]+$/.test(v)) ? args.map(num) : rest };
    case 'press': return { press: rest };
    case 'swipe': return { swipe: { from: [num(args[0]), num(args[1])], to: [num(args[2]), num(args[3])], ms: args[4] ? num(args[4]) : undefined } };
    case 'swipe-hold': return { swipe: { from: [num(args[0]), num(args[1])], to: [num(args[2]), num(args[3])], ms: args[4] ? num(args[4]) : undefined, release: false } };
    case 'move': return { move: { to: [num(args[0]), num(args[1])] } };
    case 'release': return { release: true };
    case 'hold': return { hold: { at: args.length >= 2 && /^-?[\d.]+$/.test(args[0]) ? [num(args[0]), num(args[1])] : args[0], ms: num(args.at(-1)) || 600 } };
    case 'hold-down': return { hold: { at: args.length >= 2 ? [num(args[0]), num(args[1])] : args[0], ms: 200, release: false } };
    case 'wait': return { wait: /^[\d.]+$/.test(rest) ? num(rest) : { for: /^[#.[]/.test(rest) ? `!!document.querySelector(${JSON.stringify(rest)})` : rest } };
    case 'shot': return { shot: rest };
    case 'scene': return { scene: rest };
    case 'set': return { set: JSON.parse(rest) };
    case 'reload': return { reload: true };
    case 'eval': return { eval: rest };
    case 'frames': return { frames: { name: args[0], do: parseStepText(args.slice(1).join(' ')) } };
    case 'burst': return { burst: { name: args[0], fps: num(args[1]) || 20, ms: num(args[2]) || 600 } };
    default: throw new Error(`未知步骤: ${text}`);
  }
}

export function normalizeSteps(steps) {
  return steps.map((step) => (typeof step === 'string' ? parseStepText(step) : step));
}

export class Runner {
  // `baseline` is the mock state a reload returns to, so each state in a run starts from the same Mac.
  constructor({ browser, phone, mock, outDir, baseline = { scene: 'default' } }) {
    Object.assign(this, { browser, phone, mock, outDir, baseline });
    this.log = [];
    this.notes = [];
  }

  async control(route, body) {
    const res = await fetch(`${this.mock.origin}/__mock/${route}`, { method: 'POST', body: JSON.stringify(body) });
    if (!res.ok) throw new Error(`mock ${route}: ${await res.text()}`);
  }

  async run(rawSteps) {
    for (const step of normalizeSteps(rawSteps)) await this.step(step);
  }

  async step(step) {
    const { phone } = this;
    const [op] = Object.keys(step);
    const value = step[op];
    switch (op) {
      case 'tap': return phone.tap(value);
      case 'press': return phone.tap(value);
      case 'swipe': return phone.swipe(value.from, value.to, { ms: value.ms, steps: value.steps, release: value.release });
      case 'move': return phone.touchMove(value.to, value.ms);
      case 'release': return phone.touchUp();
      case 'hold': return phone.hold(value.at, value.ms, { release: value.release });
      case 'wait':
        if (typeof value === 'number') return sleep(value);
        return phone.evalAsync(`(async () => { const end = performance.now() + ${value.timeout ?? 6000}; while (!(${value.for})) { if (performance.now() > end) throw new Error('wait timed out: ' + ${JSON.stringify(value.for)}); await new Promise((r) => setTimeout(r, 40)); } return true; })()`);
      case 'shot': {
        const name = typeof value === 'string' ? value : value.name;
        const file = await phone.screenshot(path.join(this.outDir, `${name}.png`), typeof value === 'object' ? value : {});
        this.log.push(file);
        return file;
      }
      case 'scene': return this.control('scene', { scene: value });
      case 'set': return this.control('set', value);
      case 'eval': return phone.evalAsync(`(async () => { ${value} })()`);
      case 'reload':
        await this.control('scene', { scene: this.baseline.scene });
        await this.control('set', { video: this.baseline.video ?? 0 });
        return phone.goto(this.url);
      case 'frames': {
        const inner = normalizeSteps([value.do])[0];
        const trigger = value.trigger || (['tap', 'press'].includes(Object.keys(inner)[0]) ? 'click' : ['swipe', 'hold'].includes(Object.keys(inner)[0]) ? 'pointerup' : 'poll');
        const result = await phone.frames(() => this.step(inner), { ...value, trigger, dir: this.outDir });
        this.log.push(...result.files);
        this.notes.push(`${value.name}: 冻结 ${result.animations} 个有限动画`);
        return result;
      }
      case 'burst': {
        const files = await phone.burst({ ...value, dir: this.outDir });
        this.log.push(...files.map((entry) => entry.file));
        return files;
      }
      default: throw new Error(`未知步骤: ${JSON.stringify(step)}`);
    }
  }
}

// ── session: browser + mock + phone in one call, always closed afterwards ──

export async function withSession(options, work) {
  const { theme = 'dark', glass = 50, reducedMotion = false, scene = 'default', mockUrl, token = DEFAULT_TOKEN, out = 'shots', video, seeds, latency = 0 } = options;
  const ownMock = !mockUrl;
  const mock = ownMock ? await startMockMac({ port: 0, scene, token, latency }) : { origin: mockUrl.replace(/\/$/, ''), token };
  const browser = await launchBrowser();
  try {
    if (!ownMock) await fetch(`${mock.origin}/__mock/scene`, { method: 'POST', body: JSON.stringify({ scene }) });
    if (video !== undefined) await fetch(`${mock.origin}/__mock/set`, { method: 'POST', body: JSON.stringify({ video }) });
    return await work({ browser, mock, theme, glass, reducedMotion, token, out, seeds });
  } finally {
    browser.close();
    if (ownMock) await mock.close();
  }
}

export async function openPhone(context, { path: pagePath = '/', signedIn = true } = {}) {
  const { browser, mock, theme, glass, reducedMotion, token, seeds } = context;
  const phone = await Phone.open(browser, { theme, glass, reducedMotion, token: signedIn ? token : '', seeds });
  phone.url = `${mock.origin}${pagePath}`;
  await phone.goto(phone.url);
  return phone;
}

// ── CLI ──

function parseCli(argv) {
  const options = { steps: [] };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--reduced-motion') options.reducedMotion = true;
    else if (arg === '--no-token') options.noToken = true;
    else if (arg.startsWith('--')) {
      const key = arg.slice(2);
      const value = argv[++i];
      if (key === 'step') options.steps.push(value);
      else options[key] = value;
    } else positional.push(arg);
  }
  return { options, positional };
}

const USAGE = `用法:
  shoot.mjs [选项] [shot名]            截一张主屏（默认名 home）
  shoot.mjs diff a.png b.png [--out diff.png]
选项:
  --theme dark|light   --glass 15..95   --reduced-motion   --scene <场景>   --out <目录>
  --mock <地址或端口>  使用已在运行的 mock（默认进程内自起，随机空闲端口）
  --step "tap 200 400"  可重复；  --do "tap 200 400; wait 300; shot a"   --steps steps.mjs
  --video <n>          mock 当前视频序号（0 无合集，1 有合集）   --path /?t=...  自定义入口   --no-token  不预置配对`;

async function main() {
  const { options, positional } = parseCli(process.argv.slice(2));
  if (options.help !== undefined || positional[0] === 'help') { console.log(USAGE); return; }

  if (positional[0] === 'diff') {
    const browser = await launchBrowser();
    try {
      const report = await diffImages(browser, positional[1], positional[2], options.out);
      console.log(JSON.stringify(report));
      process.exitCode = report.sizeMismatch || report.differentPixels ? 1 : 0;
    } finally { browser.close(); }
    return;
  }

  let steps = [...options.steps];
  if (options.do) steps.push(...options.do.split(';').map((s) => s.trim()).filter(Boolean));
  if (options['steps-file'] || options.stepsFile) {
    const module = await import(pathToFileURL(path.resolve(options['steps-file'] || options.stepsFile)).href);
    steps.push(...(module.default || module.steps));
  }
  const out = path.resolve(options.out || 'shots');
  const mockUrl = options.mock ? (/^\d+$/.test(options.mock) ? `http://127.0.0.1:${options.mock}` : options.mock) : undefined;
  await withSession({
    theme: options.theme || 'dark', glass: Number(options.glass || 50), reducedMotion: options.reducedMotion,
    scene: options.scene || 'default', mockUrl, out, video: options.video === undefined ? undefined : Number(options.video),
    latency: Number(options.latency || 0),
  }, async (context) => {
    const phone = await openPhone(context, { path: options.path || '/', signedIn: !options.noToken });
    const runner = new Runner({ browser: context.browser, phone, mock: context.mock, outDir: out, baseline: { scene: options.scene || 'default', video: options.video === undefined ? 0 : Number(options.video) } });
    runner.url = phone.url;
    if (!steps.length) steps.push({ shot: positional[0] || 'home' });
    await runner.run(steps);
    for (const file of runner.log) console.log(file);
    for (const note of runner.notes) console.log(note);
    if (phone.consoleErrors.length) console.error(`页面脚本错误 ${phone.consoleErrors.length} 条:\n${phone.consoleErrors.join('\n')}`);
    await phone.close();
  });
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => { console.error(err.message); process.exit(1); });
}
