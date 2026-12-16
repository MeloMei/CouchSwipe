// Quiet generated pictures standing in for avatars, comment photos, episode covers and sticker emoji.
// Everything is SVG built from a seed, so the same name always yields the same bytes.

function rng(seed) {
  let s = seed >>> 0 || 1;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s / 4294967296;
  };
}

const hash = (text) => [...text].reduce((h, ch) => (Math.imul(h, 31) + ch.charCodeAt(0)) >>> 0, 7);

const PALETTES = [
  ['#1f2a44', '#e8a87c', '#f6d6a8'],
  ['#14232b', '#5f8f8b', '#d9e4dd'],
  ['#2b1d2e', '#c9748f', '#f2d3c9'],
  ['#1a2433', '#6c8cbf', '#dfe8f2'],
  ['#2a2118', '#c98f4e', '#f1dfbf'],
  ['#162420', '#6fa07a', '#dcebd5'],
  ['#241f33', '#8b7fc2', '#e6e0f5'],
  ['#2d1f1c', '#d1735a', '#f7d9c8'],
];

const svg = (width, height, body) =>
  `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${height}" width="${width}" height="${height}">${body}</svg>`;

function hills(random, width, height, [deep, mid, light]) {
  const layers = [0.58, 0.68, 0.8];
  const fills = [mid, deep, deep];
  const opacity = [0.55, 0.8, 1];
  return layers.map((base, i) => {
    const points = [`0,${height}`];
    const steps = 6;
    for (let n = 0; n <= steps; n++) {
      const x = (width * n) / steps;
      const y = height * base + (random() - 0.5) * height * 0.16;
      points.push(`${x.toFixed(1)},${y.toFixed(1)}`);
    }
    points.push(`${width},${height}`);
    return `<polygon points="${points.join(' ')}" fill="${fills[i]}" opacity="${opacity[i]}"/>`;
  }).join('') + `<circle cx="${width * (0.3 + random() * 0.4)}" cy="${height * 0.34}" r="${Math.min(width, height) * 0.09}" fill="${light}" opacity=".92"/>`;
}

function nightCity(random, width, height, [deep, mid, light]) {
  let out = '';
  let x = 0;
  while (x < width) {
    const w = width * (0.06 + random() * 0.08);
    const h = height * (0.25 + random() * 0.4);
    out += `<rect x="${x.toFixed(1)}" y="${(height - h).toFixed(1)}" width="${w.toFixed(1)}" height="${h.toFixed(1)}" fill="${deep}" opacity="${0.7 + random() * 0.3}"/>`;
    for (let wy = height - h + 10; wy < height - 8; wy += 14) {
      for (let wx = x + 6; wx < x + w - 6; wx += 12) {
        if (random() > 0.62) out += `<rect x="${wx.toFixed(1)}" y="${wy.toFixed(1)}" width="5" height="7" fill="${light}" opacity=".85"/>`;
      }
    }
    x += w + 2;
  }
  return out + `<rect y="${height * 0.78}" width="${width}" height="${height * 0.22}" fill="${mid}" opacity=".25"/>`;
}

function seaside(random, width, height, [deep, mid, light]) {
  const horizon = height * (0.5 + random() * 0.08);
  let out = `<rect y="${horizon}" width="${width}" height="${height - horizon}" fill="${deep}" opacity=".7"/>`;
  out += `<circle cx="${width * 0.5}" cy="${horizon - height * 0.04}" r="${height * 0.1}" fill="${light}"/>`;
  for (let i = 0; i < 7; i++) {
    const y = horizon + (i + 1) * ((height - horizon) / 8);
    const w = width * (0.12 + (i / 7) * 0.5);
    out += `<rect x="${(width - w) / 2}" y="${y}" width="${w}" height="3" rx="1.5" fill="${light}" opacity="${0.55 - i * 0.05}"/>`;
  }
  return out + `<rect y="${horizon - 1}" width="${width}" height="2" fill="${mid}" opacity=".6"/>`;
}

function corridor(random, width, height, [deep, mid, light]) {
  const cx = width * 0.5;
  const cy = height * 0.46;
  let out = `<polygon points="0,0 ${cx - 40},${cy - 50} ${cx - 40},${cy + 50} 0,${height}" fill="${deep}" opacity=".9"/>`;
  out += `<polygon points="${width},0 ${cx + 40},${cy - 50} ${cx + 40},${cy + 50} ${width},${height}" fill="${deep}" opacity=".9"/>`;
  out += `<rect x="${cx - 40}" y="${cy - 50}" width="80" height="100" fill="${light}" opacity=".9"/>`;
  out += `<polygon points="0,${height} ${cx - 40},${cy + 50} ${cx + 40},${cy + 50} ${width},${height}" fill="${mid}" opacity=".4"/>`;
  return out;
}

const SCENES = [hills, nightCity, seaside, corridor];

function picture(width, height, seed) {
  const random = rng(seed);
  const palette = PALETTES[seed % PALETTES.length];
  const [deep, mid, light] = palette;
  const draw = SCENES[Math.floor(rng(seed * 31 + 11)() * SCENES.length)];
  const sky = `<defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="${deep}"/><stop offset="1" stop-color="${mid}"/></linearGradient></defs>`;
  return svg(width, height, `${sky}<rect width="${width}" height="${height}" fill="url(#g)"/>${draw(random, width, height, palette)}`);
}

function avatar(seed) {
  const [deep, mid, light] = PALETTES[seed % PALETTES.length];
  const random = rng(seed * 7 + 3);
  const shape = Math.floor(random() * 3);
  const art = shape === 0
    ? `<circle cx="64" cy="52" r="22" fill="${light}"/><ellipse cx="64" cy="118" rx="42" ry="34" fill="${light}"/>`
    : shape === 1
      ? `<circle cx="64" cy="64" r="30" fill="${light}" opacity=".9"/><circle cx="86" cy="50" r="10" fill="${mid}"/>`
      : `<polygon points="64,26 104,98 24,98" fill="${light}" opacity=".9"/>`;
  return svg(128, 128, `<defs><linearGradient id="a" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${mid}"/><stop offset="1" stop-color="${deep}"/></linearGradient></defs><rect width="128" height="128" fill="url(#a)"/>${art}`);
}

const FACES = {
  笑哭: { mouth: 'M20 36 Q32 52 44 36 Z', eyes: 'closed', tears: true },
  微笑: { mouth: 'M20 38 Q32 50 44 38', eyes: 'open' },
  捂脸: { mouth: 'M22 42 L42 42', eyes: 'closed' },
  赞: { thumb: true },
  爱心: { heart: true },
  玫瑰: { rose: true },
};

function emoji(name) {
  const face = FACES[name] || FACES['微笑'];
  if (face.heart) return svg(64, 64, '<path d="M32 54 C6 36 8 14 22 12 C28 11 31 15 32 18 C33 15 36 11 42 12 C56 14 58 36 32 54Z" fill="#e5484d"/>');
  if (face.thumb) return svg(64, 64, '<rect width="64" height="64" rx="14" fill="#f5b83d"/><path d="M22 30 L30 12 Q36 12 36 20 L34 28 L48 28 Q54 28 52 35 L49 48 Q47 52 43 52 L22 52 Z" fill="#fff"/>');
  if (face.rose) return svg(64, 64, '<path d="M32 60 L32 34" stroke="#3f8f4a" stroke-width="4"/><circle cx="32" cy="22" r="16" fill="#d6455d"/><path d="M24 22 Q32 10 40 22 Q32 30 24 22Z" fill="#a82d45"/>');
  const eyes = face.eyes === 'closed'
    ? '<path d="M16 24 Q22 18 28 24 M36 24 Q42 18 48 24" stroke="#5a3b00" stroke-width="3" fill="none" stroke-linecap="round"/>'
    : '<circle cx="23" cy="24" r="3.5" fill="#5a3b00"/><circle cx="41" cy="24" r="3.5" fill="#5a3b00"/>';
  const mouth = face.mouth.endsWith('Z')
    ? `<path d="${face.mouth}" fill="#5a3b00"/>`
    : `<path d="${face.mouth}" stroke="#5a3b00" stroke-width="3" fill="none" stroke-linecap="round"/>`;
  const tears = face.tears ? '<path d="M12 30 Q8 38 14 40 Q18 36 12 30Z M52 30 Q56 38 50 40 Q46 36 52 30Z" fill="#5fb6f0"/>' : '';
  return svg(64, 64, `<circle cx="32" cy="32" r="30" fill="#f7c948"/>${eyes}${mouth}${tears}`);
}

const SIZES = { pic: [900, 1200], wide: [1280, 720], cover: [320, 180] };

/** Returns SVG text for a media name such as `av-3`, `pic-2`, `wide-5`, `cover-12` or `emoji-笑哭`, or null. */
export function renderMedia(name) {
  const [kind, ...rest] = name.split('-');
  const key = rest.join('-');
  if (kind === 'av') return avatar(hash(key));
  if (kind === 'emoji') return emoji(key);
  const size = SIZES[kind];
  if (size) return picture(size[0], size[1], hash(`${kind}${key}`));
  return null;
}

export const mediaUrl = (base, name) => `${base}/media/${encodeURIComponent(name)}.svg`;
