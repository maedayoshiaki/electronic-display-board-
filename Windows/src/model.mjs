export const maxFrames = 96;
export const defaultDuration = 500;
export const maxDuration = 60_000;
export const amber = 0xffc052;

export function grid(width, height) {
  return { width, height, pixels: Array(width * height).fill(0) };
}

export function frame(grid, milliseconds = defaultDuration) {
  return { grid, milliseconds };
}

export function rgbTestFrame() {
  const sample = grid(64, 64);
  for (const [column, color] of [0xff0000, 0x00ff00, 0x0000ff].entries()) {
    const left = 5 + column * 19;
    for (let row = 24; row < 40; row++) {
      sample.pixels.fill(color, row * 64 + left, row * 64 + left + 16);
    }
  }
  return frame(sample);
}

export const validInteger = (value, min, max) =>
  Number.isInteger(value) && value >= min && value <= max;

export function validSize(width, height) {
  return validInteger(width, 1, 256) && validInteger(height, 1, 128);
}

function validGrid(grid) {
  return grid && validSize(grid.width, grid.height) && Array.isArray(grid.pixels) &&
    grid.pixels.length === grid.width * grid.height &&
    grid.pixels.every(pixel => validInteger(pixel, 0, 0xffffff));
}

export function decodeProject(text) {
  const value = JSON.parse(text);
  const frames = validGrid(value) ? [frame(value)] : value?.frames;
  if (!Array.isArray(frames) || frames.length === 0 || frames.length > maxFrames ||
      !frames.every(item => item && validGrid(item.grid) &&
        item.grid.width === frames[0].grid.width && item.grid.height === frames[0].grid.height &&
        validInteger(item.milliseconds, 50, maxDuration))) {
    throw new Error('グリッド、フレーム数、または表示時間が正しくありません。');
  }
  return frames.map(item => frame({
    width: item.grid.width, height: item.grid.height, pixels: item.grid.pixels,
  }, item.milliseconds));
}

export function encodeProject(frames) {
  const first = frames[0];
  return JSON.stringify(frames.length === 1 && first.milliseconds === defaultDuration
    ? first.grid : { frames });
}

export function resizeGrid(old, width, height) {
  const result = grid(width, height);
  for (let y = 0; y < Math.min(height, old.height); y++) {
    for (let x = 0; x < Math.min(width, old.width); x++) {
      result.pixels[y * width + x] = old.pixels[y * old.width + x];
    }
  }
  return result;
}

export function drawLine(grid, start, end, color) {
  let { x, y } = start;
  const dx = Math.abs(end.x - x);
  const dy = -Math.abs(end.y - y);
  const stepX = x < end.x ? 1 : -1;
  const stepY = y < end.y ? 1 : -1;
  let error = dx + dy;
  while (true) {
    grid.pixels[y * grid.width + x] = color;
    if (x === end.x && y === end.y) return;
    const twice = 2 * error;
    if (twice >= dy) {
      error += dy;
      x += stepX;
    }
    if (twice <= dx) {
      error += dx;
      y += stepY;
    }
  }
}

export function stampGrid(target, stamp, x, y) {
  const result = { ...target, pixels: target.pixels.slice() };
  const left = Math.max(0, Math.min(x, target.width - stamp.width));
  const top = Math.max(0, Math.min(y, target.height - stamp.height));
  for (let row = 0; row < Math.min(stamp.height, target.height); row++) {
    for (let col = 0; col < Math.min(stamp.width, target.width); col++) {
      const color = stamp.pixels[row * stamp.width + col];
      if (color) result.pixels[(top + row) * target.width + left + col] = color;
    }
  }
  return result;
}

export function frameIndexAt(frames, elapsed) {
  const total = frames.reduce((sum, item) => sum + item.milliseconds, 0);
  let remainder = Math.max(0, elapsed) % total;
  for (let index = 0; index < frames.length; index++) {
    if (remainder < frames[index].milliseconds) return index;
    remainder -= frames[index].milliseconds;
  }
  return 0;
}
