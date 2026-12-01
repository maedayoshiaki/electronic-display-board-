// Web Bluetooth transport for the board's Nordic UART Service.
export const uartService = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
const receiveCharacteristic = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
const notifyCharacteristic = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
export const bluetoothChunk = 180;
const smallChunk = 20;
const lost = () => new Error('Bluetooth接続が切断されました。もう一度操作してください。');

// Turns a UTF-8 byte stream into lines with the same semantics as the USB reader.
export function createLineReader(limit = 8192) {
  const decoder = new TextDecoder();
  let pending = '';
  let failure;
  let wake;
  return {
    push(bytes) {
      pending += decoder.decode(bytes, { stream: true });
      if (pending.length > limit) pending = pending.slice(-limit);
      wake?.();
    },
    fail(error) {
      failure ??= error;
      wake?.();
    },
    clear() {
      pending = '';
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
}

// Splits a packet into BLE writes. Write-without-response is tried first; when the
// stack rejects it, the same chunk is retried with response, then in 20-byte pieces.
export function createChunkWriter(characteristic, chunkSize = bluetoothChunk) {
  let mode = characteristic.properties?.writeWithoutResponse === false ? 'response' : 'fast';
  async function put(chunk) {
    if (mode === 'fast') {
      try {
        await characteristic.writeValueWithoutResponse(chunk);
        return;
      } catch {
        mode = 'response';
      }
    }
    if (mode === 'response') {
      try {
        await characteristic.writeValueWithResponse(chunk);
        return;
      } catch (error) {
        if (chunk.length <= smallChunk) throw error;
        mode = 'small';
      }
    }
    for (let offset = 0; offset < chunk.length; offset += smallChunk) {
      await characteristic.writeValueWithResponse(chunk.subarray(offset, offset + smallChunk));
    }
  }
  return async (packet, isCancelled = () => false) => {
    for (let offset = 0; offset < packet.length; offset += chunkSize) {
      if (isCancelled()) return;
      await put(packet.subarray(offset, offset + chunkSize));
    }
  };
}

export async function requestBoard() {
  if (!navigator.bluetooth) throw new Error('このPCではBluetoothを使えません。');
  return navigator.bluetooth.requestDevice({
    filters: [{ services: [uartService] }, { namePrefix: 'LED64-' }],
    optionalServices: [uartService],
  });
}

const sessions = new WeakMap();

function within(promise, milliseconds, message, onTimeout = () => {}) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => {
        onTimeout();
        reject(new Error(message));
      }, milliseconds);
    }),
  ]).finally(() => clearTimeout(timer));
}

function sessionFor(device) {
  let session = sessions.get(device);
  if (session) return session;
  session = { queue: Promise.resolve(), reader: createLineReader() };
  sessions.set(device, session);
  device.addEventListener('gattserverdisconnected', () => {
    session.ready = undefined;
    session.reader.fail(lost());
  });
  return session;
}

async function open(device, session) {
  if (session.ready && device.gatt.connected) return session.ready;
  session.ready = (async () => {
    let server;
    try {
      server = await within(device.gatt.connect(), 15000,
        '掲示板にBluetoothで接続できませんでした。電源を入れ、PCの近くで試してください。',
        () => device.gatt.disconnect());
    } catch (error) {
      if (error.name === 'NetworkError' || error.name === 'NotFoundError') {
        throw new Error('掲示板にBluetoothで接続できませんでした。電源を入れ、PCの近くで試してください。',
          { cause: error });
      }
      throw error;
    }
    let service;
    try {
      service = await server.getPrimaryService(uartService);
    } catch (error) {
      device.gatt.disconnect();
      throw new Error('選んだ機器には掲示板のBluetooth受信機能がありません。', { cause: error });
    }
    const rx = await service.getCharacteristic(receiveCharacteristic);
    const tx = await service.getCharacteristic(notifyCharacteristic);
    const reader = createLineReader();
    tx.addEventListener('characteristicvaluechanged', event => {
      if (session.reader !== reader) return;
      const { buffer, byteOffset, byteLength } = event.target.value;
      reader.push(new Uint8Array(buffer, byteOffset, byteLength));
    });
    session.reader = reader;
    await tx.startNotifications();
    session.write = createChunkWriter(rx);
  })().catch(error => {
    session.ready = undefined;
    throw error;
  });
  return session.ready;
}

export function isConnected(device) {
  return !!device?.gatt?.connected && !!sessions.get(device)?.ready;
}

export function disconnectBoard(device) {
  if (device?.gatt?.connected) device.gatt.disconnect();
}

// Runs one transfer over the shared GATT connection, reconnecting when it dropped.
export function withBluetooth(device, transfer) {
  const session = sessionFor(device);
  const run = session.queue.then(async () => {
    await open(device, session);
    const { reader, write } = session;
    reader.clear();
    const link = {
      kind: 'bluetooth',
      connectTimeout: 10000,
      pingInterval: 1000,
      replyTimeout: 20000,
      async write(packet) {
        let cancelled = false;
        try {
          await within(write(packet, () => cancelled), 30000, 'Bluetoothでの送信が時間内に完了しませんでした。',
            () => { cancelled = true; });
        } catch (error) {
          if (!device.gatt.connected) throw lost();
          throw error;
        }
      },
      readLine: timeout => reader.readLine(timeout),
    };
    return transfer(link);
  });
  session.queue = run.catch(() => {});
  return run;
}
