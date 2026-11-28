import assert from 'node:assert/strict';
import test from 'node:test';
import {
  decodeProject, drawLine, encodeProject, frame, frameIndexAt, grid, resizeGrid, rgbTestFrame, stampGrid,
} from '../src/model.mjs';
import { checksum, packMirrorPixels, packPixels, sendFrames, sendMirror } from '../src/serial.mjs';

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
  await sendMirror(link, 64, 'RGB', () => screen, controller.signal, () => controller.abort());
  assert.deepEqual(sequence, ['PING', 'START', 'FRAME', 'STOP']);
});
