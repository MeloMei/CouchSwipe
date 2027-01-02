#!/usr/bin/env node
// A stand-in for the Mac app's HTTP service, faithful to Sources/HttpServer.swift and Sources/DouyinController.swift:
// same routes, token rules, response envelopes, status fields and error strings. State lives in memory.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { renderMedia, mediaUrl } from './fixtures/media.mjs';
import { SERIES, PAGE_SIZE as SERIES_PAGE, totalText as seriesTotalText, episodeAt } from './fixtures/series.mjs';
import { THREADS, PAGE_SIZE as COMMENT_PAGE, REPLY_BATCH, totalLabel, commentDictionary } from './fixtures/comments.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
export const DEFAULT_WEB_DIR = path.resolve(here, '../../web');
export const DEFAULT_TOKEN = 'c0ffee00c0ffee00c0ffee00c0ffee00';
export const SCENES = [
  'default', 'hdmi', 'not-running', 'opening', 'discover', 'other', 'background',
  'ax-off', 'unauthorized', 'offline', 'feed-error', 'timer-running',
];

const MAX_BODY = 65536;
const PRESET_MINUTES = [15, 30, 60];
const MIME = {
  html: 'text/html; charset=utf-8', webmanifest: 'application/manifest+json; charset=utf-8',
  svg: 'image/svg+xml; charset=utf-8', js: 'application/javascript; charset=utf-8', mjs: 'application/javascript; charset=utf-8',
  css: 'text/css; charset=utf-8', json: 'application/json; charset=utf-8', png: 'image/png', ico: 'image/x-icon',
};

const VIDEOS = [
  { thread: 'daily', series: null },
  { thread: 'film', series: { key: 'film', episode: 3 } },
  { thread: 'daily', series: null },
  { thread: 'film', series: { key: 'history', episode: 7 } },
  { thread: 'daily', series: null },
];

const AUTH_MISSING = '请先在 Mac 授予辅助功能权限';
const NOT_RUNNING = '抖音未运行，请先点「一键开刷」';

/** JSON with sorted keys, like JSONSerialization's .sortedKeys. */
function sortedStringify(value) {
  if (Array.isArray(value)) return `[${value.map(sortedStringify).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${sortedStringify(value[key])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

const clamp = (value, low, high) => Math.min(high, Math.max(low, value));
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function freshMac() {
  return {
    accessibility: true,
    running: true,
    frontmost: true,
    feedState: 'recommend',
    opening: false,
    openingPinned: false,
    feedError: null,
    volume: 42,
    muted: false,
    volumeAdjustable: true,
    audioDevice: 'MacBook Pro 扬声器',
    sleepDeadline: 0,
    sleepTotalSec: 0,
    customSleepMinutes: null,
    quitOnSleep: false,
    video: 0,
    seriesRevealAt: 0,
    comments: { open: false, pages: 1, expanded: new Map() },
    series: { open: false, pages: 1 },
    episodes: new Map(VIDEOS.map((video, index) => [index, video.series ? video.series.episode : 0])),
    playing: true,
    liked: false,
    host: 'MacBook-Pro.local',
    ip: '192.168.31.20',
    commentError: null,
    failMedia: new Set(),
  };
}

const SCENE_SETUP = {
  default: () => {},
  hdmi: (mac) => { Object.assign(mac, { volumeAdjustable: false, volume: null, audioDevice: 'LG 电视 (HDMI)' }); },
  'not-running': (mac) => { Object.assign(mac, { running: false, frontmost: false, feedState: 'not_running' }); },
  opening: (mac) => { Object.assign(mac, { opening: true, openingPinned: true, feedState: 'unknown' }); },
  discover: (mac) => { mac.feedState = 'discover'; },
  other: (mac) => { mac.feedState = 'other'; },
  background: (mac) => { mac.frontmost = false; },
  'ax-off': (mac) => { mac.accessibility = false; },
  'feed-error': (mac) => { Object.assign(mac, { feedState: 'other', feedError: '未能确认推荐流，请重试' }); },
  'timer-running': (mac) => { mac.sleepDeadline = Date.now() + 28 * 60 * 1000; mac.sleepTotalSec = 30 * 60; },
  unauthorized: () => {},
  offline: () => {},
};

export function startMockMac({
  port = 0, host = '127.0.0.1', scene = 'default', latency = 0, token = DEFAULT_TOKEN,
  webDir = DEFAULT_WEB_DIR, onCommand = () => {},
} = {}) {
  let mac = freshMac();
  let sceneName = 'default';
  let simulatedLatency = latency;
  let boundPort = port;
  let statusRev = 1;
  let plainStatusCount = 0;
  let heldStatusCount = 0;
  const hungResponses = new Set();
  const heldRequests = new Set();
  const timers = new Set();

  const later = (ms, fn) => {
    const timer = setTimeout(() => { timers.delete(timer); fn(); }, ms);
    timers.add(timer);
  };

  function releaseHeldRequests({ unauthorized = false } = {}) {
    for (const held of [...heldRequests]) {
      heldRequests.delete(held);
      clearTimeout(held.timer);
      if (held.res.writableEnded || held.res.destroyed) continue;
      if (unauthorized) sendJSON(held.res, 401, 'Unauthorized', { ok: false, error: 'unauthorized' });
      else sendJSON(held.res, 200, 'OK', statusDictionary());
    }
  }
  function bumpRev() {
    statusRev++;
    if (sceneName === 'offline') return;
    for (const held of [...heldRequests]) {
      if (held.afterRev < statusRev) {
        heldRequests.delete(held);
        clearTimeout(held.timer);
        if (!held.res.writableEnded && !held.res.destroyed) sendJSON(held.res, 200, 'OK', statusDictionary());
      }
    }
  }

  function setScene(name) {
    if (!(name in SCENE_SETUP)) throw new Error(`unknown scene: ${name}`);
    for (const timer of timers) clearTimeout(timer);
    timers.clear();
    mac = freshMac();
    sceneName = name;
    SCENE_SETUP[name](mac);
    statusRev++;
    if (name === 'offline') {
      for (const held of [...heldRequests]) {
        heldRequests.delete(held);
        clearTimeout(held.timer);
        held.res.destroy();
      }
    } else {
      for (const res of hungResponses) res.destroy();
      hungResponses.clear();
      releaseHeldRequests({ unauthorized: name === 'unauthorized' });
    }
  }
  setScene(scene);

  // ── derived state ──

  const currentVideo = () => VIDEOS[mac.video];
  const currentSeries = () => {
    const def = currentVideo().series;
    return def ? { key: def.key, episode: mac.episodes.get(mac.video) } : null;
  };
  const inFeed = () => mac.running && mac.feedState === 'recommend' && !mac.opening;

  function sleepRemaining() {
    if (!mac.sleepDeadline) return 0;
    const remaining = Math.ceil((mac.sleepDeadline - Date.now()) / 1000);
    return remaining > 0 ? remaining : 0;
  }

  function checkSleepExpired() {
    if (mac.sleepDeadline && sleepRemaining() === 0) {
      mac.sleepDeadline = 0;
      mac.sleepTotalSec = 0;
      runSleepSequence(mac.quitOnSleep);
      statusRev++;
    }
  }

  function runSleepSequence(quit) {
    if (quit) quitDouyin();
    else mac.muted = mac.volumeAdjustable ? true : mac.muted;
  }

  function quitDouyin() {
    Object.assign(mac, { running: false, frontmost: false, feedState: 'not_running', opening: false, feedError: null });
    mac.comments = { open: false, pages: 1, expanded: new Map() };
    mac.series = { open: false, pages: 1 };
  }

  function statusDictionary({ pending = false } = {}) {
    checkSleepExpired();
    const seriesVisible = inFeed() && Date.now() >= mac.seriesRevealAt && currentSeries();
    const remaining = sleepRemaining();
    return {
      ok: true,
      rev: statusRev,
      appVersion: readVersion(),
      accessibility: mac.accessibility,
      douyinRunning: mac.running,
      douyinFrontmost: mac.running && mac.frontmost,
      hasSeries: Boolean(seriesVisible),
      seriesTitle: seriesVisible ? SERIES[seriesVisible.key].title : null,
      muted: mac.muted,
      volumeAdjustable: mac.volumeAdjustable,
      audioDevice: mac.audioDevice,
      sleepTimerRemainingSec: remaining,
      sleepTimerTotalSec: remaining ? mac.sleepTotalSec : 0,
      customSleepMinutes: mac.customSleepMinutes,
      sleepAction: mac.quitOnSleep ? 'quit' : 'mute',
      host: mac.host,
      ip: mac.ip,
      port: boundPort,
      volume: mac.volume,
      douyinFeedState: mac.feedState,
      douyinOpening: pending ? true : mac.opening,
      douyinFeedError: mac.feedError,
    };
  }

  // ── comments ──

  function commentSnapshot(base) {
    if (!mac.comments.open) return { open: false, totalText: null, comments: [], error: null };
    const thread = THREADS[currentVideo().thread];
    const shown = thread.slice(0, mac.comments.pages * COMMENT_PAGE);
    const comments = shown.map((item) => {
      const revealed = mac.comments.expanded.get(item.id) ?? 0;
      const remaining = item.replies.length - revealed;
      const label = !item.replies.length ? null
        : revealed === 0 ? `展开 ${item.replies.length} 条回复`
          : remaining > 0 ? `展开更多回复` : null;
      return commentDictionary(item, base, { replies: item.replies.slice(0, revealed), expandLabel: label });
    });
    return { open: true, totalText: totalLabel(currentVideo().thread), comments, error: null };
  }

  const commentError = (error) => ({ open: false, totalText: null, comments: [], error });

  function commentAction(action, payload, base) {
    if (action === 'expand' && !(payload.id || (payload.author && payload.textPrefix && payload.expandLabel))) {
      return commentError('展开回复需要有效的 id，或完整的作者、正文开头和按钮文字');
    }
    if (!mac.accessibility) return commentError(AUTH_MISSING);
    if (!mac.running) return commentError(NOT_RUNNING);
    if (action === 'open' && mac.commentError) return commentError(mac.commentError);
    if (action === 'open') mac.comments.open = true;
    else if (action === 'close') mac.comments.open = false;
    else if (action === 'more') {
      if (!mac.comments.open) mac.comments.open = true;
      const thread = THREADS[currentVideo().thread];
      mac.comments.pages = Math.min(Math.ceil(thread.length / COMMENT_PAGE), mac.comments.pages + 1);
    } else if (action === 'expand') {
      const thread = THREADS[currentVideo().thread];
      const target = thread.find((item) => item.id === payload.id);
      if (!mac.comments.open) return { ...commentSnapshot(base), error: '无法确认抖音评论区状态，请等页面加载后重试' };
      if (!target || !target.replies.length) return { ...commentSnapshot(base), error: '未找到唯一匹配的展开按钮，请刷新评论' };
      const revealed = mac.comments.expanded.get(target.id) ?? 0;
      mac.comments.expanded.set(target.id, Math.min(target.replies.length, revealed + REPLY_BATCH));
    }
    return commentSnapshot(base);
  }

  // ── series ──

  function seriesSnapshot(base) {
    const series = currentSeries();
    if (!series || !mac.series.open) return seriesClosed(series);
    return seriesDictionary(series, base);
  }

  function seriesDictionary(series, base) {
    const def = SERIES[series.key];
    const loaded = Math.min(def.total, mac.series.pages * SERIES_PAGE);
    const episodes = [];
    for (let n = 1; n <= loaded; n++) {
      const ep = episodeAt(series.key, n);
      episodes.push({
        id: fnvId(`s`, [ep.title, String(n)]),
        index: n,
        title: ep.title,
        duration: ep.duration,
        coverUrl: mediaUrl(base, `cover-${series.key}-${n}`),
        playing: n === series.episode,
      });
    }
    return {
      open: true,
      title: def.title,
      totalText: seriesTotalText(series.key),
      currentIndex: series.episode,
      hasNext: series.episode < Math.max(episodes.length, def.total),
      episodes,
      error: null,
    };
  }

  const seriesError = (error) => ({ open: false, title: null, totalText: null, currentIndex: null, hasNext: false, episodes: [], error });

  function seriesAction(action, payload, base) {
    if (action === 'select' && !(payload.id || payload.title || Number.isInteger(payload.index) && payload.index > 0)) {
      return seriesError('选集需要有效的 id、正整数 index 或分集标题 title');
    }
    if (!mac.accessibility) return seriesError(AUTH_MISSING);
    if (!mac.running) return seriesError(NOT_RUNNING);
    const series = currentSeries();
    if (action === 'close') {
      mac.series.open = false;
      return seriesClosed(series);
    }
    if (action === 'more' && !mac.series.open) return { ...seriesError('请先打开选集') };
    if (!series) return seriesError('当前视频没有合集');
    const def = SERIES[series.key];
    if (action === 'open') mac.series.open = true;
    if (action === 'more') mac.series.pages = Math.min(Math.ceil(def.total / SERIES_PAGE), mac.series.pages + 1);
    if (action === 'next') {
      if (series.episode >= def.total) {
        mac.series.open = false;
        return { ...seriesDictionary(series, base), open: false, error: '已是合集最新一集' };
      }
      mac.episodes.set(mac.video, series.episode + 1);
      mac.comments = { open: false, pages: 1, expanded: new Map() };
    }
    if (action === 'select') {
      const target = findEpisode(series.key, payload);
      if (!target) return { ...seriesDictionary(series, base), error: '未找到要切换的分集' };
      mac.episodes.set(mac.video, target);
      mac.comments = { open: false, pages: 1, expanded: new Map() };
    }
    return seriesDictionary({ key: series.key, episode: mac.episodes.get(mac.video) }, base);
  }

  const seriesClosed = (series) => ({
    open: false, title: series ? SERIES[series.key].title : null, totalText: null, currentIndex: null, hasNext: false, episodes: [], error: null,
  });

  function findEpisode(key, payload) {
    const def = SERIES[key];
    if (Number.isInteger(payload.index) && payload.index >= 1 && payload.index <= def.total) return payload.index;
    for (let n = 1; n <= def.total; n++) {
      const ep = episodeAt(key, n);
      if ((payload.id && fnvId('s', [ep.title, String(n)]) === payload.id) || (payload.title && ep.title === payload.title)) return n;
    }
    return 0;
  }

  // ── actions ──

  const NEEDS_FOCUS = new Set(['next', 'prev', 'play_pause', 'like', 'comment', 'favorite', 'clear_screen', 'fullscreen', 'web_fullscreen', 'seek_forward', 'seek_backward', 'speed_down', 'scroll']);

  function focusError() {
    if (!mac.accessibility) return '未授予辅助功能权限，请在 Mac「躺刷」窗口中授权';
    if (!mac.running) return NOT_RUNNING;
    return null;
  }

  function adjustVolume(change) {
    if (!mac.volumeAdjustable) return { ok: true };
    const current = mac.volume ?? 50;
    const target = clamp(change.set ?? current + clamp(change.step, -100, 100), 0, 100);
    mac.volume = target;
    if (target > 0) mac.muted = false;
    return { ok: true };
  }

  const integer = (value) => (typeof value === 'number' && Number.isFinite(value) ? Math.trunc(value) : typeof value === 'string' && value.trim() !== '' && Number.isFinite(Number(value)) ? Math.trunc(Number(value)) : null);

  function startWatching() {
    if (mac.opening) return { ok: true, pending: true };
    if (!mac.running) {
      mac.opening = true;
      mac.feedState = 'not_running';
      later(2200, () => {
        Object.assign(mac, { running: true, frontmost: true, feedState: 'recommend', opening: false, feedError: null });
        bumpRev();
      });
      return { ok: true, pending: true };
    }
    return { ok: true, warm: true };
  }

  async function handleAction(payload, base) {
    const action = typeof payload.action === 'string' ? payload.action : '';
    if (!action) return { ok: false, error: '缺少 action 参数' };

    if (action === 'launch_douyin' || action === 'start_watching') {
      const outcome = startWatching();
      if (outcome.warm) {
        await wait(700);
        Object.assign(mac, { frontmost: true, feedState: 'recommend', feedError: null, opening: false });
        return { ok: true };
      }
      return outcome;
    }
    const commentCommand = { comments_open: 'open', comments_close: 'close', comments_more: 'more', comments_expand: 'expand' }[action];
    if (commentCommand) {
      const snapshot = commentAction(commentCommand, payload, base);
      return { ok: snapshot.error === null, error: snapshot.error, comments: snapshot };
    }
    const seriesCommand = { series_open: 'open', series_close: 'close', series_next: 'next', series_select: 'select', series_more: 'more' }[action];
    if (seriesCommand) {
      const snapshot = seriesAction(seriesCommand, payload, base);
      return { ok: snapshot.error === null, error: snapshot.error, series: snapshot };
    }

    if (action === 'next' || action === 'prev') {
      mac.seriesRevealAt = Date.now() + 700;
      later(700, bumpRev);
    }
    if (action === 'quit_douyin') {
      quitDouyin();
      return { ok: true };
    }
    switch (action) {
      case 'speed_down': return NEEDS_FOCUS.has(action) && focusError() ? { ok: false, error: focusError() } : { ok: true };
      case 'speed_up': return mac.accessibility ? { ok: true } : { ok: false, error: '未授予辅助功能权限' };
      case 'volume_set': {
        const level = integer(payload.level) ?? integer(payload.volume);
        return level === null ? { ok: false, error: '缺少音量 level 参数' } : adjustVolume({ set: level });
      }
      case 'volume_step': {
        let delta = integer(payload.delta) ?? integer(payload.step) ?? 0;
        if (delta === 0 && typeof payload.direction === 'string') delta = payload.direction === 'down' ? -6 : 6;
        return delta === 0 ? { ok: true } : adjustVolume({ step: delta });
      }
      case 'volume_up': return adjustVolume({ step: 6 });
      case 'volume_down': return adjustVolume({ step: -6 });
      case 'mute_toggle':
        if (!mac.volumeAdjustable) return { ok: false, error: '当前 HDMI 输出不支持系统静音，请滑动右侧调节音量' };
        mac.muted = !mac.muted;
        return { ok: true };
      default:
    }
    if (!NEEDS_FOCUS.has(action)) return { ok: false, error: `不支持的操作: ${action}` };
    const blocked = focusError();
    if (blocked) return { ok: false, error: blocked };
    if (action === 'fullscreen' && mac.feedState !== 'recommend') return { ok: false, error: '当前是直播预览，不支持视频全屏' };
    switch (action) {
      case 'next':
      case 'prev':
        mac.video = (mac.video + (action === 'next' ? 1 : VIDEOS.length - 1)) % VIDEOS.length;
        mac.comments = { open: false, pages: 1, expanded: new Map() };
        mac.series = { open: false, pages: 1 };
        mac.playing = true;
        mac.liked = false;
        break;
      case 'play_pause': mac.playing = !mac.playing; break;
      case 'like': mac.liked = !mac.liked; break;
      case 'comment': mac.comments.open = !mac.comments.open; break;
      default:
    }
    return { ok: true };
  }

  function handleSleep(payload) {
    const mode = typeof payload.mode === 'string' ? payload.mode : '';
    if (!mode) return { ok: false, error: '缺少 mode 参数' };
    if (!['cancel', 'timer', 'now'].includes(mode)) return { ok: false, error: `不支持的休眠模式: ${mode}` };
    let seconds = 0;
    if (mode === 'timer') {
      const failure = { ok: false, error: '定时时长需在 1 到 180 分钟之间' };
      const parse = (raw, low, high) => {
        if (typeof raw === 'boolean') return null;
        const value = typeof raw === 'number' ? raw : typeof raw === 'string' ? Number(raw) : NaN;
        return Number.isFinite(value) && value >= low && value <= high ? Math.round(value) : null;
      };
      if ('minutes' in payload) {
        const minutes = parse(payload.minutes, 1, 180);
        if (minutes === null) return failure;
        seconds = minutes * 60;
      } else {
        const direct = parse(payload.seconds, 1, 10800) ?? parse(payload.durationSec, 1, 10800);
        if (direct === null) return failure;
        seconds = direct;
      }
    }
    let quit;
    if ('quitDouyin' in payload) {
      if (typeof payload.quitDouyin !== 'boolean') return { ok: false, error: '无效的 quitDouyin 参数' };
      quit = payload.quitDouyin;
    } else if ('sleepAction' in payload) {
      if (payload.sleepAction !== 'quit' && payload.sleepAction !== 'mute') return { ok: false, error: '不支持的休眠操作' };
      quit = payload.sleepAction === 'quit';
    }
    if (mode === 'timer' && quit !== undefined) mac.quitOnSleep = quit;
    mac.sleepDeadline = 0;
    mac.sleepTotalSec = 0;
    if (mode === 'timer') {
      const minutes = Math.round(seconds / 60);
      if (seconds % 60 === 0 && !PRESET_MINUTES.includes(minutes)) mac.customSleepMinutes = minutes;
      mac.sleepDeadline = Date.now() + seconds * 1000;
      mac.sleepTotalSec = seconds;
    }
    if (mode === 'now') runSleepSequence(quit ?? mac.quitOnSleep);
    return { ok: true };
  }

  // ── receipts: one short line per phone action, same table as HttpServer.actionReceipt ──

  const RECEIPTS = {
    quit_douyin: '退出抖音', next: '上滑 · 下一条', prev: '下滑 · 上一条', play_pause: '播放 / 暂停', like: '点赞', comment: '评论模式',
    comments_open: '打开评论', comments_close: '收起评论', comments_more: '加载更多评论', comments_expand: '展开回复',
    series_open: '打开选集', series_close: '收起选集', series_next: '合集 · 下一集', series_select: '切换合集分集', series_more: '加载更多选集',
    favorite: '收藏', clear_screen: '清屏', fullscreen: '全屏', web_fullscreen: '网页全屏', seek_forward: '快进', seek_backward: '快退',
    speed_down: '2.0× 倍速', speed_up: '恢复 1.0×', scroll: '滚动评论', launch_douyin: '一键开刷', start_watching: '一键开刷',
  };

  function actionReceipt(payload, status) {
    const action = payload.action;
    if (typeof action !== 'string') return null;
    if (action === 'mute_toggle') return status.muted ? '静音' : '取消静音';
    if (['volume_set', 'volume_step', 'volume_up', 'volume_down'].includes(action)) {
      return Number.isInteger(status.volume) && status.volumeAdjustable ? `音量 ${status.volume}%` : '调节音量';
    }
    return RECEIPTS[action] ?? null;
  }

  // ── HTTP ──

  const respond = (res, statusCode, reason, contentType, body) => {
    const data = Buffer.isBuffer(body) ? body : Buffer.from(body);
    res.writeHead(statusCode, reason, {
      'Content-Type': contentType,
      'Content-Length': data.length,
      Connection: 'close',
      'Cache-Control': 'no-store',
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': 'Content-Type, X-Auth-Token, Authorization',
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    });
    res.end(data);
  };
  const sendJSON = (res, statusCode, reason, object) => respond(res, statusCode, reason, 'application/json; charset=utf-8', sortedStringify(object));

  function extractToken(req, url) {
    const header = req.headers['x-auth-token'];
    if (header) return header;
    const auth = req.headers.authorization;
    if (auth && /^bearer /i.test(auth)) return auth.slice(7).trim();
    return url.searchParams.get('t') || url.searchParams.get('token') || null;
  }

  function serveStatic(res, pathname, headOnly) {
    const name = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
    if (!name || name.includes('..') || name.includes('/') || name.includes('\\')) return sendJSON(res, 404, 'Not Found', { ok: false, error: 'Not Found' });
    const file = path.join(webDir, name);
    let data;
    try { data = fs.readFileSync(file); } catch { return sendJSON(res, 404, 'Not Found', { ok: false, error: 'Not Found' }); }
    const ext = path.extname(name).slice(1).toLowerCase();
    res.writeHead(200, 'OK', {
      'Content-Type': MIME[ext] || 'application/octet-stream', 'Content-Length': data.length, Connection: 'close', 'Cache-Control': 'no-store',
      'Access-Control-Allow-Origin': '*',
    });
    return res.end(headOnly ? undefined : data);
  }

  function serveMedia(res, pathname) {
    const name = decodeURIComponent(pathname.slice('/media/'.length)).replace(/\.svg$/, '');
    if (mac.failMedia.has(name)) return sendJSON(res, 503, 'Service Unavailable', { ok: false, error: 'Media Unavailable' });
    const body = renderMedia(name);
    if (!body) return sendJSON(res, 404, 'Not Found', { ok: false, error: 'Not Found' });
    return respond(res, 200, 'OK', 'image/svg+xml; charset=utf-8', body);
  }

  async function readBody(req) {
    const chunks = [];
    let size = 0;
    for await (const chunk of req) {
      size += chunk.length;
      if (size > MAX_BODY) return null;
      chunks.push(chunk);
    }
    return Buffer.concat(chunks);
  }

  async function control(req, res, url) {
    if (url.pathname === '/__mock/state') {
      return sendJSON(res, 200, 'OK', {
        scene: sceneName, video: mac.video, volume: mac.volume, muted: mac.muted, commentsOpen: mac.comments.open,
        seriesOpen: mac.series.open, sleepRemainingSec: sleepRemaining(), latency: simulatedLatency, running: mac.running, feedState: mac.feedState,
        rev: statusRev, heldPending: heldRequests.size, plainStatusCount, heldStatusCount,
      });
    }
    const body = JSON.parse((await readBody(req))?.toString() || '{}');
    if (url.pathname === '/__mock/scene') {
      try { setScene(body.scene); } catch (err) { return sendJSON(res, 400, 'Bad Request', { ok: false, error: err.message }); }
      return sendJSON(res, 200, 'OK', { ok: true, scene: sceneName });
    }
    if (url.pathname === '/__mock/set') {
      if ('latency' in body) simulatedLatency = Math.max(0, Number(body.latency) || 0);
      if ('video' in body) { mac.video = ((Number(body.video) % VIDEOS.length) + VIDEOS.length) % VIDEOS.length; mac.seriesRevealAt = 0; }
      for (const key of ['volume', 'muted', 'accessibility', 'running', 'frontmost', 'feedState', 'feedError', 'audioDevice', 'volumeAdjustable', 'host', 'commentError']) {
        if (key in body) mac[key] = body[key];
      }
      if ('failMedia' in body) mac.failMedia = new Set(Array.isArray(body.failMedia) ? body.failMedia : []);
      if ('episode' in body && currentSeries()) mac.episodes.set(mac.video, Number(body.episode));
      bumpRev();
      return sendJSON(res, 200, 'OK', { ok: true, rev: statusRev });
    }
    return sendJSON(res, 404, 'Not Found', { ok: false, error: 'Not Found' });
  }

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://localhost');
      const base = `http://${req.headers.host}`;
      if (url.pathname.startsWith('/__mock/')) return await control(req, res, url);
      if (sceneName === 'offline' && !url.pathname.startsWith('/media/') && url.pathname !== '/' && !/^\/[^/]+\.[a-z]+$/.test(url.pathname)) {
        hungResponses.add(res);
        res.on('close', () => hungResponses.delete(res));
        return undefined;
      }
      if (simulatedLatency) await wait(simulatedLatency);
      if (req.method === 'OPTIONS') return respond(res, 204, 'No Content', 'text/plain; charset=utf-8', '');

      if (url.pathname.startsWith('/api/')) {
        const body = await readBody(req);
        if (body === null) return sendJSON(res, 413, 'Payload Too Large', { ok: false, error: '请求体超过 64KB 限制' });
        const supplied = extractToken(req, url);
        if (sceneName === 'unauthorized' || supplied !== token) return sendJSON(res, 401, 'Unauthorized', { ok: false, error: 'unauthorized' });
        const route = `${req.method} ${url.pathname}`;
        if (route === 'GET /api/status') {
          const waitParam = url.searchParams.get('wait'), revParam = url.searchParams.get('rev');
          const waitSec = waitParam !== null ? Number(waitParam) : NaN;
          const afterRev = revParam !== null ? Number(revParam) : NaN;
          if (Number.isFinite(waitSec) && waitSec > 0 && Number.isInteger(afterRev) && afterRev >= 0) {
            heldStatusCount++;
            checkSleepExpired();
            if (statusRev > afterRev) return sendJSON(res, 200, 'OK', statusDictionary());
            if (res.destroyed || res.writableEnded) return undefined;
            const held = { res, afterRev, timer: 0 };
            held.timer = setTimeout(() => {
              if (!heldRequests.delete(held)) return;
              if (!res.writableEnded && !res.destroyed) sendJSON(res, 200, 'OK', statusDictionary());
            }, Math.min(waitSec, 10) * 1000);
            heldRequests.add(held);
            res.on('close', () => {
              if (heldRequests.delete(held)) clearTimeout(held.timer);
            });
            return undefined;
          }
          plainStatusCount++;
          return sendJSON(res, 200, 'OK', statusDictionary());
        }
        if (route === 'GET /api/comments') {
          const snapshot = mac.accessibility ? (mac.running ? commentSnapshot(base) : commentError(NOT_RUNNING)) : commentError(AUTH_MISSING);
          return sendJSON(res, 200, 'OK', { ...snapshot, ok: snapshot.error === null });
        }
        if (route === 'GET /api/series') {
          const snapshot = !mac.accessibility ? seriesError(AUTH_MISSING) : !mac.running ? seriesError(NOT_RUNNING) : seriesSnapshot(base);
          return sendJSON(res, 200, 'OK', { ...snapshot, ok: snapshot.error === null });
        }
        if (route === 'POST /api/action' || route === 'POST /api/sleep') {
          let payload = null;
          try { payload = body.length ? JSON.parse(body.toString()) : null; } catch { payload = null; }
          if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
            return sendJSON(res, 400, 'Bad Request', { ok: false, error: '请求体必须是合法 JSON 对象' });
          }
          onCommand(route === 'POST /api/sleep' ? { sleep: payload } : payload); // in arrival order, whatever the outcome
          if (route === 'POST /api/sleep') {
            const outcome = handleSleep(payload);
            if (outcome.ok) bumpRev();
            const status = statusDictionary();
            const response = { ok: outcome.ok, status };
            if (outcome.error) response.error = outcome.error;
            return sendJSON(res, 200, 'OK', response);
          }
          const outcome = await handleAction(payload, base);
          if (outcome.ok) bumpRev();
          const panelAction = Boolean(outcome.comments || outcome.series);
          const status = statusDictionary({ pending: Boolean(outcome.pending) });
          const response = { ok: outcome.ok, status };
          if (outcome.ok) {
            const receipt = actionReceipt(payload, status);
            if (receipt && panelAction) response.receipt = receipt;
          }
          if (outcome.pending) response.pending = true;
          if (outcome.comments) response.comments = outcome.comments;
          if (outcome.series) response.series = outcome.series;
          if (outcome.error) response.error = outcome.error;
          return sendJSON(res, 200, 'OK', response);
        }
        return sendJSON(res, 404, 'Not Found', { ok: false, error: '未知接口' });
      }

      if (url.pathname.startsWith('/media/')) return serveMedia(res, url.pathname);
      if (req.method !== 'GET' && req.method !== 'HEAD') return sendJSON(res, 405, 'Method Not Allowed', { ok: false, error: 'Method Not Allowed' });
      return serveStatic(res, url.pathname, req.method === 'HEAD');
    } catch (err) {
      console.error('mock error', err);
      if (!res.headersSent) return sendJSON(res, 500, 'Internal Server Error', { ok: false, error: String(err.message) });
      return undefined;
    }
  });

  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      boundPort = server.address().port;
      resolve({
        port: boundPort,
        origin: `http://${host}:${boundPort}`,
        token,
        setScene,
        close: () => new Promise((done) => {
          for (const timer of timers) clearTimeout(timer);
          for (const held of heldRequests) { clearTimeout(held.timer); held.res.destroy(); }
          heldRequests.clear();
          for (const res of hungResponses) res.destroy();
          server.closeAllConnections();
          server.close(() => done());
        }),
      });
    });
  });
}

function fnvId(prefix, parts) {
  const key = parts.join('\u001f');
  let hash = 0xcbf29ce484222325n;
  for (const byte of Buffer.from(key)) hash = BigInt.asUintN(64, (hash ^ BigInt(byte)) * 0x100000001b3n);
  return `${prefix}_${hash.toString(16).padStart(16, '0')}`;
}

let cachedVersion;
function readVersion() {
  if (!cachedVersion) {
    try { cachedVersion = fs.readFileSync(path.resolve(here, '../../VERSION'), 'utf8').trim(); } catch { cachedVersion = '1.4.0'; }
  }
  return cachedVersion;
}

function parseArgs(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--help' || arg === '-h') options.help = true;
    else if (arg.startsWith('--')) options[arg.slice(2)] = argv[++i];
  }
  return options;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const options = parseArgs(process.argv.slice(2));
  if (options.help) {
    console.log(`mock_mac.mjs [--port 18100] [--scene ${SCENES.join('|')}] [--latency ms] [--token hex32] [--web-dir dir]`);
    process.exit(0);
  }
  const port = Number(options.port ?? 18100);
  if (port === 17890) {
    console.error('端口 17890 属于正式版躺刷，请换一个');
    process.exit(1);
  }
  const mock = await startMockMac({
    port, scene: options.scene ?? 'default', latency: Number(options.latency ?? 0),
    token: options.token ?? DEFAULT_TOKEN, webDir: options['web-dir'] ? path.resolve(options['web-dir']) : DEFAULT_WEB_DIR,
    host: options.host ?? '127.0.0.1',
  });
  console.log(`mock Mac 已就绪: ${mock.origin}/?t=${mock.token}  场景=${options.scene ?? 'default'}`);
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => mock.close().then(() => process.exit(0)));
}
