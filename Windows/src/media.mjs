import { frame, grid, maxDuration, maxFrames } from './model.mjs';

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

function sourceGrid(source, sourceWidth, sourceHeight, width, height) {
  const target = canvas(width, height);
  const context = target.getContext('2d', { alpha: false, willReadFrequently: true });
  const scale = Math.min(width / sourceWidth, height / sourceHeight);
  const newWidth = Math.max(1, Math.round(sourceWidth * scale));
  const newHeight = Math.max(1, Math.round(sourceHeight * scale));
  context.imageSmoothingEnabled = scale < 1;
  context.imageSmoothingQuality = 'high';
  context.drawImage(source, Math.floor((width - newWidth) / 2), Math.floor((height - newHeight) / 2),
    newWidth, newHeight);
  const { data } = context.getImageData(0, 0, width, height);
  const result = grid(width, height);
  for (let index = 0; index < result.pixels.length; index++) {
    result.pixels[index] = (data[index * 4] << 16) | (data[index * 4 + 1] << 8) | data[index * 4 + 2];
  }
  return result;
}

export async function loadImage(file, width, height) {
  const image = await createImageBitmap(file);
  try {
    return sourceGrid(image, image.width, image.height, width, height);
  } finally {
    image.close();
  }
}

export function textGrid(text, width, height, size, rgb) {
  const value = text.trim().slice(0, 256);
  if (!value) return null;
  const rows = value.split(/\r\n|[\r\n\u2028\u2029]/);
  const target = canvas(width, height);
  const context = target.getContext('2d', { willReadFrequently: true });
  for (let pixels = Math.min(size, height); pixels >= 1; pixels--) {
    context.font = `700 ${pixels}px "Yu Gothic", Meiryo, "Hiragino Sans", sans-serif`;
    const metrics = rows.map(row => context.measureText(row));
    const widths = metrics.map(metric =>
      Math.ceil(metric.actualBoundingBoxLeft) + Math.ceil(metric.actualBoundingBoxRight));
    const visible = widths.map((value, index) => value > 0 ? index : -1).filter(index => index >= 0);
    if (!visible.length) return null;
    const rowHeight = Math.ceil(pixels * 1.18);
    const top = Math.min(...visible.map(index => index * rowHeight - Math.ceil(metrics[index].actualBoundingBoxAscent)));
    const bottom = Math.max(...visible.map(index => index * rowHeight + Math.ceil(metrics[index].actualBoundingBoxDescent)));
    const actualWidth = Math.max(...widths);
    const actualHeight = bottom - top;
    if (actualWidth < 1 || actualHeight < 1 || actualWidth > width || actualHeight > height) continue;
    context.clearRect(0, 0, width, height);
    for (const index of visible) {
      const x = Math.floor((actualWidth - widths[index]) / 2) + Math.ceil(metrics[index].actualBoundingBoxLeft);
      context.fillText(rows[index], x, index * rowHeight - top);
    }
    const alpha = context.getImageData(0, 0, actualWidth, actualHeight).data;
    const result = grid(actualWidth, actualHeight);
    for (let index = 0; index < result.pixels.length; index++) {
      if (alpha[index * 4 + 3] >= 103) result.pixels[index] = rgb;
    }
    if (result.pixels.some(Boolean)) return result;
  }
  return null;
}

const boundedDuration = milliseconds => Math.min(maxDuration, Math.max(50, Math.round(milliseconds)));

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

export function readMirroredFrame(video) {
  if (video.readyState < HTMLMediaElement.HAVE_CURRENT_DATA || !video.videoWidth || !video.videoHeight) return null;
  return sourceGrid(video, video.videoWidth, video.videoHeight, 64, 64);
}
