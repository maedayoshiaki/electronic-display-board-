export const maxFrames = 96;
export const defaultDuration = 500;
export const minDuration = 1;
export const maxDuration = 60_000;
export const amber = 0xffc052;
export const minFaceZoom = 25;
export const maxFaceZoom = 100;
export const faceSourceSize = 256;
export const maxFaceSourceBytes = 210_000;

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

function validFace(face, pixelCount) {
  return face && typeof face.source === 'string' && face.source.startsWith('iVBORw0KGgo') &&
    validInteger(face.source.length, 32, Math.ceil(maxFaceSourceBytes / 3) * 4) &&
    validInteger(face.zoomPercent, minFaceZoom, maxFaceZoom) &&
    face.overrides && typeof face.overrides === 'object' && !Array.isArray(face.overrides) &&
    Object.entries(face.overrides).every(([index, pixel]) =>
      String(Number(index)) === index && validInteger(Number(index), 0, pixelCount - 1) &&
      validInteger(pixel, 0, 0xffffff));
}

export function decodeProject(text) {
  const value = JSON.parse(text);
  const frames = validGrid(value) ? [frame(value)] : value?.frames;
  if (!Array.isArray(frames) || frames.length === 0 || frames.length > maxFrames ||
      !frames.every(item => item && validGrid(item.grid) &&
        item.grid.width === frames[0].grid.width && item.grid.height === frames[0].grid.height &&
        validInteger(item.milliseconds, minDuration, maxDuration) &&
        (item.face == null || validFace(item.face, item.grid.pixels.length)))) {
    throw new Error('グリッド、フレーム、または表示時間のデータが正しくありません。');
  }
  return frames.map(item => {
    const next = frame({
      width: item.grid.width, height: item.grid.height, pixels: item.grid.pixels,
    }, item.milliseconds);
    if (item.face) next.face = item.face;
    return next;
  });
}

export function encodeProject(frames) {
  const first = frames[0];
  return JSON.stringify(frames.length === 1 && first.milliseconds === defaultDuration && !first.face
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

export function applyPixelEdits(item, edited) {
  if (!item.face) return { ...item, grid: edited };
  const overrides = { ...item.face.overrides };
  for (const [index, pixel] of edited.pixels.entries()) {
    if (pixel !== item.grid.pixels[index]) overrides[index] = pixel;
  }
  return { ...item, grid: edited, face: { ...item.face, overrides } };
}

export function brushOffsets(diameter) {
  const size = Math.max(1, Math.min(15, diameter));
  const first = -Math.floor((size - 1) / 2);
  const center = 1 - size % 2;
  const cells = [];
  for (let y = first; y < first + size; y++) {
    for (let x = first; x < first + size; x++) {
      const dx = 2 * x - center, dy = 2 * y - center;
      if (dx * dx + dy * dy <= size * size) cells.push({ x, y });
    }
  }
  return cells;
}

export function drawLine(grid, start, end, color, diameter = 1) {
  const brush = brushOffsets(diameter);
  let { x, y } = start;
  const dx = Math.abs(end.x - x);
  const dy = -Math.abs(end.y - y);
  const stepX = x < end.x ? 1 : -1;
  const stepY = y < end.y ? 1 : -1;
  let error = dx + dy;
  while (true) {
    for (const offset of brush) {
      const column = x + offset.x, row = y + offset.y;
      if (column >= 0 && column < grid.width && row >= 0 && row < grid.height) {
        grid.pixels[row * grid.width + column] = color;
      }
    }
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

export function scrollFrames(stamp, width, height, speed, direction = 'left') {
  const horizontal = direction === 'left' || direction === 'right';
  const forward = direction === 'right' || direction === 'down';
  const viewportLength = horizontal ? width : height;
  const textLength = horizontal ? stamp.width : stamp.height;
  const distance = viewportLength + textLength - 1;
  const minimumScrollMilliseconds = 50;
  const minimumStep = Math.ceil(speed * minimumScrollMilliseconds / 1000);
  const steps = Math.max(1, Math.min(maxFrames - 1, Math.floor(distance / minimumStep)));
  return Array.from({ length: steps + 1 }, (_, index) => {
    const offset = Math.floor(index * distance / steps);
    const position = forward ? 1 - textLength + offset : viewportLength - 1 - offset;
    const x = horizontal ? position : Math.floor((width - stamp.width) / 2);
    const y = horizontal ? Math.floor((height - stamp.height) / 2) : position;
    const startX = Math.max(0, -x), endX = Math.min(stamp.width, width - x);
    const startY = Math.max(0, -y), endY = Math.min(stamp.height, height - y);
    const target = grid(width, height);
    for (let row = startY; row < endY; row++) {
      for (let col = startX; col < endX; col++) {
        target.pixels[(y + row) * width + x + col] = stamp.pixels[row * stamp.width + col];
      }
    }
    const delta = Math.floor((index + 1) * distance / steps) - offset;
    return frame(target, index === steps ? 300 : Math.max(minimumScrollMilliseconds, Math.round(1000 * delta / speed)));
  });
}

export function squareSelection(start, end, width, height) {
  const left = end.x < start.x;
  const up = end.y < start.y;
  const side = Math.min(Math.max(Math.abs(end.x - start.x), Math.abs(end.y - start.y)),
    left ? start.x : width - start.x, up ? start.y : height - start.y);
  return side < 4 ? null : {
    x: (start.x - (left ? side : 0)) / width, y: (start.y - (up ? side : 0)) / height,
    width: side / width, height: side / height,
  };
}

export function pixelRegion(region, width, height) {
  const side = Math.max(1, Math.min(width, height, Math.round(Math.min(region.width * width, region.height * height))));
  const x = Math.round((region.x + region.width / 2) * width - side / 2);
  const y = Math.round((region.y + region.height / 2) * height - side / 2);
  return {
    x: Math.min(width - side, Math.max(0, x)), y: Math.min(height - side, Math.max(0, y)),
    width: side, height: side,
  };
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
