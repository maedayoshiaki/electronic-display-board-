const encoder = new TextEncoder();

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

export function packPixels(grid, animated) {
  if (!animated) return Uint8Array.from(grid.pixels.flatMap(rgb => [rgb >> 16, rgb >> 8, rgb]));
  const bytes = new Uint8Array(grid.pixels.length * 2);
  for (const [index, rgb] of grid.pixels.entries()) {
    const value = ((rgb >> 8) & 0xf800) | ((rgb >> 5) & 0x07e0) | ((rgb >> 3) & 0x001f);
    bytes[index * 2] = value;
    bytes[index * 2 + 1] = value >> 8;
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
  throw new Error(errors[line.split(' ').at(-1)] ?? `制御基板の応答: ${line}`);
}

export async function sendFrames(link, frames, brightness, swapGreenBlue, progress = () => {}) {
  const animated = frames.length > 1;
  const version = animated ? 'LED64/2' : 'LED64/1';
  const swap = swapGreenBlue ? 1 : 0;
  const deadline = performance.now() + 5000;
  let ready = false;
  while (!ready && performance.now() < deadline) {
    await link.write(encoder.encode(`${version} PING\n`));
    const replyDeadline = Math.min(deadline, performance.now() + 450);
    while (!ready && performance.now() < replyDeadline) {
      const line = await link.readLine(replyDeadline - performance.now());
      if (line === null) break;
      if (line.startsWith(`${version} READY 64 64 `)) ready = true;
      if (line.endsWith('ERROR PANEL') || line.endsWith('ERROR STORAGE')) checkError(line, version);
    }
  }
  if (!ready) {
    throw new Error(animated
      ? '動画・点滅用の受信用プログラムから応答がありません。USBポートとファームウェアを確認してください。'
      : '掲示板から応答がありません。USBポートとファームウェアを確認してください。');
  }

  async function exchange(command, expected, payload = new Uint8Array()) {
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
    throw new Error('基板から保存完了の応答が届きませんでした。');
  }

  if (!animated) {
    const bytes = packPixels(frames[0].grid, false);
    const crc = checksum(bytes);
    await exchange(`FRAME ${crc} ${brightness} ${swap}`, `OK ${crc}`, bytes);
    return;
  }
  await exchange(`BEGIN ${frames.length} ${brightness} ${swap}`, 'OPEN');
  for (const [index, item] of frames.entries()) {
    const bytes = packPixels(item.grid, true);
    await exchange(`FRAME ${item.milliseconds} ${checksum(bytes)}`, `STORED ${index + 1}`, bytes);
    progress(index + 1, frames.length);
  }
  await exchange('COMMIT', `OK ${frames.length}`);
}

export async function writePanel(port, frames, brightness, swap, progress) {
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
    await sendFrames(link, frames, brightness, swap, progress);
  } finally {
    await reader.cancel().catch(() => {});
    await receive;
    reader.releaseLock();
    writer.releaseLock();
    await port.close().catch(() => {});
  }
}
