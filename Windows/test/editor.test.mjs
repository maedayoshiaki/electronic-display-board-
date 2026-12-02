import assert from 'node:assert/strict';
import test from 'node:test';
import {
  applyPixelEdits, decodeProject, drawLine, encodeProject, frame, frameIndexAt, grid, pixelRegion,
  resizeGrid, rgbTestFrame, scrollFrames, squareSelection, stampGrid,
} from '../src/model.mjs';
import {
  checksum, compressFrame, mirrorDelay, packMirrorPixels, packPixels, sendFrames, sendMirror,
} from '../src/serial.mjs';

test('opens old static JSON and round-trips animations with Mac-compatible timing', () => {
  const still = grid(64, 64);
  still.pixels[0] = 0xffc052;
  const onOff = [frame(still, 600), frame(grid(64, 64), 250)];
  assert.deepEqual(decodeProject(JSON.stringify(still)), [frame(still)]);
  assert.deepEqual(decodeProject(encodeProject(onOff)), onOff);
  assert.equal(frameIndexAt(onOff, 599), 0);
  assert.equal(frameIndexAt(onOff, 600), 1);
  assert.equal(frameIndexAt(onOff, 850), 0);
  assert.throws(() => decodeProject(JSON.stringify({ frames: [frame(still), frame(grid(32, 32))] })));
});

test('fills diagonal gaps and retains drawing while resizing or placing a clipped stamp', () => {
  const drawing = grid(5, 5);
  drawLine(drawing, { x: 0, y: 0 }, { x: 4, y: 4 }, 0xff0000);
  assert.equal(drawing.pixels.filter(Boolean).length, 5);
  const smaller = resizeGrid(drawing, 4, 4);
  const dot = grid(1, 1);
  dot.pixels[0] = 0x0000ff;
  const stamped = stampGrid(smaller, dot, 4, 2);
  assert.equal(stamped.pixels[3 + 2 * 4], 0x0000ff);
  assert.equal(stamped.pixels.filter(Boolean).length, 5);
  assert.equal(smaller.pixels.filter(Boolean).length, 4);
});

test('draws and erases thicker strokes without writing outside the grid', () => {
  const drawing = grid(9, 9);
  drawLine(drawing, { x: 0, y: 0 }, { x: 5, y: 5 }, 0xff0000, 5);
  assert.equal(drawing.pixels.length, 81);
  assert.ok(drawing.pixels.every(pixel => pixel === 0xff0000 || pixel === 0));
  assert.equal(drawing.pixels[9 * 4 + 6], 0xff0000);
  assert.equal(drawing.pixels[9 * 3 + 7], 0);
  drawLine(drawing, { x: 5, y: 5 }, { x: 5, y: 5 }, 0, 2);
  assert.deepEqual([5 + 5 * 9, 6 + 5 * 9, 5 + 6 * 9, 6 + 6 * 9].map(i => drawing.pixels[i]), [0, 0, 0, 0]);
});

test('retains an editable face and pixel overrides in a single-frame project', () => {
  const base = grid(4, 4);
  base.pixels[0] = 0xffffff;
  const source = 'iVBORw0KGgoAAAANSUhEUgAAAQAAAAEAAQAAAAB0CZXLAAAAH0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAAAAvg0hAAAB8Wch7gAAAABJRU5ErkJggg==';
  const photo = { ...frame(base), face: { source, zoomPercent: 80, overrides: {} } };
  const edited = grid(4, 4);
  edited.pixels[2] = 0xff0000;
  const changed = applyPixelEdits(photo, edited);
  assert.deepEqual(changed.face.overrides, { 0: 0, 2: 0xff0000 });
  assert.deepEqual(decodeProject(encodeProject([changed])), [changed]);
  assert.throws(() => decodeProject(encodeProject([{ ...changed, face: { ...changed.face, zoomPercent: 0 } }])));
});

test('scrolls text across both edges at the chosen speed while keeping the panel frame limit', () => {
  const text = { width: 3, height: 1, pixels: [0xff0000, 0x00ff00, 0x0000ff] };
  const slow = scrollFrames(text, 5, 3, 12);
  const fast = scrollFrames(text, 5, 3, 40);
  assert.deepEqual(slow[0].grid.pixels.slice(5, 10), [0, 0, 0, 0, 0xff0000]);
  assert.deepEqual(slow.at(-2).grid.pixels.slice(5, 10), [0x0000ff, 0, 0, 0, 0]);
  assert.ok(slow.at(-1).grid.pixels.every(pixel => pixel === 0));
  const duration = frames => frames.reduce((total, item) => total + item.milliseconds, 0);
  assert.ok(duration(slow) > duration(fast));
  const long = scrollFrames({ width: 2400, height: 1, pixels: Array(2400).fill(0xffffff) }, 64, 64, 24);
  assert.equal(long.length, 96);
  assert.deepEqual(decodeProject(encodeProject(long)), long);
});

test('moves text in all four directions without changing glyph orientation', () => {
  const text = { width: 2, height: 3, pixels: [1, 2, 3, 0, 4, 5] };
  const directions = [
    ['left', 5 + 2 * 6, 1, 3],
    ['right', 2 * 6, 2, 3],
    ['up', 2 + 6 * 6, 1, 4],
    ['down', 2, 4, 4],
  ];
  const centered = stampGrid(grid(6, 7), text, 2, 2);
  for (const [direction, firstLit, color, centeredAt] of directions) {
    const frames = scrollFrames(text, 6, 7, 12, direction);
    assert.equal(frames[0].grid.pixels.findIndex(Boolean), firstLit, direction);
    assert.equal(frames[0].grid.pixels[firstLit], color, direction);
    assert.deepEqual(frames[centeredAt].grid, centered, direction);
    assert.ok(frames.at(-1).grid.pixels.every(pixel => pixel === 0), direction);
  }
  const long = scrollFrames({ width: 1, height: 2400, pixels: Array(2400).fill(1) }, 64, 64, 24, 'up');
  assert.equal(long.length, 96);
  assert.deepEqual(decodeProject(encodeProject(long)), long);
});

test('selects a square in either direction and maps it to the captured pixels', () => {
  const start = { x: 130, y: 70 }, end = { x: 90, y: 30 };
  for (const region of [squareSelection(start, end, 200, 100), squareSelection(end, start, 200, 100)]) {
    assert.deepEqual(pixelRegion(region, 1000, 500), { x: 450, y: 150, width: 200, height: 200 });
  }
  const clipped = squareSelection({ x: 180, y: 10 }, { x: 260, y: -70 }, 200, 100);
  assert.deepEqual(pixelRegion(clipped, 200, 100), { x: 180, y: 0, width: 10, height: 10 });
  assert.equal(squareSelection(start, start, 200, 100), null);
});

test('sends 1 ms and 25 ms frames only after the receiver confirms the new timing range', async () => {
  const animation = [frame(grid(64, 64), 1), frame(grid(64, 64), 25)];
  assert.deepEqual(decodeProject(encodeProject(animation)), animation);
  for (const fastReceiver of [true, false]) {
    let reply;
    const commands = [];
    const sentDurations = [];
    const link = {
      async write(packet) {
        const head = new TextDecoder().decode(packet.slice(0, packet.indexOf(10)));
        const [, command, duration] = head.split(' ');
        commands.push(command);
        if (command === 'FRAME') sentDurations.push(Number(duration));
        const replies = {
          PING: 'READY 64 64 STILL',
          TIMING: fastReceiver ? 'TIMING 1 60000' : 'ERROR COMMAND',
          COLOR: 'COLOR 24 12 RLE',
          BEGIN: 'OPEN',
          FRAME: `STORED ${sentDurations.length}`,
          COMMIT: 'OK 2',
        };
        reply = `LED64/2 ${replies[command]}`;
      },
      async readLine() { return reply; },
    };
    if (fastReceiver) {
      await sendFrames(link, animation, 64, 'RGB');
      assert.deepEqual(sentDurations, [1, 25]);
      assert.deepEqual(commands, ['PING', 'TIMING', 'COLOR', 'BEGIN', 'FRAME', 'FRAME', 'COMMIT']);
    } else {
      await assert.rejects(sendFrames(link, animation, 64, 'RGB'), /プログラムを更新/);
      assert.deepEqual(commands, ['PING', 'TIMING']);
    }
  }
});

test('stopping during a frame finishes its packet without committing the draft', async () => {
  const controller = new AbortController();
  const commands = [];
  let reply;
  const link = {
    async write(packet) {
      const newline = packet.indexOf(10);
      const command = new TextDecoder().decode(packet.slice(0, newline)).split(' ')[1];
      commands.push(command);
      if (command === 'FRAME') {
        assert.equal(packet.length - newline - 1, 8192);
        controller.abort();
      }
      reply = 'LED64/2 ' + ({
        PING: 'READY 64 64 PLAYING 2', COLOR: 'ERROR COMMAND', BEGIN: 'OPEN', FRAME: 'STORED 1',
      }[command]);
    },
    async readLine() { return reply; },
  };
  const animation = [frame(grid(64, 64)), frame(grid(64, 64))];
  const options = { signal: controller.signal, willCommit() { assert.fail('Saving began after cancellation'); } };
  await assert.rejects(sendFrames(link, animation, 64, 'RGB', undefined, options), { name: 'AbortError' });
  assert.deepEqual(commands, ['PING', 'COLOR', 'BEGIN', 'FRAME']);
});

test('a still enters the saving phase immediately before sending its complete payload', async () => {
  const controller = new AbortController();
  let reply;
  let saving = false;
  const link = {
    async write(packet) {
      const newline = packet.indexOf(10);
      const [, command, crc] = new TextDecoder().decode(packet.slice(0, newline)).split(' ');
      if (command === 'PING') {
        assert.equal(saving, false);
        reply = 'LED64/1 READY 64 64 EMPTY';
      } else {
        assert.equal(command, 'FRAME');
        assert.equal(saving, true);
        assert.equal(packet.length - newline - 1, 12288);
        reply = `LED64/1 OK ${crc}`;
      }
    },
    async readLine() { return reply; },
  };
  await sendFrames(link, [frame(grid(64, 64))], 64, 'RGB', undefined, {
    signal: controller.signal,
    willCommit() { saving = true; },
  });
  assert.equal(saving, true);
});

test('sends the legacy RGB frame and the RGB565 blink sequence accepted by the firmware', async () => {
  assert.equal(checksum(new TextEncoder().encode('123456789')), 'CBF43926');
  const red = grid(64, 64);
  red.pixels[0] = 0xff0000;
  const blank = grid(64, 64);
  assert.deepEqual([...packPixels(red, false).slice(0, 3)], [255, 0, 0]);
  assert.deepEqual([...packPixels(red, true).slice(0, 2)], [0, 248]);
  for (const animated of [false, true]) {
    const version = animated ? 'LED64/2' : 'LED64/1';
    let reply;
    let count = 0;
    let committed = false;
    const link = {
      async write(packet) {
        const newline = packet.indexOf(10);
        const [prefix, command, first, second] = new TextDecoder().decode(packet.slice(0, newline)).split(' ');
        assert.equal(prefix, version);
        let response;
        switch (command) {
          case 'PING': response = 'READY 64 64 STILL'; break;
          case 'COLOR': response = 'ERROR COMMAND'; break;
          case 'BEGIN':
            assert.equal(first, '2');
            response = 'OPEN';
            break;
          case 'FRAME': {
            const payload = packet.slice(newline + 1);
            assert.equal(payload.length, 4096 * (animated ? 2 : 3));
            assert.equal(checksum(payload), animated ? second : first);
            if (animated) assert.equal(first, count === 0 ? '600' : '250');
            count++;
            response = animated ? `STORED ${count}` : `OK ${first}`;
            break;
          }
          case 'COMMIT':
            assert.equal(count, 2);
            committed = true;
            response = 'OK 2';
            break;
          default: assert.fail(command);
        }
        reply = `${version} ${response}`;
      },
      async readLine() { const value = reply; reply = null; return value; },
    };
    const frames = animated ? [frame(red, 600), frame(blank, 250)] : [frame(red)];
    await sendFrames(link, frames, 64, 'RGB');
    assert.equal(count, frames.length);
    assert.equal(committed, animated);
  }
});

test('sends 24-bit animations and full brightness to a receiver that accepts them', async () => {
  const shade = grid(64, 64);
  shade.pixels[0] = 0x0a0b0c;
  assert.deepEqual([...packPixels(shade, true, 'RGB', true).slice(0, 3)], [10, 11, 12]);
  assert.deepEqual([...packPixels(shade, true, 'BGR', true).slice(0, 3)], [12, 11, 10]);
  for (const trueColor of [true, false]) {
    const commands = [];
    const payloads = [];
    let reply;
    const link = {
      async write(packet) {
        const newline = packet.indexOf(10);
        const line = new TextDecoder().decode(packet.slice(0, newline));
        const command = line.split(' ')[1];
        commands.push(line);
        if (command === 'FRAME') payloads.push(packet.slice(newline + 1));
        reply = 'LED64/2 ' + ({
          PING: 'READY 64 64 STILL', COLOR: trueColor ? 'COLOR 24 12' : 'ERROR COMMAND', BEGIN: 'OPEN',
          FRAME: `STORED ${payloads.length}`, COMMIT: 'OK 2',
        }[command]);
      },
      async readLine() { return reply; },
    };
    const animation = [frame(shade, 100), frame(grid(64, 64), 100)];
    if (trueColor) {
      await sendFrames(link, animation, 255, 'RGB');
      assert.ok(commands.includes('LED64/2 BEGIN 2 255 0 24'));
      assert.deepEqual(payloads.map(bytes => bytes.length), [12288, 12288]);
      assert.deepEqual(payloads[0], packPixels(shade, true, 'RGB', true));
    } else {
      await assert.rejects(sendFrames(link, animation, 255, 'RGB'), /受信用プログラムを更新/);
      assert.deepEqual(commands, ['LED64/2 PING', 'LED64/2 COLOR']);
    }
  }
  await assert.rejects(sendFrames({}, [frame(shade)], 256, 'RGB'), /明るさ/);
  await assert.rejects(sendFrames({}, [frame(shade)], 7, 'RGB'), /明るさ/);
});

test('compresses RGB888 frames into runs and keeps busy frames raw', () => {
  const blank = packPixels(grid(64, 64), true, 'RGB', true);
  assert.deepEqual([...compressFrame(blank)], [255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0,
    255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0,
    255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 16, 0, 0, 0]);
  const text = grid(64, 64);
  for (let x = 10; x < 20; x++) text.pixels[30 * 64 + x] = 0x123456;
  text.pixels[63 * 64 + 63] = 0xfedcba;
  const runs = compressFrame(packPixels(text, true, 'RGB', true));
  const decoded = [];
  for (let offset = 0; offset < runs.length; offset += 4) {
    assert.ok(runs[offset] >= 1);
    for (let count = 0; count < runs[offset]; count++) {
      decoded.push((runs[offset + 1] << 16) | (runs[offset + 2] << 8) | runs[offset + 3]);
    }
  }
  assert.deepEqual(decoded, text.pixels);
  const noise = grid(64, 64);
  noise.pixels = noise.pixels.map((_, index) => (index * 2654435761) & 0xffffff);
  const raw = packPixels(noise, true, 'RGB', true);
  assert.equal(compressFrame(raw), raw);
});

test('sends run-length frames with their size when the receiver reads them', async () => {
  const commands = [];
  const payloads = [];
  let reply;
  const link = {
    async write(packet) {
      const newline = packet.indexOf(10);
      const line = new TextDecoder().decode(packet.slice(0, newline));
      const command = line.split(' ')[1];
      commands.push(line);
      if (command === 'FRAME') payloads.push(packet.slice(newline + 1));
      reply = 'LED64/2 ' + ({
        PING: 'READY 64 64 STILL', COLOR: 'COLOR 24 12 RLE', BEGIN: 'OPEN',
        FRAME: `STORED ${payloads.length}`, COMMIT: 'OK 2',
      }[command]);
    },
    async readLine() { return reply; },
  };
  const noise = grid(64, 64);
  noise.pixels = noise.pixels.map((_, index) => (index * 2654435761) & 0xffffff);
  await sendFrames(link, [frame(grid(64, 64), 100), frame(noise, 100)], 64, 'RGB');
  assert.equal(payloads[0].length, 68);
  assert.equal(commands[3], `LED64/2 FRAME 100 ${checksum(payloads[0])} 68`);
  assert.equal(payloads[1].length, 12288);
  assert.equal(commands[4], `LED64/2 FRAME 100 ${checksum(payloads[1])} 12288`);
});

test('explains that an older receiver needs an update for brightness above 50 %', async () => {
  let reply;
  const link = {
    async write(packet) {
      const command = new TextDecoder().decode(packet.slice(0, packet.indexOf(10))).split(' ')[1];
      reply = command === 'PING' ? 'LED64/1 READY 64 64 EMPTY' : 'LED64/1 ERROR COMMAND';
    },
    async readLine() { return reply; },
  };
  await assert.rejects(sendFrames(link, [frame(grid(64, 64))], 200, 'RGB'), /50%より上げる/);
  await assert.rejects(sendFrames(link, [frame(grid(64, 64))], 100, 'RGB'), /制御基板の応答/);
});

test('corrects each physical channel order for both USB frame formats', () => {
  const desired = grid(3, 1);
  desired.pixels.splice(0, 3, 0xff0000, 0x00ff00, 0x0000ff);
  for (const order of ['RGB', 'RBG', 'GRB', 'GBR', 'BRG', 'BGR']) {
    for (const animated of [false, true]) {
      const bytes = packPixels(desired, animated, order);
      const actual = desired.pixels.map((_, index) => {
        const offset = index * (animated ? 2 : 3);
        const rgb565 = bytes[offset] | (bytes[offset + 1] << 8);
        const physical = animated
          ? [rgb565 & 0xf800, rgb565 & 0x07e0, rgb565 & 31]
          : bytes.slice(offset, offset + 3);
        return ['R', 'G', 'B'].reduce((rgb, color, lane) =>
          rgb | (physical[order.indexOf(color)] ? 255 << (16 - lane * 8) : 0), 0);
      });
      assert.deepEqual(actual, desired.pixels, `${order}, animated=${animated}`);
    }
  }
  assert.deepEqual([...packPixels({ pixels: [0x5abfff] }, false, 'BGR')], [255, 191, 90]);
});

test('creates a 64 × 64 color test with pure red, green and blue from the left', () => {
  const { grid: sample } = rgbTestFrame();
  assert.equal(sample.width, 64);
  assert.equal(sample.height, 64);
  assert.deepEqual([10, 28, 50].map(x => sample.pixels[32 * 64 + x]), [0xff0000, 0x00ff00, 0x0000ff]);
  assert.equal(sample.pixels[32 * 64 + 22], 0);
});

test('starts mirrored frames every 100 ms and sends at once after a slow frame', () => {
  assert.equal(mirrorDelay(1000, 1030), 70);
  assert.equal(mirrorDelay(1000, 1100), 0);
  assert.equal(mirrorDelay(1000, 1250), 0);
});

test('streams a packed screen frame and stops without saving to flash', async () => {
  const screen = grid(64, 64);
  screen.pixels.fill(0xff0000);
  const compressed = packMirrorPixels(screen);
  assert.deepEqual([...compressed.slice(0, 2)], [255, 224]);
  assert.equal([...compressed].filter((_, index) => index % 2 === 0).reduce((sum, count) => sum + count), 4096);
  assert.deepEqual([...packMirrorPixels(screen, 'BGR').slice(0, 2)], [255, 3]);
  const controller = new AbortController();
  const sequence = [];
  let reply;
  const link = {
    async write(packet) {
      const end = packet.indexOf(10);
      const [version, command, size, crc] = new TextDecoder().decode(packet.slice(0, end)).split(' ');
      assert.equal(version, 'LED64/3');
      sequence.push(command);
      switch (command) {
        case 'PING': reply = 'READY 64 64 STREAM'; break;
        case 'START': reply = 'OPEN'; break;
        case 'FRAME':
          assert.equal(Number(size), compressed.length);
          assert.equal(crc, checksum(compressed));
          assert.deepEqual(packet.slice(end + 1), compressed);
          reply = `SHOWN ${crc}`;
          break;
        case 'STOP': reply = 'STOPPED'; break;
        default: assert.fail(command);
      }
    },
    async readLine() { return `LED64/3 ${reply}`; },
  };
  const shown = [];
  await sendMirror(link, 64, 'RGB', () => screen, controller.signal, () => controller.abort(), time => shown.push(time));
  assert.deepEqual(sequence, ['PING', 'START', 'FRAME', 'STOP']);
  assert.equal(shown.length, 1);
  assert.equal(typeof shown[0], 'number');
});
