#!/usr/bin/env node
// Renders the brand SVG sources to the PNGs Home Assistant shows (see README.md). For every
// product folder brand/<product>/ that holds an icon.svg:
//
//   icon.svg -> <product>/app/icon.png                256x256 RGBA  (app store icon, as drawn)
//   logo.svg -> <product>/app/logo.png                500x200 RGBA  (app store logo, as drawn)
//   icon.svg -> <product>/integration/icon.png        256x256 RGBA  (trimmed to the ring)
//               <product>/integration/icon@2x.png     512x512 RGBA
//   logo.svg -> <product>/integration/logo.png        trimmed to the ink, 256 px high
//               <product>/integration/logo@2x.png     trimmed to the ink, 512 px high
//
// scripts/sync.sh copies app/ into the app folder and integration/ into
// custom_components/<domain>/brand/ of the product repository; nothing is rendered there.
//
//   node render.mjs           write every PNG
//   node render.mjs --check   render into memory and compare with the committed PNGs: fails on
//                             a missing file, other dimensions or PNG type, or any pixel channel
//                             off by more than 1; reports byte identity. Also applies hassfest's
//                             rules for an integration's brand/ folder and checks the trimming.
//   node render.mjs --census  pixel census of the committed PNGs: every visible pixel must be
//                             Anchor Blue, Spark Orange or a blend of the two (fails otherwise)
import { Resvg } from '@resvg/resvg-js';
import sharp from 'sharp';
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const BLUE = [0x08, 0x83, 0xda], ORANGE = [0xff, 0x9d, 0x0b];

// hassfest's rules for custom_components/<domain>/brand/ (packages/hassfest/hassfest/brand_images.py,
// home-assistant/core 14244dec, 2026-12-08). The catalog review fails on any warning they produce.
const ALLOWED_IMAGES = new Set(['icon.png', 'logo.png', 'icon@2x.png', 'logo@2x.png',
  'dark_icon.png', 'dark_logo.png', 'dark_icon@2x.png', 'dark_logo@2x.png']);
const IMAGE_FALLBACKS = {
  'logo.png': ['icon.png'],
  'icon@2x.png': ['icon.png'],
  'logo@2x.png': ['logo.png', 'icon.png'],
  'dark_icon.png': ['icon.png'],
  'dark_logo.png': ['dark_icon.png', 'logo.png', 'icon.png'],
  'dark_icon@2x.png': ['icon@2x.png', 'icon.png'],
  'dark_logo@2x.png': ['dark_icon@2x.png', 'logo@2x.png', 'logo.png', 'icon.png'],
};
const ICON_SIZE = { 'icon.png': 256, 'icon@2x.png': 512 };
const LOGO_SHORTEST_SIDE = { 'logo.png': [128, 256], 'logo@2x.png': [256, 512] };

const products = readdirSync(HERE, { withFileTypes: true })
  .filter((d) => d.isDirectory() && existsSync(join(HERE, d.name, 'icon.svg')))
  .map((d) => d.name).sort();

const svgOf = (product, file) => readFileSync(join(HERE, product, file), 'utf8');

// Replace the root element's viewBox/width/height (the sources write exactly these three).
function withViewBox(svg, { x, y, w, h }) {
  return svg.replace(/^<svg [^>]*>/, (root) => root
    .replace(/viewBox="[^"]*"/, `viewBox="${x} ${y} ${w} ${h}"`)
    .replace(/width="[^"]*"/, `width="${w}"`)
    .replace(/height="[^"]*"/, `height="${h}"`));
}

function renderSvg(svg, fitTo) {
  // no text in the sources (outlines only), so no fonts are loaded at all
  return new Resvg(svg, { fitTo, font: { loadSystemFonts: false } }).render();
}

// Bounding box of the visible pixels of an SVG in its own units, measured on an 8x render (so
// the edges are multiples of 1/8 unit).
function inkBox(svg) {
  const vb = svg.match(/viewBox="([-\d.]+) ([-\d.]+) ([-\d.]+) ([-\d.]+)"/).slice(1).map(Number);
  const zoom = 8;
  const img = renderSvg(svg, { mode: 'zoom', value: zoom });
  const { width, height, pixels } = img;
  let x0 = width, y0 = height, x1 = -1, y1 = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (pixels[(y * width + x) * 4 + 3] === 0) continue;
      if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y;
    }
  }
  const lo = (px, o) => o + px / zoom;
  const hi = (px, o) => o + (px + 1) / zoom;
  const box = { x: lo(x0, vb[0]), y: lo(y0, vb[1]) };
  box.w = hi(x1, vb[0]) - box.x;
  box.h = hi(y1, vb[1]) - box.y;
  return box;
}

function targets() {
  const list = [];
  for (const p of products) {
    const icon = svgOf(p, 'icon.svg');
    const logo = svgOf(p, 'logo.svg');
    // the trimmed icon: the smallest square around the ink, centred like the 256 canvas (the
    // ring, 7.97..248.03 with its stroke, sets it for every mark that stays inside the ring)
    const ink = inkBox(icon);
    const half = Math.max(128 - ink.x, 128 - ink.y, ink.x + ink.w - 128, ink.y + ink.h - 128);
    const trimmedIcon = withViewBox(icon, { x: 128 - half, y: 128 - half, w: 2 * half, h: 2 * half });
    const trimmedLogo = withViewBox(logo, inkBox(logo));
    list.push(
      { out: `${p}/app/icon.png`, svg: icon, fitTo: { mode: 'width', value: 256 }, size: [256, 256] },
      { out: `${p}/app/logo.png`, svg: logo, fitTo: { mode: 'width', value: 500 }, size: [500, 200] },
      { out: `${p}/integration/icon.png`, svg: trimmedIcon, fitTo: { mode: 'width', value: 256 }, size: [256, 256], trimmed: true },
      { out: `${p}/integration/icon@2x.png`, svg: trimmedIcon, fitTo: { mode: 'width', value: 512 }, size: [512, 512], trimmed: true },
      { out: `${p}/integration/logo.png`, svg: trimmedLogo, fitTo: { mode: 'height', value: 256 }, trimmed: true },
      { out: `${p}/integration/logo@2x.png`, svg: trimmedLogo, fitTo: { mode: 'height', value: 512 }, trimmed: true },
    );
  }
  return list;
}

function render(t) {
  const img = renderSvg(t.svg, t.fitTo);
  if (t.size && (img.width !== t.size[0] || img.height !== t.size[1])) {
    throw new Error(`${t.out}: rendered ${img.width}x${img.height}, expected ${t.size.join('x')}`);
  }
  return img.asPng();
}

// PNG header: signature + IHDR (width, height, bit depth, colour type)
function ihdr(buf) {
  if (buf.length < 33 || buf.readUInt32BE(0) !== 0x89504e47 || buf.toString('latin1', 12, 16) !== 'IHDR') throw new Error('not a PNG');
  return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20), bitDepth: buf[24], colourType: buf[25] };
}

async function rawRGBA(buf) {
  const { data, info } = await sharp(buf).ensureAlpha().raw().toBuffer({ resolveWithObject: true });
  return { data, info };
}

// Trimmed = the first and last row and column each hold a visible pixel.
async function trimProblem(buf) {
  const { data, info } = await rawRGBA(buf);
  const visible = (x, y) => data[(y * info.width + x) * 4 + 3] > 0;
  const row = (y) => [...Array(info.width).keys()].some((x) => visible(x, y));
  const col = (x) => [...Array(info.height).keys()].some((y) => visible(x, y));
  const empty = [['top', row(0)], ['bottom', row(info.height - 1)], ['left', col(0)], ['right', col(info.width - 1)]]
    .filter(([, ok]) => !ok).map(([side]) => side);
  return empty.length ? `empty ${empty.join(', ')} edge (not trimmed)` : null;
}

// The rules of hassfest's brand_images plugin, applied to one integration/ folder.
function brandFolderProblems(dir) {
  const problems = [];
  const files = readdirSync(dir).sort();
  const bytes = Object.fromEntries(files.map((f) => [f, readFileSync(join(dir, f))]));
  for (const f of files) if (!ALLOWED_IMAGES.has(f)) problems.push(`${f} is not a brand image Home Assistant uses`);
  const served = (have, image) => [image, ...(IMAGE_FALLBACKS[image] ?? [])].find((n) => n in have);
  for (const f of files.filter((n) => ALLOWED_IMAGES.has(n))) {
    const { width, height } = ihdr(bytes[f]);
    const base = f.replace(/^dark_/, '');
    if (base in ICON_SIZE) {
      if (width !== ICON_SIZE[base] || height !== ICON_SIZE[base]) problems.push(`${f} is ${width}x${height}, must be ${ICON_SIZE[base]}x${ICON_SIZE[base]}`);
    } else {
      const [lo, hi] = LOGO_SHORTEST_SIDE[base];
      if (Math.min(width, height) < lo || Math.min(width, height) > hi) problems.push(`${f} is ${width}x${height}, shortest side must be ${lo}..${hi}`);
    }
    if (f.includes('@2x') && !(f.replace('@2x', '') in bytes)) problems.push(`${f} without ${f.replace('@2x', '')}`);
    const fallback = (IMAGE_FALLBACKS[f] ?? []).find((n) => n in bytes);
    if (fallback && Buffer.compare(bytes[fallback], bytes[f]) === 0 && !(f.replace('.png', '@2x.png') in bytes)) {
      const remaining = { ...bytes }; delete remaining[f];
      const changes = [...ALLOWED_IMAGES].some((other) => {
        const before = served(bytes, other), after = served(remaining, other);
        return before && after && Buffer.compare(bytes[before], remaining[after]) !== 0;
      });
      if (!changes) problems.push(`${f} is identical to ${fallback}, which is used when ${f} is missing`);
    }
  }
  if (!('icon.png' in bytes)) problems.push('icon.png is missing (required by the catalog)');
  return problems;
}

async function check() {
  let failed = false;
  for (const t of targets()) {
    const fresh = render(t);
    let cur;
    try { cur = readFileSync(join(HERE, t.out)); } catch { console.error(`MISSING  ${t.out}`); failed = true; continue; }
    const a = ihdr(cur), b = ihdr(fresh);
    if (a.width !== b.width || a.height !== b.height || a.bitDepth !== 8 || a.colourType !== 6) {
      console.error(`BAD      ${t.out}: ${a.width}x${a.height} depth ${a.bitDepth} colour type ${a.colourType} (want ${b.width}x${b.height}, 8-bit RGBA = type 6)`);
      failed = true; continue;
    }
    const trim = t.trimmed ? await trimProblem(cur) : null;
    if (trim) { console.error(`UNTRIMMED ${t.out}: ${trim}`); failed = true; continue; }
    if (Buffer.compare(cur, fresh) === 0) { console.log(`ok       ${t.out} ${a.width}x${a.height} RGBA, byte-identical`); continue; }
    const [x, y] = [await rawRGBA(cur), await rawRGBA(fresh)];
    let maxDiff = 0;
    for (let i = 0; i < x.data.length; i++) maxDiff = Math.max(maxDiff, Math.abs(x.data[i] - y.data[i]));
    if (maxDiff > 1) {
      console.error(`DIFFERS  ${t.out}: max channel difference ${maxDiff} (re-run node render.mjs and commit)`);
      failed = true;
    } else console.log(`ok       ${t.out} ${a.width}x${a.height} RGBA, pixels within 1, bytes differ (other renderer build?)`);
  }
  for (const p of products) {
    const problems = brandFolderProblems(join(HERE, p, 'integration'));
    for (const problem of problems) console.error(`BRAND    ${p}/integration/${problem}`);
    if (problems.length) failed = true; else console.log(`ok       ${p}/integration/ passes hassfest's brand image rules`);
  }
  return failed;
}

// Every pixel with alpha > 0 must lie on the RGB segment Spark Orange -> Anchor Blue
// (anti-aliasing only changes alpha; translucent blue over orange blends along the segment).
// Tolerance covers 8-bit premultiplied compositing of up to two layers (a translucent stroke over
// an anti-aliased edge) and the un-premultiplication: 2 + 2 * 255 / alpha (4 for opaque pixels;
// a stray colour such as white or grey is far off the segment).
async function census() {
  let failed = false;
  const seg = BLUE.map((v, i) => v - ORANGE[i]);
  const segLen2 = seg.reduce((s, v) => s + v * v, 0);
  for (const t of targets()) {
    const { data, info } = await rawRGBA(readFileSync(join(HERE, t.out)));
    const c = { transparent: 0, blue: 0, orange: 0, blend: 0, blendOpaque: 0, off: 0, offOpaque: 0, opaque: 0, maxDistOpaque: 0 };
    for (let i = 0; i < info.width * info.height; i++) {
      const a = data[i * 4 + 3];
      if (a === 0) { c.transparent++; continue; }
      const p = [data[i * 4], data[i * 4 + 1], data[i * 4 + 2]];
      const tt = Math.min(1, Math.max(0, p.reduce((s, v, k) => s + (v - ORANGE[k]) * seg[k], 0) / segLen2));
      const dist = Math.hypot(...p.map((v, k) => v - (ORANGE[k] + tt * seg[k])));
      const opaque = a >= 128;
      if (opaque) { c.opaque++; c.maxDistOpaque = Math.max(c.maxDistOpaque, dist); }
      if (dist > 2 + (2 * 255) / a) { c.off++; if (opaque) c.offOpaque++; continue; }
      if (tt >= 0.99) c.blue++; else if (tt <= 0.01) c.orange++; else { c.blend++; if (opaque) c.blendOpaque++; }
    }
    const ok = c.off === 0;
    if (!ok) failed = true;
    console.log(`${ok ? 'ok      ' : 'OFF-HUE '} ${t.out.padEnd(38)} ${info.width}x${info.height}: transparent ${c.transparent}, blue ${c.blue}, orange ${c.orange}, blend ${c.blend} (alpha>=128: ${c.blendOpaque}), off-line ${c.off} (alpha>=128: ${c.offOpaque} of ${c.opaque}, max distance ${c.maxDistOpaque.toFixed(2)})`);
  }
  return failed;
}

const mode = process.argv[2];
let failed = false;
if (mode === '--check') failed = await check();
else if (mode === '--census') failed = await census();
else if (mode === undefined) {
  for (const t of targets()) {
    const png = render(t);
    mkdirSync(dirname(join(HERE, t.out)), { recursive: true });
    writeFileSync(join(HERE, t.out), png);
    const { width, height } = ihdr(png);
    console.log(`wrote    ${t.out} (${width}x${height}, ${png.length} bytes)`);
  }
} else { console.error('usage: node render.mjs [--check | --census]'); process.exit(2); }
process.exit(failed ? 1 : 0);
