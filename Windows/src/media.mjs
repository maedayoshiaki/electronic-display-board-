import {
  faceSourceSize, frame, grid, maxDuration, maxFaceSourceBytes, maxFrames, minDuration,
  minFaceZoom, pixelRegion, scrollFrames,
} from './model.mjs';

const wordSegments = new Intl.Segmenter('ja', { granularity: 'word' });
const graphemeSegments = new Intl.Segmenter('ja');

function canvas(width, height) {
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  return canvas;
}

export function paintGrid(target, grid) {
  target.width = grid.width;
  target.height = grid.height;
  const context = target.getContext('2d', { alpha: false });
  const image = context.createImageData(grid.width, grid.height);
  for (const [index, rgb] of grid.pixels.entries()) {
    image.data[index * 4] = (rgb >> 16) & 255;
    image.data[index * 4 + 1] = (rgb >> 8) & 255;
    image.data[index * 4 + 2] = rgb & 255;
    image.data[index * 4 + 3] = 255;
  }
  context.putImageData(image, 0, 0);
}

function sourceGrid(source, sourceWidth, sourceHeight, width, height, region) {
  const sourceRect = region ? pixelRegion(region, sourceWidth, sourceHeight)
    : { x: 0, y: 0, width: sourceWidth, height: sourceHeight };
  return rasterGrid(source, sourceRect, width, height);
}

function rasterGrid(source, sourceRect, width, height) {
  const target = canvas(width, height);
  const context = target.getContext('2d', { alpha: false, willReadFrequently: true });
  const scale = Math.min(width / sourceRect.width, height / sourceRect.height);
  const newWidth = Math.max(1, Math.round(sourceRect.width * scale));
  const newHeight = Math.max(1, Math.round(sourceRect.height * scale));
  context.imageSmoothingEnabled = scale < 1;
  context.imageSmoothingQuality = 'high';
  context.drawImage(source, sourceRect.x, sourceRect.y, sourceRect.width, sourceRect.height,
    Math.floor((width - newWidth) / 2), Math.floor((height - newHeight) / 2), newWidth, newHeight);
  const { data } = context.getImageData(0, 0, width, height);
  const result = grid(width, height);
  for (let index = 0; index < result.pixels.length; index++) {
    result.pixels[index] = (data[index * 4] << 16) | (data[index * 4 + 1] << 8) | data[index * 4 + 2];
  }
  return result;
}

export async function renderFace(item, zoomPercent, width = item.grid.width, height = item.grid.height) {
  const bytes = Uint8Array.from(atob(item.face.source), char => char.charCodeAt(0));
  const header = new DataView(bytes.buffer);
  if (bytes.length < 24 || bytes.length > maxFaceSourceBytes ||
      header.getUint32(16) !== faceSourceSize || header.getUint32(20) !== faceSourceSize) {
    throw new Error('位置合わせ用の画像が正しくありません。');
  }
  const image = await createImageBitmap(new Blob([bytes], { type: 'image/png' }));
  try {
    const span = Math.round(faceSourceSize * minFaceZoom / zoomPercent);
    const margin = faceSourceSize - span;
    const target = rasterGrid(image, {
      x: Math.floor(margin / 2), y: Math.round(margin * 0.4), width: span, height: span,
    }, width, height);
    const overrides = {};
    for (const [index, pixel] of Object.entries(item.face.overrides)) {
      const x = Number(index) % item.grid.width;
      const y = Math.floor(Number(index) / item.grid.width);
      if (x < width && y < height) {
        const destination = y * width + x;
        overrides[destination] = pixel;
        target.pixels[destination] = pixel;
      }
    }
    return { ...item, grid: target, face: { ...item.face, zoomPercent, overrides } };
  } finally {
    image.close();
  }
}

export async function loadImage(file, width, height) {
  const image = await createImageBitmap(file);
  try {
    return sourceGrid(image, image.width, image.height, width, height);
  } finally {
    image.close();
  }
}

function wrappedRows(row, width, measure) {
  const lines = [];
  const fits = text => Math.ceil(measure.measureText(text).width) <= width;
  let line = '';
  for (const { segment: word } of wordSegments.segment(row)) {
    if (line && !fits(line + word)) {
      lines.push(line.trimEnd());
      line = '';
    }
    if (!line && !word.trim()) continue;
    if (fits(word)) {
      line += word;
      continue;
    }
    for (const { segment: glyph } of graphemeSegments.segment(word)) {
      if (line && !fits(line + glyph)) {
        lines.push(line);
        line = '';
      }
      line += glyph;
    }
  }
  lines.push(line.trimEnd());
  return lines;
}

// Dot fonts are drawn at their design size, where every stroke is one whole LED, and are
// enlarged only by whole multiples. `gap` is the blank rows between lines. The files and
// licenses are in src/fonts.
export const dotFonts = Object.freeze({
  dot16: { family: 'DotGothic16', file: 'fonts/DotGothic16-Regular.ttf', size: 16, gap: 0 },
  dot12: { family: 'PixelMplus12', file: 'fonts/PixelMplus12-Regular.ttf', size: 12, gap: 1 },
});
// Pixels per dot when a dot font is rasterized before it is reduced to LEDs.
const dotSupersample = 4;
const dotPhases = new Map();
const loadedFonts = new Set();
let fontLoading;

// Loads the dot fonts once. A font that fails to load falls back to the outline font.
export function loadDotFonts() {
  fontLoading ??= Promise.all(Object.entries(dotFonts).map(async ([name, font]) => {
    try {
      const face = new FontFace(font.family, `url(${font.file})`);
      document.fonts.add(await face.load());
      loadedFonts.add(name);
    } catch (error) {
      console.warn(`Could not load ${font.family}`, error);
    }
  }));
  return fontLoading;
}

export const dotFontLoaded = name => loadedFonts.has(name);

// Draws the rows in one font. Returns the grid, undefined when the text does not fit or
// leaves no lit pixel, or null when there is nothing to draw.
function drawText(paragraphs, width, height, font, rowHeight, rgb, wrap, threshold) {
  const measure = canvas(1, 1).getContext('2d');
  measure.font = font;
  const rows = wrap ? paragraphs.flatMap(row => wrappedRows(row, width, measure)) : paragraphs;
  const metrics = rows.map(row => measure.measureText(row));
  const widths = metrics.map(metric =>
    Math.ceil(metric.actualBoundingBoxLeft) + Math.ceil(metric.actualBoundingBoxRight));
  const visible = widths.map((value, index) => value > 0 ? index : -1).filter(index => index >= 0);
  if (!visible.length) return null;
  const top = Math.min(...visible.map(index => index * rowHeight - Math.ceil(metrics[index].actualBoundingBoxAscent)));
  const bottom = Math.max(...visible.map(index => index * rowHeight + Math.ceil(metrics[index].actualBoundingBoxDescent)));
  const actualWidth = Math.max(...widths);
  const actualHeight = bottom - top;
  if (actualWidth < 1 || actualHeight < 1 || actualWidth > width || actualHeight > height) return undefined;
  const context = canvas(actualWidth, actualHeight).getContext('2d', { willReadFrequently: true });
  context.font = font;
  for (const index of visible) {
    const x = Math.floor((actualWidth - widths[index]) / 2) + Math.ceil(metrics[index].actualBoundingBoxLeft);
    context.fillText(rows[index], x, index * rowHeight - top);
  }
  const alpha = context.getImageData(0, 0, actualWidth, actualHeight).data;
  const result = grid(actualWidth, actualHeight);
  for (let index = 0; index < result.pixels.length; index++) {
    if (alpha[index * 4 + 3] >= threshold) result.pixels[index] = rgb;
  }
  return result.pixels.some(Boolean) ? result : undefined;
}

// Coverage of each dot cell whose top left corner is at (phaseX, phaseY) on the supersampled canvas.
function dotCoverage(alpha, canvasWidth, canvasHeight, phaseX, phaseY) {
  const s = dotSupersample;
  const columns = Math.floor((canvasWidth - phaseX) / s);
  const rows = Math.floor((canvasHeight - phaseY) / s);
  const coverage = new Float32Array(columns * rows);
  for (let row = 0; row < rows; row++) {
    for (let column = 0; column < columns; column++) {
      let sum = 0;
      for (let y = 0; y < s; y++) {
        const start = ((phaseY + row * s + y) * canvasWidth + phaseX + column * s) * 4 + 3;
        for (let x = 0; x < s; x++) sum += alpha[start + x * 4];
      }
      coverage[row * columns + column] = sum / (s * s * 255);
    }
  }
  return { coverage, columns, rows };
}

// Draws text in a dot font so that each of its dots becomes exactly one LED. Chromium places
// glyphs on whole pixels, which can split a dot between two pixels at the design size, so the
// text is drawn larger and each dot cell is lit when at least half of it is covered. The cell
// grid's offset is found once per font, as the one that leaves the fewest half-covered cells.
function drawDotText(paragraphs, width, height, name, rgb, wrap) {
  const { family, size, gap } = dotFonts[name];
  const s = dotSupersample;
  const font = `400 ${size * s}px "${family}"`;
  const measure = canvas(1, 1).getContext('2d');
  measure.font = font;
  const rows = wrap ? paragraphs.flatMap(row => wrappedRows(row, width * s, measure)) : paragraphs;
  if (!rows.some(row => row.trim())) return null;
  const advances = rows.map(row => Math.ceil(measure.measureText(row).width / s));
  const widest = Math.max(...advances);
  const lineHeight = size + gap;
  if (widest > width + 2 || rows.length * lineHeight - gap > height + 2) return undefined;
  const ascent = Math.ceil(measure.measureText('国Ag').actualBoundingBoxAscent / s);
  const canvasWidth = (widest + 2) * s;
  const canvasHeight = (rows.length * lineHeight + 2) * s;
  const context = canvas(canvasWidth, canvasHeight).getContext('2d', { willReadFrequently: true });
  context.font = font;
  rows.forEach((row, index) => {
    context.fillText(row, (1 + Math.floor((widest - advances[index]) / 2)) * s, (1 + index * lineHeight + ascent) * s);
  });
  const alpha = context.getImageData(0, 0, canvasWidth, canvasHeight).data;
  if (!dotPhases.has(name)) {
    let best;
    for (let phaseY = 0; phaseY < s; phaseY++) {
      for (let phaseX = 0; phaseX < s; phaseX++) {
        const { coverage } = dotCoverage(alpha, canvasWidth, canvasHeight, phaseX, phaseY);
        const unclear = coverage.reduce((count, value) => count + (value > 0.2 && value < 0.8 ? 1 : 0), 0);
        if (!best || unclear < best.unclear) best = { phaseX, phaseY, unclear };
      }
    }
    dotPhases.set(name, best);
  }
  const { phaseX, phaseY } = dotPhases.get(name);
  const { coverage, columns, rows: cellRows } = dotCoverage(alpha, canvasWidth, canvasHeight, phaseX, phaseY);
  let left = columns, right = -1, top = cellRows, bottom = -1;
  for (let row = 0; row < cellRows; row++) {
    for (let column = 0; column < columns; column++) {
      if (coverage[row * columns + column] < 0.5) continue;
      left = Math.min(left, column);
      right = Math.max(right, column);
      top = Math.min(top, row);
      bottom = Math.max(bottom, row);
    }
  }
  if (right < 0) return undefined;
  const result = grid(right - left + 1, bottom - top + 1);
  if (result.width > width || result.height > height) return undefined;
  for (let row = top; row <= bottom; row++) {
    for (let column = left; column <= right; column++) {
      if (coverage[row * columns + column] >= 0.5) result.pixels[(row - top) * result.width + column - left] = rgb;
    }
  }
  return result;
}

function enlarge(source, scale) {
  if (scale === 1) return source;
  const result = grid(source.width * scale, source.height * scale);
  for (let y = 0; y < result.height; y++) {
    for (let x = 0; x < result.width; x++) {
      result.pixels[y * result.width + x] = source.pixels[Math.floor(y / scale) * source.width + Math.floor(x / scale)];
    }
  }
  return result;
}

// Renders text no larger than `size` pixels. `font` is 'outline' (Yu Gothic, any size) or a
// key of dotFonts, which is drawn at its design size times the largest whole factor that fits.
export function textGrid(text, width, height, size, rgb, wrap = false, font = 'outline') {
  const value = text.trim().slice(0, 256);
  if (!value) return null;
  const paragraphs = value.split(/\r\n|[\r\n\u2028\u2029]/);
  if (Object.hasOwn(dotFonts, font) && dotFontLoaded(font)) {
    const design = dotFonts[font].size;
    for (let scale = Math.max(1, Math.floor(size / design)); scale >= 1; scale--) {
      const drawn = drawDotText(paragraphs, Math.floor(width / scale), Math.floor(height / scale), font, rgb, wrap);
      if (drawn === null) return null;
      if (drawn) return enlarge(drawn, scale);
    }
    return null;
  }
  for (let pixels = Math.min(size, wrap ? width : height); pixels >= 1; pixels--) {
    const drawn = drawText(paragraphs, width, height, `700 ${pixels}px "Yu Gothic", Meiryo, "Hiragino Sans", sans-serif`,
      Math.ceil(pixels * 1.18), rgb, wrap, 103);
    if (drawn === null) return null;
    if (drawn) return drawn;
  }
  return null;
}

export function scrollingText(text, width, height, size, color, speed, direction, font = 'outline') {
  const horizontal = direction === 'left' || direction === 'right';
  const words = horizontal
    ? textGrid(text.replace(/\r\n|[\r\n\u2028\u2029]/g, ' '), 32_768, height, size, color, false, font)
    : textGrid(text, width, 32_768, size, color, true, font);
  return words ? scrollFrames(words, width, height, speed, direction) : null;
}

const boundedDuration = milliseconds => Math.min(maxDuration, Math.max(minDuration, Math.round(milliseconds)));

async function loadGif(file, width, height) {
  const decoder = new ImageDecoder({ data: await file.arrayBuffer(), type: 'image/gif', preferAnimation: true });
  try {
    await decoder.tracks.ready;
    const count = decoder.tracks.selectedTrack?.frameCount;
    if (!count) throw new Error('GIFからフレームを読み込めませんでした。');
    const groups = Math.min(count, maxFrames);
    const frames = [];
    for (let group = 0; group < groups; group++) {
      const start = Math.floor(group * count / groups);
      const end = Math.floor((group + 1) * count / groups);
      let grid;
      let duration = 0;
      for (let index = start; index < end; index++) {
        const { image } = await decoder.decode({ frameIndex: index });
        try {
          if (index === start) grid = sourceGrid(image, image.displayWidth, image.displayHeight, width, height);
          duration += image.duration > 0 ? image.duration / 1000 : 100;
        } finally {
          image.close();
        }
      }
      if (duration > maxDuration) throw new Error('GIFのフレームの表示時間が長すぎます。');
      frames.push(frame(grid, boundedDuration(duration)));
    }
    return frames;
  } finally {
    decoder.close();
  }
}

function videoEvent(video, name) {
  return new Promise((resolve, reject) => {
    function finish(callback) {
      clearTimeout(timer);
      video.removeEventListener(name, loaded);
      video.removeEventListener('error', failed);
      callback();
    }
    const loaded = () => finish(resolve);
    const failed = () => finish(() => reject(new Error('動画を読み込めません。MP4 (H.264) または WebM をお試しください。')));
    const timer = setTimeout(failed, 15000);
    video.addEventListener(name, loaded, { once: true });
    video.addEventListener('error', failed, { once: true });
  });
}

async function loadVideo(file, width, height) {
  const video = document.createElement('video');
  video.preload = 'auto';
  video.muted = true;
  const url = URL.createObjectURL(file);
  try {
    const metadata = videoEvent(video, 'loadedmetadata');
    video.src = url;
    await metadata;
    const seconds = video.duration;
    const count = Math.min(maxFrames, Math.max(1, Math.ceil(seconds * 8)));
    if (!Number.isFinite(seconds) || seconds <= 0 || !video.videoWidth || !video.videoHeight ||
        seconds * 1000 > maxFrames * maxDuration) {
      throw new Error('対応する長さの映像トラックが見つかりません。');
    }
    const frames = [];
    const interval = seconds / count;
    for (let index = 0; index < count; index++) {
      const seeked = videoEvent(video, 'seeked');
      video.currentTime = (index + 0.5) * interval;
      await seeked;
      frames.push(frame(sourceGrid(video, video.videoWidth, video.videoHeight, width, height),
        boundedDuration(interval * 1000)));
    }
    return frames;
  } finally {
    video.removeAttribute('src');
    video.load();
    URL.revokeObjectURL(url);
  }
}

export async function loadMedia(file, width, height) {
  return /\.gif$/i.test(file.name) || file.type === 'image/gif'
    ? loadGif(file, width, height) : loadVideo(file, width, height);
}

export function readMirroredFrame(video, region) {
  if (video.readyState < HTMLMediaElement.HAVE_CURRENT_DATA || !video.videoWidth || !video.videoHeight) return null;
  return sourceGrid(video, video.videoWidth, video.videoHeight, 64, 64, region);
}
