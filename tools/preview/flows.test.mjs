// The phone UI's main flows, by touch, against the stand-in Mac: `node --test tools/preview/flows.test.mjs`.
// Every flow gets its own page and Mac, and fails on any uncaught page error or any request it did not announce.
import { after, before, describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { launchBrowser } from './shoot.mjs';
import { Remote } from './remote.mjs';

const PARALLEL_FLOWS = 4;
const WITH_SERIES = { video: 1 }; // a video that has comments with photos and belongs to a collection, on episode 3 of 24
const FIRST_COMMENT = '看到最后那场海边的戏', LAST_COMMENT = '导演的长镜头用得太克制';
const SERIES_TITLE = '电影解说｜每天一部高分好片';
const timer = (minutes, quitDouyin) => ({ sleep: { mode: 'timer', minutes, quitDouyin } });

let browser;

function flow(name, options, steps) {
  it(name, async () => {
    const remote = await Remote.open(browser, options);
    try {
      await steps(remote);
      await remote.sent(); // nothing beyond what the flow announced
    } catch (err) {
      if (remote.exceptions.length) throw new Error(`页面报错:\n${remote.exceptions.join('\n')}`, { cause: err });
      throw err;
    } finally { await remote.close(); }
    assert.deepEqual(remote.exceptions, [], '页面有未捕获异常');
  });
}

async function openComments(remote) {
  await remote.tap('button', '评论');
  await remote.sent({ action: 'comments_open' });
  await remote.sees(FIRST_COMMENT);
  return remote.ready('dialog', /^评论/);
}
async function openSeries(remote) {
  await remote.tap('button', SERIES_TITLE);
  await remote.sent({ action: 'series_open' });
  return remote.ready('dialog', SERIES_TITLE);
}
async function openNight(remote) {
  await remote.tap('button', '收工与定时息屏');
  return remote.ready('dialog', '收工');
}
async function openMenu(remote) {
  await remote.tap('button', '更多');
  await remote.ready('button', '清屏');
}
// Drags the open list up half a page at a time until `found` answers.
async function scrollUntil(remote, what, found) {
  const { left, top, width, height } = await remote.locate('dialog', /./);
  const middle = left + width / 2;
  await remote.until(what, async () => {
    const hit = await found();
    if (!hit) await remote.drag([middle, top + height * 0.85], [middle, top + height * 0.4]);
    return hit;
  }, 30000);
}
async function slideToConfirm(remote, share) {
  const { left, width, y, height } = await remote.ready('slider', /^滑动确认/);
  const start = left + height / 2;
  await remote.drag([start, y], [start + (width - height / 2) * share, y]);
}

// The bridge MainActivity injects, cut down to what the page needs to find its Mac.
async function insideAndroidShell(remote) {
  const config = JSON.stringify({ baseUrl: remote.mock.origin, token: remote.mock.token });
  await remote.phone.send('Page.addScriptToEvaluateOnNewDocument', { source: `window.AndroidRemote = { getConfigJson: () => ${JSON.stringify(config)} };` });
  await remote.reload();
}
const canvasIsDark = (remote) => remote.phone.eval(`(() => {
  const [r, g, b] = document.querySelector('meta[name="theme-color"]').content.match(/\\w\\w/g).map((part) => parseInt(part, 16));
  return r + g + b < 384;
})()`);

describe('手机界面主要流程', { concurrency: PARALLEL_FLOWS }, () => {
  before(async () => { browser = await launchBrowser(); });
  after(() => browser?.close());

  // ── 触控板 ──

  flow('触控板 · 上滑下一条，下滑上一条', {}, async (remote) => {
    await remote.swipePad([0.45, 0.8], [0.45, 0.35]);
    await remote.sees('下一条');
    await remote.sent({ action: 'next' });
    await remote.sees('1条·今晚');
    await remote.swipePad([0.45, 0.35], [0.45, 0.8]);
    await remote.sees('上一条');
    await remote.sent({ action: 'prev' });
    await remote.sees('2条·今晚');
    await remote.isHome();
  });

  flow('触控板 · 左滑快退，右滑快进', {}, async (remote) => {
    await remote.swipePad([0.7, 0.5], [0.2, 0.5]);
    await remote.sees('快退');
    await remote.sent({ action: 'seek_backward' });
    await remote.swipePad([0.2, 0.5], [0.7, 0.5]);
    await remote.sees('快进');
    await remote.sent({ action: 'seek_forward' });
    await remote.isHome();
  });

  flow('触控板 · 轻点播放暂停', {}, async (remote) => {
    const spot = await remote.pad(0.45, 0.5);
    await remote.tapAt(spot);
    await remote.sent({ action: 'play_pause' });
    await remote.quiet();
    await remote.tapAt(spot);
    await remote.sent({ action: 'play_pause' });
  });

  flow('触控板 · 双击只点赞，不误发播放', {}, async (remote) => {
    const spot = await remote.pad(0.45, 0.5);
    await Promise.all([remote.tapAt(spot), remote.tapAt(spot)]);
    await remote.sent({ action: 'like' });
    await remote.sent();
    await remote.isHome();
  });

  // The Android app holds touches back until the page is on screen, then delivers them in one burst.
  flow('触控板 · 启动时积压的两次轻点不当成双击', {}, async (remote) => {
    const spot = await remote.pad(0.45, 0.5);
    await Promise.all([remote.tapAt(spot, { ago: 700 }), remote.tapAt(spot)]);
    await remote.sent({ action: 'play_pause' }, { action: 'play_pause' });
    await remote.sent();
  });

  flow('触控板 · 长按倍速，松开恢复', {}, async (remote) => {
    await remote.phone.touchDown(await remote.pad(0.45, 0.5));
    await remote.sent({ action: 'speed_down' });
    await remote.sees('2.0×');
    await remote.sent(); // held: still fast, nothing else goes out
    await remote.phone.touchUp();
    await remote.sent({ action: 'speed_up' });
    await remote.sees('1.0×');
    await remote.losesSight('2.0×');
  });

  flow('触控板 · 长按被系统打断也恢复原速', {}, async (remote) => {
    await remote.phone.touchDown(await remote.pad(0.45, 0.5));
    await remote.sent({ action: 'speed_down' });
    await remote.phone.touchCancel();
    await remote.sent({ action: 'speed_up' });
    await remote.losesSight('2.0×');
  });

  flow('触控板 · 右侧拖动调音量', {}, async (remote) => {
    const { volume: before } = await remote.mac();
    const dragVolume = async (from, to) => {
      const start = remote.commands.length;
      await remote.phone.swipe(await remote.pad(0.96, from), await remote.pad(0.96, to), { release: false });
      await remote.quiet();
      const levels = remote.commands.slice(start).map(({ action, level, ...rest }) => { assert.deepEqual([action, rest], ['volume_set', {}]); return level; });
      await remote.sees(String(levels.at(-1))); // the readout under the finger
      await remote.phone.touchUp();
      assert.equal((await remote.mac()).volume, levels.at(-1));
      return levels;
    };
    const up = await dragVolume(0.6, 0.45);
    assert.deepEqual(up, up.toSorted((a, b) => a - b));
    assert.ok(up.at(-1) > before && up.at(-1) < 100, `${before} → ${up}`);
    const down = await dragVolume(0.5, 0.55);
    assert.deepEqual(down, down.toSorted((a, b) => b - a));
    assert.ok(down[0] <= up.at(-1) && down.at(-1) > before, `从 ${up.at(-1)} 接着往下: ${down}`);
    assert.equal((await dragVolume(0.95, 0.05)).at(-1), 100);
    remote.checked = remote.commands.length;
    await remote.isHome();
  });

  flow('触控板 · HDMI 输出按档调音量', { scene: 'hdmi' }, async (remote) => {
    await remote.swipePad([0.96, 0.6], [0.96, 0.4]);
    await remote.quiet();
    assert.ok(remote.commands.length);
    for (const { action, delta } of remote.commands) assert.ok(action === 'volume_step' && delta > 0, `${action} ${delta}`);
    remote.checked = remote.commands.length;
  });

  flow('触控板 · 短距离误触不发请求', {}, async (remote) => {
    const [x, y] = await remote.pad(0.45, 0.5);
    // Chrome itself swallows the first 15px of a touch, so anything shorter reaches the page as a tap.
    for (const [dx, dy] of [[0, -20], [0, 30], [20, 0], [-30, 0]]) await remote.phone.swipe([x, y], [x + dx, y + dy], { ms: 160 });
    await remote.sent();
    await remote.sees('0条·今晚');
    await remote.isHome();
  });

  flow('触控板 · 手势中途取消不发请求', {}, async (remote) => {
    for (const [from, to] of [[[0.45, 0.8], [0.45, 0.35]], [[0.2, 0.5], [0.7, 0.5]]]) {
      await remote.swipePad(from, to, { release: false });
      await remote.phone.touchCancel();
    }
    await remote.phone.touchDown(await remote.pad(0.45, 0.5));
    await remote.phone.touchCancel();
    await remote.sent();
    await remote.losesSight('快进');
    await remote.swipePad([0.45, 0.8], [0.45, 0.35]);
    await remote.sent({ action: 'next' });
  });

  flow('触控板 · 滑回起点就反悔', {}, async (remote) => {
    const [start, far] = [await remote.pad(0.45, 0.7), await remote.pad(0.45, 0.45)];
    await remote.phone.swipe(start, far, { release: false });
    await remote.sees('下一条');
    for (let i = 1; i <= 12; i++) await remote.phone.touchMove([start[0], far[1] + (start[1] - far[1]) * (i / 12)], 40);
    await remote.phone.touchMove(start, 200);
    await remote.phone.touchUp();
    await remote.sent();
    await remote.sees('0条·今晚');
  });

  flow('触控板 · 从底栏按键上起手的上滑算上滑', {}, async (remote) => {
    const { x, y } = await remote.ready('button', '收藏');
    await remote.phone.swipe([x, y], [x, y - 260]);
    await remote.sent({ action: 'next' });
    await remote.isHome();
  });

  // ── 底栏与更多菜单 ──

  flow('底栏 · 点赞、收藏、全屏', {}, async (remote) => {
    await remote.tap('button', '点赞');
    await remote.tap('button', '收藏');
    await remote.sees('已收藏');
    await remote.tap('button', '全屏');
    await remote.sees('全屏');
    await remote.sent({ action: 'like' }, { action: 'favorite' }, { action: 'fullscreen' });
    await remote.isHome();
  });

  flow('底栏 · 静音与取消静音', {}, async (remote) => {
    await remote.tap('button', '静音');
    await remote.sent({ action: 'mute_toggle' });
    await remote.tap('button', '已静音，点按取消');
    await remote.sent({ action: 'mute_toggle' });
    await remote.ready('button', '静音');
    assert.equal((await remote.mac()).muted, false);
  });

  flow('底栏 · Mac 拒绝静音时按键复原并说明原因', { scene: 'hdmi' }, async (remote) => {
    await remote.tap('button', '静音');
    await remote.sent({ action: 'mute_toggle' });
    await remote.sees('不支持系统静音');
    await remote.ready('button', '静音');
  });

  flow('更多菜单 · 清屏、网页全屏', {}, async (remote) => {
    for (const [item, action, receipt] of [['清屏', 'clear_screen', '已清屏'], ['网页全屏', 'web_fullscreen', '网页全屏']]) {
      await openMenu(remote);
      await remote.tap('button', item);
      await remote.sent({ action });
      await remote.sees(receipt);
      await remote.isHome();
    }
  });

  flow('更多菜单 · 刷新连接', {}, async (remote) => {
    await openMenu(remote);
    await remote.tap('button', '刷新连接');
    await remote.isHome();
    await remote.ready('button', /^已连接 MacBook-Pro/);
  });

  flow('更多菜单 · 重新配对可以取消', {}, async (remote) => {
    await openMenu(remote);
    await remote.tap('button', '重新配对');
    await remote.ready('dialog', '重新配对');
    await remote.tap('button', '取消');
    await remote.isHome();
    await remote.tap('button', '收藏');
    await remote.sent({ action: 'favorite' });
  });

  flow('更多菜单 · 手势说明、收工', {}, async (remote) => {
    await openMenu(remote);
    await remote.tap('button', '手势说明');
    await remote.ready('dialog', '手势说明');
    await remote.tap('button', '知道了');
    await remote.isHome();
    await openMenu(remote);
    await remote.tap('button', '收工');
    await remote.ready('dialog', '收工');
    await remote.tap('button', '关闭');
    await remote.isHome();
  });

  flow('更多菜单 · 玻璃：点档位、拖动、重开还在', {}, async (remote) => {
    const glassIs = (level) => remote.until(`玻璃停在 ${level}`, async () => Number((await remote.locate('slider', '玻璃'))?.value) === level);
    await openMenu(remote);
    await remote.tap('button', '清透');
    await glassIs(25);
    const { x, y, left, width } = await remote.ready('slider', '玻璃');
    await remote.phone.swipe([x, y], [left + width, y]);
    await glassIs(95);
    await remote.reload();
    await openMenu(remote);
    await glassIs(95);
  });

  flow('更多菜单 · 在 App 中打开', {}, async (remote) => {
    const links = [];
    remote.phone.cdp.on('Page.frameRequestedNavigation', ({ url }, session) => { if (session === remote.phone.sessionId) links.push(url); });
    await openMenu(remote);
    await remote.tap('button', '在「躺刷」App 中打开');
    await remote.until('跳转到 App', () => links.length);
    const { host, port, t } = Object.fromEntries(new URL(links[0].split('#')[0]).searchParams);
    assert.deepEqual([host, Number(port), t], ['127.0.0.1', remote.mock.port, remote.mock.token]);
  });

  flow('深浅色 · 切换、连点、重开还在', {}, async (remote) => {
    const start = await canvasIsDark(remote), { x, y } = await remote.ready('button', '切换深浅色');
    let dark = start;
    for (let i = 0; i < 5; i++) { // each tap lands while the change before it is still sweeping across the screen
      await remote.tapAt([x, y]);
      dark = !dark;
      await remote.until('换了底色', async () => (await canvasIsDark(remote)) === dark && (await remote.locate('button', '切换深浅色')).reachable);
    }
    await remote.quiet();
    assert.equal(await canvasIsDark(remote), !start);
    await remote.reload();
    assert.equal(await canvasIsDark(remote), !start);
    await remote.isHome();
  });

  // ── 评论 ──

  flow('评论 · 打开、展开回复、关闭', WITH_SERIES, async (remote) => {
    await openComments(remote);
    await remote.tap('button', '展开 3 条回复');
    await remote.sent({ action: 'comments_expand', id: 'c_film_01', author: '晚风吹过海棠', textPrefix: /^看到最后那场海边的戏/, expandLabel: '展开 3 条回复' });
    await remote.sees('就是这种不说话的镜头最打人');
    await remote.gone('button', '展开 3 条回复');
    await remote.tap('button', '关闭评论');
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  flow('评论 · 往下翻自动加载到最后', WITH_SERIES, async (remote) => {
    await openComments(remote);
    await scrollUntil(remote, '翻到最后一条评论', async () => (await remote.text()).includes(LAST_COMMENT));
    assert.ok(remote.pages.length >= 2, `只加载了 ${remote.pages.length} 次`);
    for (const page of remote.pages) assert.deepEqual(page, { action: 'comments_more' });
    await remote.goBack();
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  flow('评论 · 切字号，重开还在', WITH_SERIES, async (remote) => {
    const letterSize = () => remote.phone.eval(`parseFloat(getComputedStyle(
      document.evaluate('//text()[contains(., "${FIRST_COMMENT}")]', document.body).iterateNext().parentElement).fontSize)`);
    await openComments(remote);
    const medium = await letterSize();
    await remote.tap('button', '特大字');
    await remote.until('字变大', async () => (await letterSize()) > medium);
    const large = await letterSize();
    await remote.reload();
    await openComments(remote);
    assert.equal(await letterSize(), large);
    await remote.tap('button', '标准字号');
    await remote.until('字变小', async () => (await letterSize()) < medium);
  });

  flow('评论 · 看图：翻页、下拉关掉、按键关掉', WITH_SERIES, async (remote) => {
    await openComments(remote);
    const photo = '查看大图 1 / 2';
    await scrollUntil(remote, '翻到两张图的评论', async () => (await remote.locate('button', photo))?.reachable);
    await remote.tap('button', photo);
    await remote.ready('dialog', '查看图片');
    await remote.sees('1/2');
    await remote.tap('button', '下一张');
    await remote.sees('2/2');
    const { x, y } = await remote.ready('dialog', '查看图片');
    await remote.phone.swipe([x - 100, y], [x + 120, y]);
    await remote.sees('1/2');
    await remote.phone.swipe([x, y], [x, y + 260]);
    await remote.gone('dialog', '查看图片');
    await remote.tap('button', photo);
    await remote.tap('button', '关闭图片');
    await remote.gone('dialog', '查看图片');
    await remote.ready('button', photo);
    await remote.sent(); // the reader is still open on the Mac
  });

  flow('评论 · 返回先收图片，再收评论', WITH_SERIES, async (remote) => {
    await openComments(remote);
    await scrollUntil(remote, '翻到带图评论', async () => (await remote.locate('button', '查看大图'))?.reachable);
    await remote.tap('button', '查看大图');
    await remote.ready('dialog', '查看图片');
    await remote.goBack();
    await remote.gone('dialog', '查看图片');
    await remote.ready('button', '查看大图');
    await remote.sent();
    await remote.goBack();
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  flow('评论 · 下拉收起，没拉够就弹回', WITH_SERIES, async (remote) => {
    await openComments(remote);
    const { x, y } = await remote.ready('heading', /^评论/);
    await remote.drag([x, y], [x, y + 60]);
    await remote.sent();
    await remote.ready('button', '关闭评论');
    await remote.phone.swipe([x, y], [x, y + 420]);
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  // ── 合集 ──

  flow('合集 · 胶囊随视频出现和离开', {}, async (remote) => {
    await remote.gone('button', '下一集');
    await remote.swipePad([0.45, 0.8], [0.45, 0.35]);
    await remote.sent({ action: 'next' });
    await remote.ready('button', SERIES_TITLE);
    await remote.ready('button', '下一集');
    await remote.swipePad([0.45, 0.6], [0.45, 0.2]);
    await remote.sent({ action: 'next' });
    await remote.gone('button', '下一集');
  });

  flow('合集 · 选集后抽屉收起，再开停在新的一集', WITH_SERIES, async (remote) => {
    await openSeries(remote);
    await remote.ready('button', /第 3 集/).then(({ name }) => assert.match(name, /播放中/));
    await remote.tap('button', /第 5 集/);
    await remote.sent({ action: 'series_select', id: /./, index: 5, title: '《楚门的世界》：真实与摄影棚的边界' }, { action: 'series_close' });
    await remote.sees('已切到第5集');
    await remote.isHome();
    await openSeries(remote);
    await remote.ready('button', /播放中 第 5 集/);
    await remote.tap('button', /播放中 第 5 集/); // the one already playing only closes the drawer
    await remote.sent({ action: 'series_close' });
    await remote.isHome();
  });

  flow('合集 · 往下翻自动加载到最后一集', WITH_SERIES, async (remote) => {
    await openSeries(remote);
    await scrollUntil(remote, '翻到最后一集', async () => (await remote.text()).includes('第24集'));
    assert.deepEqual(remote.pages, [{ action: 'series_more' }]);
    await remote.tap('button', '关闭选集');
    await remote.sent({ action: 'series_close' });
    await remote.isHome();
  });

  flow('合集 · 下一集', WITH_SERIES, async (remote) => {
    await remote.tap('button', '下一集');
    await remote.sent({ action: 'series_next' });
    await remote.sees('已切到第4集');
    await remote.tap('button', '下一集');
    await remote.sent({ action: 'series_next' });
    await remote.sees('已切到第5集');
    await remote.isHome();
  });

  // ── 收工 ──

  flow('收工 · 设定时、换时长、取消', {}, async (remote) => {
    await openNight(remote);
    await remote.tap('button', /^30\s*分$/);
    await remote.sent(timer(30, true));
    await remote.ready('timer', /^(30:00|29:5\d)$/);
    await remote.tap('button', /^45\s*分$/);
    await remote.sent(timer(45, true));
    await remote.ready('timer', /^(45:00|44:5\d)$/);
    assert.equal((await remote.locate('button', /^45\s*分$/)).pressed, 'true');
    assert.equal((await remote.locate('button', /^30\s*分$/)).pressed, 'false');
    await remote.tap('button', '关闭');
    await remote.isHome();
    await remote.sees(/4[45]:\d\d/); // the countdown stays on the remote
    await openNight(remote);
    await remote.tap('button', '取消');
    await remote.sent({ sleep: { mode: 'cancel' } });
    await remote.ready('timer', '未开启');
    assert.equal((await remote.mac()).sleepRemainingSec, 0);
  });

  flow('收工 · 开关决定定时和滑动做什么', {}, async (remote) => {
    await openNight(remote);
    assert.equal((await remote.ready('switch', '息屏时退出抖音')).checked, 'true');
    await remote.tap('switch', '息屏时退出抖音');
    await remote.until('开关关上', async () => (await remote.locate('switch', '息屏时退出抖音')).checked === 'false');
    await remote.sees('停播并关屏');
    await remote.tap('button', /^15\s*分$/);
    await remote.sent(timer(15, false));
    await slideToConfirm(remote, 1);
    await remote.sent({ sleep: { mode: 'now', quitDouyin: false } });
    await remote.sees('正在停播并锁屏关屏');
    await remote.isHome();
    const mac = await remote.mac();
    assert.deepEqual([mac.running, mac.muted, mac.sleepRemainingSec], [true, true, 0]);
    await remote.reload();
    await openNight(remote);
    assert.equal((await remote.ready('switch', '息屏时退出抖音')).checked, 'false');
  });

  flow('收工 · 滑动没到头就弹回，到头才执行', {}, async (remote) => {
    await openNight(remote);
    await slideToConfirm(remote, 0.4);
    await remote.until('滑块回到起点', async () => Number((await remote.locate('slider', /^滑动确认/)).value) === 0);
    await remote.sent();
    await slideToConfirm(remote, 1);
    await remote.sent({ sleep: { mode: 'now', quitDouyin: true } });
    await remote.sees('抖音未运行');
    await remote.isHome();
  });

  flow('收工 · 仅退出抖音要点两次，之后一键开刷', {}, async (remote) => {
    await openNight(remote);
    await remote.tap('button', '仅退出抖音');
    await remote.ready('button', '再点一次，退出抖音');
    await remote.sent();
    await remote.tap('button', '再点一次，退出抖音');
    await remote.sent({ action: 'quit_douyin' });
    await remote.sees('已退出抖音');
    await remote.isHome();
    await remote.tap('button', '一键开刷');
    await remote.sent({ action: 'launch_douyin' });
    await remote.sees('正在打开抖音');
    await remote.sees('已进入推荐流');
    await remote.gone('button', '一键开刷');
  });

  // ── 连接 ──

  flow('连接 · 断线给提示，恢复后照常用', {}, async (remote) => {
    await remote.setScene('offline');
    await remote.sees('正在寻找你的Mac');
    await remote.ready('button', /^未连接/);
    await remote.swipePad([0.3, 0.9], [0.3, 0.55]);
    await remote.sees('1条·今晚');
    await remote.sees('0条·今晚'); // a swipe the Mac never got is taken back
    await remote.setScene('default');
    await remote.ready('button', /^已连接 MacBook-Pro/);
    await remote.losesSight('正在寻找你的Mac');
    await remote.swipePad([0.45, 0.8], [0.45, 0.35]);
    await remote.sent({ action: 'next' });
  });

  flow('连接 · 配对失效进入配对', {}, async (remote) => {
    await openMenu(remote); // whatever is open gives way
    await remote.setScene('unauthorized');
    await remote.ready('dialog', '配对已失效');
    await remote.gone('region', '更多');
  });

  flow('连接 · 手输无效内容会说明，改对后连上', { signedIn: false }, async (remote) => {
    const field = '配对码或配对链接', { token, origin } = remote.mock;
    await remote.ready('dialog', '连上你的 Mac');
    assert.equal(await remote.locate('button', '连接'), null, '没填内容时不出现「连接」');
    for (const [text, complaint] of [
      ['1234', '配对码无效'], [`http://8.8.8.8:17890/?t=${token}`, '配对码无效'], ['0'.repeat(32), '配对码不对或已失效'],
    ]) {
      await remote.type('textbox', field, text);
      await remote.tap('button', '连接');
      await remote.sees(complaint);
      assert.equal((await remote.locate('textbox', field)).invalid, 'true');
    }
    await remote.type('textbox', field, `${origin}/?t=${token}`);
    await remote.tap('button', '连接');
    await remote.isHome();
    await remote.tap('button', '收藏');
    await remote.sent({ action: 'favorite' });
    await remote.reload();
    await remote.isHome();
  });

  flow('连接 · 手输配对码直接连上', { signedIn: false }, async (remote) => {
    await remote.type('textbox', '配对码或配对链接', remote.mock.token);
    await remote.tap('button', '连接');
    await remote.isHome();
    await remote.ready('button', /^已连接 MacBook-Pro/);
  });

  // ── 快速连续操作与中途打断 ──

  flow('打断 · 连续快滑五条，一条不丢', {}, async (remote) => {
    const [from, to] = [await remote.pad(0.45, 0.7), await remote.pad(0.45, 0.45)];
    for (let i = 0; i < 5; i++) await remote.phone.swipe(from, to, { ms: 80 });
    await remote.sent(...Array(5).fill({ action: 'next' }));
    await remote.sees('5条·今晚');
    await remote.isHome();
  });

  flow('打断 · 评论还在动就反复开关，手机和 Mac 一致', WITH_SERIES, async (remote) => {
    const { x, y } = await remote.ready('button', '评论');
    for (let i = 0; i < 4; i++) {
      await remote.tapAt([x, y]);
      await remote.sent({ action: 'comments_open' });
      await remote.goBack();
      await remote.sent({ action: 'comments_close' });
    }
    await remote.tapAt([x, y]);
    await remote.sent({ action: 'comments_open' });
    await remote.ready('button', '关闭评论');
    await remote.sees(FIRST_COMMENT);
    assert.equal((await remote.mac()).commentsOpen, true);
    await remote.goBack();
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  flow('打断 · 浮层刚打开就返回，立刻能接着滑', {}, async (remote) => {
    const [from, to] = [await remote.pad(0.45, 0.75), await remote.pad(0.45, 0.4)];
    for (const [opener, inside] of [['收工与定时息屏', ['dialog', '收工']], ['更多', ['region', '更多']]]) {
      await remote.tap('button', opener);
      await remote.until('浮层开始出现', () => remote.locate(...inside));
      await remote.goBack();
      await remote.gone(...inside);
      await remote.phone.swipe(from, to);
      await remote.sent({ action: 'next' });
      await remote.isHome();
    }
  });

  flow('打断 · 图片还在飞就返回，评论还在', WITH_SERIES, async (remote) => {
    await openComments(remote);
    await scrollUntil(remote, '翻到带图评论', async () => (await remote.locate('button', '查看大图'))?.reachable);
    for (let i = 0; i < 2; i++) {
      await remote.tap('button', '查看大图');
      await remote.until('图片层开始出现', () => remote.locate('dialog', '查看图片'));
      await remote.goBack();
      await remote.gone('dialog', '查看图片');
    }
    await remote.tap('button', '关闭评论');
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
  });

  // ── Android 壳 ──

  flow('App 壳 · 系统返回键逐层返回，实体音量键发相对音量', WITH_SERIES, async (remote) => {
    await insideAndroidShell(remote);
    const pressBack = () => remote.phone.eval('window.__handleNativeBack()');
    await openComments(remote);
    assert.equal(await pressBack(), true);
    await remote.sent({ action: 'comments_close' });
    await remote.isHome();
    await remote.phone.eval('window.__onNativeVolumeKey(1, false)');
    await remote.sent({ action: 'volume_step', delta: 5 });
    assert.equal(await pressBack(), true);
    await remote.sees('再返回一次退出');
    assert.equal(await pressBack(), false);
  });
});
