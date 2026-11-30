const encoder = new TextEncoder();
const channelShifts = Object.freeze({
  RGB: [16, 8, 0],
  RBG: [16, 0, 8],
  GRB: [8, 16, 0],
  GBR: [8, 0, 16],
  BRG: [0, 16, 8],
  BGR: [0, 8, 16],
});

export function checksum(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
    }
  }
  return ((crc ^ 0xffffffff) >>> 0).toString(16).toUpperCase().padStart(8, '0');
}

export function packPixels(grid, animated, order = 'RGB') {
  if (!Object.hasOwn(channelShifts, order)) throw new Error('パネルの色順を選択してください。');
  // The order names the physical colors produced by the board's R, G and B signals.
  const [first, second, third] = channelShifts[order];
  const stride = animated ? 2 : 3;
  const bytes = new Uint8Array(grid.pixels.length * stride);
  for (const [index, rgb] of grid.pixels.entries()) {
    const red = (rgb >> first) & 255;
    const green = (rgb >> second) & 255;
    const blue = (rgb >> third) & 255;
    const offset = index * stride;
    if (animated) {
      const value = ((red >> 3) << 11) | ((green >> 2) << 5) | (blue >> 3);
      bytes[offset] = value;
      bytes[offset + 1] = value >> 8;
    } else {
      bytes[offset] = red;
      bytes[offset + 1] = green;
      bytes[offset + 2] = blue;
    }
  }
  return bytes;
}

function checkError(line, version) {
  if (!line?.startsWith(`${version} ERROR `)) return;
  const errors = {
    PANEL: '制御基板がLEDパネルを初期化できませんでした。',
    STORAGE: '制御基板で表示を保存できませんでした。',
    CHECKSUM: '受信内容にずれがありました。もう一度書き込んでください。',
    TIMEOUT: '制御基板への送信が時間内に完了しませんでした。',
  };
  throw new Error(errors[line.split(' ').at(-1)] ?? `制御基板の応答: ${line}`, { cause: line });
}

async function connect(link, version, signal) {
  const deadline = performance.now() + 5000;
  let ready = false;
  while (!ready && performance.now() < deadline) {
    signal?.throwIfAborted();
    await link.write(encoder.encode(`${version} PING\n`));
    const replyDeadline = Math.min(deadline, performance.now() + 450);
    while (!ready && performance.now() < replyDeadline) {
      const line = await link.readLine(replyDeadline - performance.now());
      signal?.throwIfAborted();
      if (line === null) break;
      if (line.startsWith(`${version} READY 64 64 `)) ready = true;
      if (line.endsWith('ERROR PANEL') || line.endsWith('ERROR STORAGE')) checkError(line, version);
    }
  }
  signal?.throwIfAborted();
  if (!ready) {
    const errors = {
      'LED64/1': '掲示板から応答がありません。USBポートとファームウェアを確認してください。',
      'LED64/2': '動画・点滅用の受信用プログラムから応答がありません。USBポートとファームウェアを確認してください。',
      'LED64/3': '画面ミラーリングに対応したファームウェアから応答がありません。USBポートとファームウェアを確認してください。',
    };
    throw new Error(errors[version]);
  }

  return async (command, expected, payload = new Uint8Array()) => {
    const header = encoder.encode(`${version} ${command}\n`);
    const packet = new Uint8Array(header.length + payload.length);
    packet.set(header);
    packet.set(payload, header.length);
    await link.write(packet);
    const end = performance.now() + 5000;
    while (performance.now() < end) {
      const line = await link.readLine(end - performance.now());
      if (line === null) break;
      if (line === `${version} ${expected}`) return;
      checkError(line, version);
    }
    throw new Error(version === 'LED64/3'
      ? '掲示板から映像転送の応答が届きませんでした。'
      : '基板から保存完了の応答が届きませんでした。');
  };
}

export async function sendFrames(
  link, frames, brightness, order, progress = () => {}, { signal, willCommit = () => {} } = {},
) {
  const animated = frames.length > 1;
  const version = animated ? 'LED64/2' : 'LED64/1';
  if (!Object.hasOwn(channelShifts, order)) throw new Error('パネルの色順を選択してください。');
  const exchange = await connect(link, version, signal);
  const beginSaving = () => {
    signal?.throwIfAborted();
    willCommit();
  };
  signal?.throwIfAborted();
  if (!animated) {
    const bytes = packPixels(frames[0].grid, false, order);
    const crc = checksum(bytes);
    // The legacy receiver saves the still as soon as the full payload arrives.
    beginSaving();
    await exchange(`FRAME ${crc} ${brightness} 0`, `OK ${crc}`, bytes);
    return;
  }
  if (frames.some(item => item.milliseconds < 50)) {
    try {
      await exchange('TIMING', 'TIMING 1 60000');
    } catch (error) {
      if (error.cause === 'LED64/2 ERROR COMMAND') {
        throw new Error('50 ms未満のフレームを送るには、ESP32-LEDPROの受信用プログラムを更新してください。');
      }
      throw error;
    }
  }
  signal?.throwIfAborted();
  await exchange(`BEGIN ${frames.length} ${brightness} 0`, 'OPEN');
  for (const [index, item] of frames.entries()) {
    signal?.throwIfAborted();
    const bytes = packPixels(item.grid, true, order);
    await exchange(`FRAME ${item.milliseconds} ${checksum(bytes)}`, `STORED ${index + 1}`, bytes);
    progress(index + 1, frames.length);
  }
  beginSaving();
  await exchange('COMMIT', `OK ${frames.length}`);
}

export function packMirrorPixels(grid, order = 'RGB') {
  const [r, g, b] = channelShifts[order];
  const pixels = Uint8Array.from(grid.pixels, value =>
    (value >> r & 0xe0) | (value >> g >> 3 & 0x1c) | (value >> b >> 6 & 3));
  const encoded = [];
  for (let index = 0; index < pixels.length;) {
    const value = pixels[index];
    let count = 1;
    while (count < 255 && index + count < pixels.length && pixels[index + count] === value) count++;
    encoded.push(count, value);
    index += count;
  }
  return encoded.length < pixels.length ? Uint8Array.from(encoded) : pixels;
}

export async function sendMirror(link, brightness, order, readFrame, signal, onReady) {
  if (!Object.hasOwn(channelShifts, order)) throw new Error('パネルの色順を選択してください。');
  const exchange = await connect(link, 'LED64/3');
  signal.throwIfAborted();
  try {
    await exchange(`START ${brightness} 0`, 'OPEN');
    while (!signal.aborted) {
      const grid = readFrame();
      if (!grid) throw new Error('共有画面の映像を取得できませんでした。');
      const pixels = packMirrorPixels(grid, order);
      const crc = checksum(pixels);
      await exchange(`FRAME ${pixels.length} ${crc}`, `SHOWN ${crc}`, pixels);
      if (onReady) {
        onReady();
        onReady = undefined;
      }
      if (!signal.aborted) await new Promise(resolve => setTimeout(resolve, 90));
    }
  } finally {
    await exchange('STOP', 'STOPPED').catch(() => {});
  }
}

export function writePanel(port, frames, brightness, order, progress, options) {
  options?.signal?.throwIfAborted();
  return withPort(port, link => sendFrames(link, frames, brightness, order, progress, options));
}

export function mirrorPanel(port, brightness, order, readFrame, signal, onReady) {
  return withPort(port, link => sendMirror(link, brightness, order, readFrame, signal, onReady));
}

async function withPort(port, transfer) {
  await port.open({ baudRate: 115200, bufferSize: 16384 });
  const reader = port.readable.getReader();
  const writer = port.writable.getWriter();
  const decoder = new TextDecoder();
  let pending = '';
  let failure;
  let wake;
  const receive = (async () => {
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        pending += decoder.decode(value, { stream: true });
        if (pending.length > 8192) pending = pending.slice(-8192);
        wake?.();
      }
    } catch (error) {
      failure = error;
    } finally {
      failure ??= new Error('USB接続が切断されました。');
      wake?.();
    }
  })();

  const link = {
    async write(packet) {
      let timer;
      try {
        await Promise.race([
          writer.write(packet),
          new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('USBへの送信が時間内に完了しませんでした。')), 6000);
          }),
        ]);
      } finally {
        clearTimeout(timer);
      }
    },
    async readLine(timeout) {
      const deadline = performance.now() + timeout;
      while (true) {
        const newline = pending.indexOf('\n');
        if (newline >= 0) {
          const line = pending.slice(0, newline).replace(/\r$/, '');
          pending = pending.slice(newline + 1);
          return line;
        }
        if (failure) throw failure;
        const remaining = deadline - performance.now();
        if (remaining <= 0) return null;
        await new Promise(resolve => {
          const timer = setTimeout(resolve, remaining);
          wake = () => { clearTimeout(timer); resolve(); };
        });
        wake = undefined;
      }
    },
  };

  try {
    await transfer(link);
  } finally {
    await reader.cancel().catch(() => {});
    await receive;
    reader.releaseLock();
    writer.releaseLock();
    await port.close().catch(() => {});
  }
}
