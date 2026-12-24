#!/usr/bin/env node
// Draws the Mac and iOS app icons from web/icon.svg. Run after editing it: node tools/icon/render.mjs
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { CHROME } from '../preview/shoot.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const SIZE = 1024;
// Apple's grid: a Mac icon draws its own 824px plate and shadow; an iOS icon fills the square and the system cuts the corners.
const MAC_PLATE = 824, MAC_INSET = (SIZE - MAC_PLATE) / 2;
const MAC_SHADOW = 'drop-shadow(0 12px 14px rgb(0 0 0/.3))';

const source = fs.readFileSync(path.join(ROOT, 'web/icon.svg'), 'utf8');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'couchswipe-icon-'));

function replaceOnce(text, pattern, replacement) {
  if (!pattern.test(text)) throw new Error(`web/icon.svg 里找不到 ${pattern}`);
  return text.replace(pattern, replacement);
}

function draw(svg, style, background, target) {
  const page = path.join(work, 'icon.html');
  fs.writeFileSync(page, `<!doctype html><style>*{margin:0}body{overflow:hidden}svg{display:block;${style}}</style>${svg}`);
  execFileSync(CHROME, ['--no-sandbox', '--hide-scrollbars', '--force-device-scale-factor=1', `--window-size=${SIZE},${SIZE}`,
    `--default-background-color=${background}`, `--screenshot=${target}`, `file://${page}`], { stdio: 'ignore' });
}

const macIcon = path.join(ROOT, 'Assets/AppIcon.png');
draw(source, `width:${MAC_PLATE}px;height:${MAC_PLATE}px;margin:${MAC_INSET}px;overflow:visible;filter:${MAC_SHADOW}`, '00000000', macIcon);

const iconset = path.join(work, 'AppIcon.iconset');
fs.mkdirSync(iconset);
for (const points of [16, 32, 128, 256, 512]) {
  for (const scale of [1, 2]) {
    const file = path.join(iconset, `icon_${points}x${points}${scale === 2 ? '@2x' : ''}.png`);
    execFileSync('sips', ['-z', String(points * scale), String(points * scale), macIcon, '--out', file], { stdio: 'ignore' });
  }
}
execFileSync('iconutil', ['-c', 'icns', iconset, '-o', path.join(ROOT, 'Assets/AppIcon.icns')]);

const fullBleed = replaceOnce(replaceOnce(source, /(<path id="plate" d=")[^"]+/, `$1M0 0H512V512H0Z`), /\s*<use id="rim"[^>]*\/>/, '');
draw(fullBleed, `width:${SIZE}px;height:${SIZE}px`, 'ffffffff', path.join(ROOT, 'ios/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png'));

fs.rmSync(work, { recursive: true });
