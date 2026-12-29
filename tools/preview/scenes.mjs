#!/usr/bin/env node
// Every main state of the phone UI in one run: `node scenes.mjs --out <dir>` writes a numbered PNG per state
// for dark and light, plus an overview sheet per theme. Each group starts from a clean profile.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { withSession, openPhone, Runner, contactSheet, launchBrowser } from './shoot.mjs';

const EDGE_X = 392; // the outermost 11% of the pad drives volume
const SHEET_OPEN = 650;

export const GROUPS = [
  {
    id: 'home', mock: 'default',
    states: [
      ['主屏 · 空闲', ['shot 01-home-idle']],
      ['滑动跟手', ['swipe-hold 206 700 206 540 180', 'shot 02-swipe-follow', 'release']],
      ['长按倍速', ['reload', 'hold-down 206 460', 'wait 520', 'shot 03-hold-speed', 'release']],
      ['音量条 · 拖动', ['reload', 'swipe-hold 392 620 392 430 220', 'shot 04-volume-drag', 'release']],
      ['静音', ['reload', 'press #muteBtn', 'wait 500', 'shot 05-muted']],
      ['更多菜单', ['reload', 'press [data-cmd=more-sheet]', 'wait 650', 'shot 06-more-menu']],
      ['手势帮助', ['reload', 'press [data-cmd=more-sheet]', 'wait 650', 'press [data-cmd=help-sheet]', 'wait 650', 'shot 07-help']],
      ['收工 · 空闲', ['reload', 'press [data-cmd=night-sheet]', 'wait 650', 'shot 08-night-idle']],
      ['收工 · 定时中', ['press [data-cmd=sleep-chip][data-min="30"]', 'wait 700', 'shot 09-night-timer']],
    ],
  },
  {
    id: 'series', mock: 'default', video: 1,
    states: [
      ['合集胶囊', ['wait #seriesBar.on', 'wait 500', 'shot 10-series-capsule']],
      ['选集抽屉', ['press .sb-open', 'wait .ep', 'wait 650', 'shot 11-series-sheet']],
      ['切换分集', ['press #serList .ep:nth-child(5)', 'wait 1400', 'shot 12-series-switched']],
    ],
  },
  {
    id: 'comments', mock: 'default', video: 1,
    states: [
      ['评论 · 骨架', [{ set: { latency: 1400 } }, 'press #cmtBtn', 'wait 380', 'shot 13-comments-skeleton', 'wait .cmt', { set: { latency: 0 } }, 'wait 600']],
      ['评论 · 列表', ['shot 14-comments-list']],
      ['评论 · 展开回复', ['press .cmt .pill', 'wait .c-replies .cmt', 'wait 700', 'shot 15-comments-replies']],
      ['评论 · 带图', ['eval document.querySelectorAll(".c-img-btn")[0].scrollIntoView({block:"center"})', 'wait 500', 'shot 16-comments-photo']],
      ['图片查看器', ['press .c-img-btn', 'wait #photoLightbox.open', 'wait 700', 'shot 17-photo-viewer']],
    ],
  },
  { id: 'prompt-idle', mock: 'not-running', states: [['未运行', ['shot 20-prompt-not-running']]] },
  { id: 'prompt-opening', mock: 'opening', states: [['打开中', ['shot 21-prompt-opening']]] },
  { id: 'prompt-discover', mock: 'discover', states: [['精选页', ['shot 22-prompt-discover']]] },
  { id: 'prompt-other', mock: 'other', states: [['不在推荐流', ['shot 23-prompt-other']]] },
  { id: 'prompt-background', mock: 'background', states: [['不在前台', ['shot 24-prompt-background']]] },
  { id: 'prompt-error', mock: 'feed-error', states: [['推荐流失败', ['shot 25-prompt-feed-error']]] },
  { id: 'ax-off', mock: 'ax-off', states: [['辅助功能未授权', ['shot 26-ax-banner']]] },
  {
    id: 'hdmi', mock: 'hdmi',
    states: [
      ['HDMI · 主屏', ['shot 30-hdmi-home']],
      ['HDMI · 音量档位', ['swipe-hold 392 620 392 500 200', 'shot 31-hdmi-volume-steps', 'release']],
      ['HDMI · 静音提示', ['reload', 'press #muteBtn', 'wait 450', 'shot 32-hdmi-mute-toast']],
    ],
  },
  { id: 'timer', mock: 'timer-running', states: [['顶栏定时胶囊', ['shot 33-top-timer']]] },
  { id: 'offline', mock: 'offline', states: [['找不到 Mac', ['wait document.getElementById("conn").textContent==="未连接"', 'wait 600', 'shot 40-offline']]] },
  { id: 'unauthorized', mock: 'unauthorized', states: [['配对码失效', ['wait document.getElementById("pair").classList.contains("open")', 'wait 600', 'shot 41-unauthorized']]] },
  {
    id: 'pair', mock: 'default', signedIn: false,
    states: [
      ['配对 · 尚未配对', ['wait 600', 'shot 42-pair-missing']],
      ['配对 · 无效输入', ['eval { const input = document.getElementById("pairInput"); input.value = "1234"; input.dispatchEvent(new Event("input", { bubbles: true })); }', 'press #pairSubmit', 'wait 500', 'shot 43-pair-invalid']],
    ],
  },
];

function flatten(groups) {
  return groups.map((group) => ({ ...group, steps: group.states.flatMap(([, steps]) => steps) }));
}

export async function shootAll({ theme, glass, out, only, reducedMotion = false }) {
  const written = [];
  const labels = new Map();
  for (const group of flatten(GROUPS).filter((g) => !only || only.includes(g.id))) {
    await withSession({ theme, glass, reducedMotion, scene: group.mock, video: group.video, out }, async (context) => {
      const phone = await openPhone(context, { signedIn: group.signedIn !== false });
      const runner = new Runner({ browser: context.browser, phone, mock: context.mock, outDir: out, baseline: { scene: group.mock, video: group.video ?? 0 } });
      runner.url = phone.url;
      await runner.run(group.steps);
      written.push(...runner.log);
      for (const [label, steps] of group.states) {
        const shot = steps.find((s) => typeof s === 'string' && s.startsWith('shot '));
        if (shot) labels.set(path.join(out, `${shot.slice(5)}.png`), label);
      }
      if (phone.consoleErrors.length) console.error(`[${group.id}] 页面脚本错误:\n${phone.consoleErrors.join('\n')}`);
      await phone.close();
    });
  }
  return written.map((file) => ({ file, label: `${path.basename(file, '.png')} ${labels.get(file) ?? ''}`.trim() }));
}

function parseCli(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--reduced-motion') options.reducedMotion = true;
    else if (argv[i].startsWith('--')) options[argv[i].slice(2)] = argv[++i];
  }
  return options;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const options = parseCli(process.argv.slice(2));
  const root = path.resolve(options.out || 'shots-all');
  const themes = !options.theme || options.theme === 'both' ? ['dark', 'light'] : [options.theme];
  const only = options.only ? options.only.split(',') : null;
  for (const theme of themes) {
    const out = path.join(root, theme);
    const entries = await shootAll({ theme, glass: Number(options.glass || 50), out, only, reducedMotion: options.reducedMotion });
    const browser = await launchBrowser();
    try {
      await contactSheet(browser, entries, path.join(root, `overview-${theme}.png`), theme === 'dark' ? { background: '#0a0a0a' } : { background: '#e9e9e9', caption: '#222' });
    } finally { browser.close(); }
    console.log(`${theme}: ${entries.length} 张 → ${out}`);
  }
}
