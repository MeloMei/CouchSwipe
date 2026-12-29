// One phone page wired to its own stand-in Mac, driven and judged from the outside only: controls are found by the role and name a
// screen reader gets, text counts when it is really painted, and the Mac's log says what was sent. No page ids, classes or function names.
import assert from 'node:assert/strict';
import { startMockMac } from './mock_mac.mjs';
import { openPhone } from './shoot.mjs';

const WAIT_MS = 10000, POLL_MS = 25;
// Longer than any window the page waits out before it decides what a touch meant (double tap, long press).
const DECISION_MS = 450;
// The drawers fetch further pages on their own as the list nears its end, so how many go out depends on the scroll, not on the flow.
const PAGING = new Set(['comments_more', 'series_more']);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const squeeze = (text) => text.replace(/\s/g, '');
const matches = (wanted, value) => (wanted instanceof RegExp ? wanted.test(value) : wanted === value);

// Runs in the page: every piece of text that is on screen, at least half inside whatever clips it.
function paintedText() {
  const seen = [], range = document.createRange(), walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  const overlap = (a, b) => ({ left: Math.max(a.left, b.left), top: Math.max(a.top, b.top), right: Math.min(a.right, b.right), bottom: Math.min(a.bottom, b.bottom) });
  const area = (box) => Math.max(0, box.right - box.left) * Math.max(0, box.bottom - box.top);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const text = node.data.replace(/\s/g, '');
    if (!text || !node.parentElement.checkVisibility({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true })) continue;
    range.selectNodeContents(node);
    const box = range.getBoundingClientRect();
    let shown = overlap(box, { left: 0, top: 0, right: innerWidth, bottom: innerHeight });
    for (let el = node.parentElement; el; el = el.parentElement) if (getComputedStyle(el).overflow !== 'visible') shown = overlap(shown, el.getBoundingClientRect());
    if (area(shown) > 0 && area(shown) >= area(box) / 2) seen.push(text);
  }
  return seen.join('');
}

// Runs on an element: where it is, and whether a finger put on its middle would land on it.
function touchTarget() {
  const box = this.getBoundingClientRect(), x = box.left + box.width / 2, y = box.top + box.height / 2;
  return { x, y, left: box.left, top: box.top, width: box.width, height: box.height, reachable: this.contains(document.elementFromPoint(x, y)) };
}

export class Remote {
  static async open(browser, { scene = 'default', video, signedIn = true, path, theme = 'dark' } = {}) {
    const remote = new Remote();
    remote.commands = [];
    remote.pages = [];
    remote.checked = 0;
    remote.mock = await startMockMac({ scene, onCommand: (command) => (PAGING.has(command.action) ? remote.pages : remote.commands).push(command) });
    try {
      if (video !== undefined) await remote.setMac({ video });
      remote.phone = await openPhone({ browser, mock: remote.mock, theme, glass: 50, reducedMotion: false, token: remote.mock.token }, { signedIn, path });
      await remote.phone.send('Emulation.setFocusEmulationEnabled', { enabled: true });
    } catch (err) { await remote.close(); throw err; }
    return remote;
  }

  async close() {
    await this.phone?.close();
    await this.mock.close();
  }

  // ── the Mac ──

  async control(route, body) {
    const res = await fetch(`${this.mock.origin}/__mock/${route}`, body && { method: 'POST', body: JSON.stringify(body) });
    assert.ok(res.ok, `mock ${route}`);
    return res.json();
  }
  setMac(state) { return this.control('set', state); }
  setScene(scene) { return this.control('scene', { scene }); }
  mac() { return this.control('state'); }

  // ── waiting ──

  get exceptions() { return this.phone.consoleErrors; }

  async until(what, probe, patience = WAIT_MS) {
    const deadline = Date.now() + patience;
    let value = await probe();
    while (!value) {
      if (this.exceptions.length) throw new Error(`页面报错，没等到：${what}`);
      if (Date.now() > deadline) throw new Error(`没等到：${what}\n已收到的请求: ${JSON.stringify(this.commands)}\n屏幕上的字: ${await this.text()}`);
      await sleep(POLL_MS);
      value = await probe();
    }
    return value;
  }

  // Everything the last touch could still set off has been sent once this returns: page timers fire in order, and so do its requests.
  async quiet() {
    await this.phone.evalAsync(`new Promise((done) => setTimeout(done, ${DECISION_MS})).then(() => fetch('/__mock/state')).then(() => true)`);
  }

  // The commands since the last check, exactly these, in this order. A RegExp stands for a string that only has to match.
  async sent(...expected) {
    if (expected.length) await this.until(`请求 ${JSON.stringify(expected)}`, () => this.commands.length >= this.checked + expected.length);
    else await this.quiet();
    const actual = this.commands.slice(this.checked);
    this.checked = this.commands.length;
    const agreed = expected.map((wanted, i) => Object.fromEntries(Object.entries(wanted).map(([key, value]) => (
      [key, value instanceof RegExp && value.test(actual[i][key]) ? actual[i][key] : value]))));
    assert.deepEqual(actual, agreed);
  }

  // ── the screen ──

  text() { return this.phone.eval(`(${paintedText})()`); }
  sees(text) { return this.until(`屏幕上出现「${text}」`, async () => { const shown = await this.text(); return text instanceof RegExp ? text.test(shown) : shown.includes(squeeze(text)); }); }
  losesSight(text) { return this.until(`屏幕上不再有「${text}」`, async () => !(await this.text()).includes(squeeze(text))); }

  async controls(role, name) {
    const { root } = await this.phone.send('DOM.getDocument', { depth: 0 });
    const { nodes } = await this.phone.send('Accessibility.queryAXTree', { backendNodeId: root.backendNodeId, role });
    return nodes.filter((node) => !node.ignored && matches(name, node.name?.value ?? ''));
  }

  async locate(role, name) {
    const [node] = await this.controls(role, name);
    if (!node) return null;
    const { object } = await this.phone.send('DOM.resolveNode', { backendNodeId: node.backendDOMNodeId });
    const { result } = await this.phone.send('Runtime.callFunctionOn', { objectId: object.objectId, functionDeclaration: String(touchTarget), returnByValue: true });
    const facts = Object.fromEntries((node.properties ?? []).map((property) => [property.name, property.value.value]));
    return { ...result.value, ...facts, name: node.name.value, value: node.value?.value };
  }

  // The control, once a finger can reach it and it has stopped moving.
  async ready(role, name) {
    let last = null;
    return this.until(`能点到 ${role}「${name}」`, async () => {
      const now = await this.locate(role, name).catch(() => null); // a control that is being replaced can vanish between two reads
      const still = now?.reachable && !now.disabled && last && Math.hypot(now.x - last.x, now.y - last.y) < 0.5;
      last = now;
      return still ? now : null;
    });
  }
  gone(role, name) { return this.until(`${role}「${name}」消失`, async () => !(await this.controls(role, name)).length); }

  // Nothing lies over the remote: no layer is left, and both the pad and the dock answer a finger.
  async isHome() {
    await this.gone('dialog', /./);
    await this.ready('button', '更多');
    await this.ready('main', '触控板');
  }

  // ── fingers ──

  async tap(role, name) {
    const target = await this.ready(role, name);
    await this.phone.quickTap([target.x, target.y]);
    return target;
  }
  tapAt(point, options) { return this.phone.quickTap(point, options); }

  // A point on the pad, as shares of its width and height.
  async pad(across, down) {
    const { left, top, width, height } = await this.ready('main', '触控板');
    return [left + width * across, top + height * down];
  }
  async swipePad(from, to, options) { await this.phone.swipe(await this.pad(...from), await this.pad(...to), options); }

  // A drag that comes to rest before the finger lifts, so nothing is flung.
  async drag(from, to) {
    await this.phone.swipe(from, to, { release: false });
    await this.phone.touchMove(to, 150);
    await this.phone.touchUp();
  }

  async type(role, name, text) {
    await this.tap(role, name);
    await this.until(`「${name}」获得焦点`, async () => (await this.locate(role, name))?.focused);
    await this.phone.eval('document.activeElement.select()');
    await this.phone.send('Input.insertText', { text });
  }

  // The browser's own back, which is what the phone's back gesture does in a browser tab.
  goBack() { return this.phone.eval('history.back()'); }
  reload() { return this.phone.goto(this.phone.url); }
}
