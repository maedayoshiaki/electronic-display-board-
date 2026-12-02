const { app, BrowserWindow, desktopCapturer, dialog, ipcMain, net, protocol } = require('electron');
const { randomUUID } = require('node:crypto');
const { readFile, writeFile } = require('node:fs/promises');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { alignFaces } = require('./face-registration.cjs');

const scheme = 'ledboard';
const host = 'editor';
const entry = `${scheme}://${host}/index.html`;
const assets = new Set(['/index.html', '/style.css', '/editor.mjs', '/model.mjs', '/media.mjs', '/serial.mjs', '/presets.mjs',
  '/bluetooth.mjs', '/fonts/DotGothic16-Regular.ttf', '/fonts/PixelMplus12-Regular.ttf']);
const smokeTest = process.argv.includes('--smoke-test');
protocol.registerSchemesAsPrivileged([{ scheme, privileges: { standard: true, secure: true } }]);

function isEditorURL(value) {
  try {
    const url = new URL(value);
    return url.protocol === `${scheme}:` && url.host === host;
  } catch {
    return false;
  }
}

async function start() {
  const window = new BrowserWindow({
    width: 1090, height: 844, minWidth: 780, minHeight: 690, show: !smokeTest,
    autoHideMenuBar: true, backgroundColor: '#f5f7fa',
    webPreferences: {
      partition: smokeTest ? 'editor-smoke' : undefined,
      preload: path.join(__dirname, 'preload.cjs'), sandbox: true, contextIsolation: true,
      nodeIntegration: false, spellcheck: false, backgroundThrottling: false,
    },
  });
  window.removeMenu();
  window.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  window.webContents.on('will-navigate', event => event.preventDefault());

  const browser = window.webContents.session;
  browser.protocol.handle(scheme, request => {
    const url = new URL(request.url);
    if (!isEditorURL(request.url) || request.method !== 'GET' || !assets.has(url.pathname)) {
      return new Response('Not found', { status: 404 });
    }
    return net.fetch(pathToFileURL(path.join(__dirname, url.pathname.slice(1))).href);
  });
  const isWindow = contents => contents === window.webContents && contents.getURL() === entry;
  const allows = (contents, permission, origin) =>
    isWindow(contents) && ['serial', 'bluetooth', 'display-capture'].includes(permission) && isEditorURL(origin);
  browser.setPermissionCheckHandler(allows);
  browser.setPermissionRequestHandler((contents, permission, callback, details) =>
    callback(allows(contents, permission, details.requestingUrl)));

  let selection;
  function sendChoices() {
    if (!selection || window.isDestroyed()) return;
    window.webContents.send('board:port-choices', {
      request: selection.id, ports: [...selection.ports.values()],
    });
  }
  function portEntry(port) {
    return {
      id: port.portId,
      label: [port.portName, port.displayName].filter((value, index, values) =>
        value && values.indexOf(value) === index).join('  ') || 'USBシリアル',
    };
  }
  function finishSelection(id = '') {
    const callback = selection?.callback;
    selection = undefined;
    callback?.(id);
  }
  browser.on('select-serial-port', (event, ports, contents, callback) => {
    event.preventDefault();
    if (!isWindow(contents)) {
      callback('');
      return;
    }
    finishSelection();
    selection = { id: randomUUID(), ports: new Map(), callback };
    for (const port of ports) selection.ports.set(port.portId, portEntry(port));
    sendChoices();
  });
  browser.on('serial-port-added', (_event, port) => {
    if (!selection) return;
    selection.ports.set(port.portId, portEntry(port));
    sendChoices();
  });
  browser.on('serial-port-removed', (_event, port) => {
    if (!selection) return;
    selection.ports.delete(port.portId);
    sendChoices();
  });
  ipcMain.on('board:choose-port', (event, request, id) => {
    if (!isWindow(event.sender) || !selection || selection.id !== request) return;
    if (id === '' || selection.ports.has(id)) finishSelection(id);
  });
  window.on('closed', () => finishSelection());

  // Electron emits this event again with the full list whenever a device is discovered,
  // so one request keeps a single chooser and only the latest callback is answered.
  let bluetoothSelection;
  function finishBluetooth(id = '') {
    const callback = bluetoothSelection?.callback;
    bluetoothSelection = undefined;
    callback?.(id);
  }
  window.webContents.on('select-bluetooth-device', (event, devices, callback) => {
    event.preventDefault();
    if (window.webContents.getURL() !== entry) {
      callback('');
      return;
    }
    bluetoothSelection ??= { id: randomUUID() };
    bluetoothSelection.callback = callback;
    bluetoothSelection.devices = new Map(devices.map(device => [device.deviceId, {
      id: device.deviceId, label: device.deviceName || 'Bluetooth機器',
    }]));
    window.webContents.send('board:bluetooth-choices', {
      request: bluetoothSelection.id, devices: [...bluetoothSelection.devices.values()],
    });
  });
  ipcMain.on('board:choose-bluetooth', (event, request, id) => {
    if (!isWindow(event.sender) || !bluetoothSelection || bluetoothSelection.id !== request) return;
    if (id === '' || bluetoothSelection.devices.has(id)) finishBluetooth(id);
  });
  window.on('closed', () => finishBluetooth());

  let screenSelection;
  browser.setDisplayMediaRequestHandler(async (request, callback) => {
    if (!request.userGesture || !request.videoRequested || request.audioRequested ||
        !isEditorURL(request.securityOrigin) || request.frame?.url !== entry) {
      callback(null);
      return;
    }
    screenSelection?.callback(null);
    const id = randomUUID();
    screenSelection = { id, callback, sources: new Map() };
    try {
      const sources = await desktopCapturer.getSources({
        types: ['screen', 'window'],
        thumbnailSize: { width: 0, height: 0 },
      });
      if (window.isDestroyed() || screenSelection?.id !== id) return;
      screenSelection.sources = new Map(sources.map(source => [source.id, source]));
      window.webContents.send('board:screen-choices', {
        request: id, sources: sources.map(({ id, name }) => ({ id, name })),
      });
    } catch {
      if (screenSelection?.id !== id) return;
      screenSelection = undefined;
      callback(null);
    }
  });
  ipcMain.on('board:choose-screen', (event, request, id) => {
    if (!isWindow(event.sender) || !screenSelection || screenSelection.id !== request) return;
    const { callback, sources } = screenSelection;
    const source = sources.get(id);
    if (!source && id !== '') return;
    screenSelection = undefined;
    callback(source ? { video: source } : null);
  });
  window.on('closed', () => {
    screenSelection?.callback(null);
    screenSelection = undefined;
  });

  let aligningFaces = false;
  ipcMain.handle('board:align-faces', async (event, zoomPercent) => {
    if (!isWindow(event.sender) || aligningFaces) throw new Error('顔の位置合わせを開始できません。');
    if (!Number.isInteger(zoomPercent) || zoomPercent < 25 || zoomPercent > 100) {
      throw new Error('顔の倍率が正しくありません。');
    }
    aligningFaces = true;
    try {
      const choice = await dialog.showOpenDialog(window, {
        title: '位置合わせする顔画像を2〜96枚選ぶ',
        properties: ['openFile', 'multiSelections'],
        filters: [{ name: '画像', extensions: ['jpg', 'jpeg', 'png'] }],
      });
      if (choice.canceled) return null;
      const files = choice.filePaths;
      if (files.length < 2 || files.length > 96) throw new Error('顔画像を2〜96枚選んでください。');
      const script = app.isPackaged
        ? path.join(process.resourcesPath, 'align_faces.py')
        : path.resolve(__dirname, '../../Tools/align_faces.py');
      return await alignFaces({
        files,
        zoomPercent,
        script,
        cache: path.join(app.getPath('userData'), 'face-alignment'),
        download: (url, options) => net.fetch(url, options),
      });
    } finally {
      aligningFaces = false;
    }
  });

  ipcMain.handle('board:save', async (event, format, contents) => {
    if (!isWindow(event.sender)) throw new Error('アクセスできません。');
    const json = format === 'json' && typeof contents === 'string' && contents.length < 120_000_000;
    const png = format === 'png' && contents instanceof Uint8Array && contents.length < 1_000_000;
    if (!json && !png) throw new Error('保存形式が正しくありません。');
    const result = await dialog.showSaveDialog(window, {
      title: json ? '編集データを保存' : 'PNGを書き出す',
      defaultPath: `LEDパネル.${format}`,
      filters: [{ name: json ? 'LEDパネルのJSON' : 'PNG画像', extensions: [format] }],
    });
    if (result.canceled || !result.filePath) return null;
    await writeFile(result.filePath, contents);
    return path.basename(result.filePath);
  });

  await window.loadURL(entry);
  if (smokeTest) {
    const videoPath = process.env.LED_BOARD_SMOKE_VIDEO;
    const video = videoPath ? (await readFile(videoPath)).toString('base64') : '';
    const result = await window.webContents.executeJavaScript(`(async () => {
      if (!navigator.serial || !window.board) throw new Error('Serial API is unavailable');
      const frames = () => document.querySelectorAll('#frames button').length;
      if (frames() !== 1) throw new Error('Editor did not initialize');
      document.querySelector('#blink').click();
      if (frames() !== 2) throw new Error('Blink did not append a frame');
      document.querySelector('#undo').click();
      if (frames() !== 1) throw new Error('Undo did not restore the project');
      const { dotFontLoaded, loadDotFonts, loadMedia, readMirroredFrame, textGrid } = await import('./media.mjs');
      await loadDotFonts();
      if (!dotFontLoaded('dot16') || !dotFontLoaded('dot12')) throw new Error('Dot fonts did not load');
      const dot16 = textGrid('実験中', 64, 64, 20, 0xff0000, false, 'dot16');
      const dot12 = textGrid('実験中', 64, 64, 20, 0xff0000, false, 'dot12');
      const double = textGrid('完了', 64, 64, 32, 0xff0000, false, 'dot16');
      if (dot16?.width !== 46 || dot16.height !== 15 || dot12?.width !== 35 || dot12.height !== 12 ||
          double?.width !== 58 || double.height !== 30) {
        throw new Error('Dot fonts did not render on whole LEDs');
      }
      const text = textGrid('AB\\nCD', 64, 64, 16, 0xff0000);
      const oneLine = textGrid('ABCD', 64, 64, 16, 0xff0000);
      if (!text || !oneLine || text.height <= oneLine.height) throw new Error('Multiline text did not render');
      const wrapped = textGrid('実験結果を表示しています', 64, 32768, 20, 0xff0000, true);
      if (!wrapped || wrapped.width > 64 || wrapped.height <= 20) throw new Error('Vertical scrolling text did not wrap');
      document.querySelector('#scroll-direction').value = 'up';
      document.querySelector('#words').value = '実験結果を\\n表示中';
      document.querySelector('#scroll-text').click();
      const scrollingCount = frames();
      if (scrollingCount < 3 || document.querySelector('#preview').ariaPressed !== 'true') {
        throw new Error('Scrolling text did not start preview');
      }
      const speed = document.querySelector('#scroll-speed');
      const setSpeed = value => {
        speed.value = value;
        speed.dispatchEvent(new Event('input'));
        speed.dispatchEvent(new Event('change'));
      };
      const normalDuration = document.querySelector('#duration').value;
      setSpeed('80');
      if (document.querySelector('#scroll-speed-value').value !== '80ドット/秒' ||
          frames() >= scrollingCount || document.querySelector('#duration').value === normalDuration ||
          document.querySelector('#preview').ariaPressed !== 'true') {
        throw new Error('Speed slider did not rebuild the scrolling text');
      }
      setSpeed('24');
      if (frames() !== scrollingCount || document.querySelector('#duration').value !== normalDuration) {
        throw new Error('Speed slider did not restore the scrolling text');
      }
      const register = document.querySelector('#register-preset');
      const waitUntil = async condition => {
        for (let attempt = 0; attempt < 100 && !condition(); attempt++) {
          await new Promise(resolve => setTimeout(resolve, 50));
        }
        if (!condition()) throw new Error('Editor operation did not finish');
      };
      await waitUntil(() => !register.disabled);
      register.click();
      document.querySelector('#save-preset').click();
      await waitUntil(() => !document.querySelector('#preset-dialog').open);
      const { readPresets } = await import('./presets.mjs');
      const { decodeProject, encodeProject, frame, grid } = await import('./model.mjs');
      const saved = (await readPresets()).find(item => item.slot === '2');
      if (!saved || decodeProject(saved.project).length !== scrollingCount) throw new Error('Preset did not persist');
      document.querySelector('#undo').click();
      if (frames() !== 1) throw new Error('Scrolling text is not undoable');

      const faceSource = document.createElement('canvas');
      faceSource.width = faceSource.height = 256;
      const faceContext = faceSource.getContext('2d', { alpha: false });
      faceContext.fillStyle = '#0000ff';
      faceContext.fillRect(0, 0, 256, 256);
      faceContext.fillStyle = '#ff0000';
      faceContext.fillRect(96, 77, 64, 64);
      const faceGrid = grid(64, 64);
      faceGrid.pixels.fill(0xff0000);
      faceGrid.pixels[0] = 0;
      const project = { ...frame(faceGrid, 25), face: {
        source: faceSource.toDataURL('image/png').split(',')[1], zoomPercent: 100, overrides: { 0: 0 },
      } };
      const files = new DataTransfer();
      files.items.add(new File([encodeProject([project])], 'aligned-test.json'));
      const input = document.querySelector('#project-file');
      input.files = files.files;
      input.dispatchEvent(new Event('change'));
      const applyFace = document.querySelector('#apply-face-zoom');
      await waitUntil(() => !applyFace.hidden && !applyFace.disabled);
      const slider = document.querySelector('#face-zoom');
      slider.value = '25';
      slider.dispatchEvent(new Event('input'));
      applyFace.click();
      await waitUntil(() => !applyFace.disabled);
      const matrixContext = document.querySelector('#matrix').getContext('2d');
      if (matrixContext.getImageData(0, 0, 1, 1).data[2] !== 0 ||
          matrixContext.getImageData(1, 1, 1, 1).data[2] !== 255 ||
          document.querySelector('#duration').value !== '25') {
        throw new Error('Reopened face did not zoom out with its drawing and timing');
      }
      document.querySelector('#undo').click();
      document.querySelector('#undo').click();

      const source = document.createElement('canvas');
      source.width = 128;
      source.height = 64;
      const capture = source.captureStream(8);
      const clip = document.createElement('video');
      clip.muted = true;
      clip.srcObject = capture;
      const started = clip.play();
      const context = source.getContext('2d');
      context.fillStyle = 'blue';
      context.fillRect(0, 0, 128, 64);
      context.fillStyle = 'red';
      context.fillRect(72, 0, 48, 40);
      capture.getVideoTracks()[0].requestFrame();
      await started;
      const full = readMirroredFrame(clip);
      const cropped = readMirroredFrame(clip, { x: 0.625, y: 0, width: 0.25, height: 0.5 });
      capture.getVideoTracks()[0].stop();
      if (!full || full.pixels[0] !== 0 || !cropped || cropped.pixels.some(pixel => (pixel >> 16) < 200)) {
        throw new Error('Screen crop did not fill the panel with the selected area: ' + JSON.stringify({
          full: full?.pixels[0], center: cropped?.pixels[32 * 64 + 32],
          corners: cropped && [cropped.pixels[0], cropped.pixels[63], cropped.pixels[4032], cropped.pixels[4095]],
        }));
      }
      const gif = Uint8Array.from(atob('R0lGODlhAQABAIAAAAAAAP///yH5BAAAAAAALAAAAAABAAEAAAIBRAA7'), c => c.charCodeAt(0));
      const imported = await loadMedia(new File([gif], 'sample.gif', { type: 'image/gif' }), 64, 64);
      if (imported.length !== 1) throw new Error('GIF decoding failed');
      const video = ${JSON.stringify(video)};
      if (video) {
        const bytes = Uint8Array.from(atob(video), c => c.charCodeAt(0));
        const frames = await loadMedia(new File([bytes], 'sample.mp4', { type: 'video/mp4' }), 64, 64);
        const first = frames[0].grid.pixels[32 * 64 + 32];
        const last = frames.at(-1).grid.pixels[32 * 64 + 32];
        if (frames.length !== 8 || first >> 16 < 200 || (last & 255) < 200) {
          throw new Error('MP4 did not decode to the expected frames');
        }
      }
      return scrollingCount;
    })()`);
    if (!result) throw new Error('Editor smoke test failed');
    await window.webContents.executeJavaScript(`(async () => {
      const picker = document.querySelector('#usb-dialog');
      const opened = new Promise((resolve, reject) => {
        const timeout = setTimeout(() => {
          observer.disconnect();
          reject(new Error('USB selection dialog did not open: ' + document.querySelector('#status').textContent));
        }, 12000);
        const observer = new MutationObserver(() => {
          if (!picker.open) return;
          clearTimeout(timeout);
          observer.disconnect();
          const order = document.querySelector('#color-order');
          if (document.querySelectorAll('#frames button').length !== ${result}) {
            reject(new Error('Preset shortcut did not recall the registered frames'));
            return;
          }
          if (order.options.length !== 6 || !document.querySelector('#test-colors')) {
            reject(new Error('Color-order settings are missing'));
            return;
          }
          const previous = order.value;
          order.value = 'BGR';
          order.dispatchEvent(new Event('change'));
          if (localStorage.getItem('panel-color-order') !== 'BGR') {
            reject(new Error('Color-order setting was not saved'));
            return;
          }
          order.value = previous;
          order.dispatchEvent(new Event('change'));
          document.querySelector('#cancel-usb').click();
          resolve();
        });
        observer.observe(picker, { attributes: true, attributeFilter: ['open'] });
      });
      document.dispatchEvent(new KeyboardEvent('keydown', { key: '2', ctrlKey: true, cancelable: true }));
      await opened;
    })()`, true);
    if (process.platform === 'win32') {
      // The Windows build runner only opens and cancels the picker; it never grants a source.
      window.show();
      window.focus();
      await window.webContents.executeJavaScript(`(async () => {
        const picker = document.querySelector('#screen-dialog');
        const opened = new Promise((resolve, reject) => {
          const timeout = setTimeout(() => {
            observer.disconnect();
            reject(new Error('Screen selector did not open'));
          }, 10000);
          const observer = new MutationObserver(() => {
            if (!picker.open) return;
            clearTimeout(timeout);
            observer.disconnect();
            document.querySelector('#cancel-screen').click();
            resolve();
          });
          observer.observe(picker, { attributes: true, attributeFilter: ['open'] });
        });
        const request = navigator.mediaDevices.getDisplayMedia({ audio: false, video: true });
        request.catch(() => {});
        await opened;
        await request.then(() => { throw new Error('Cancellation granted a screen source'); }, () => {});
      })()`, true);
    }
    console.log('Editor, scrolling text, presets, screen crop, GIF/MP4 and USB selection smoke tests passed');
    app.exit(0);
  }
}

app.whenReady().then(start).catch(error => {
  console.error(error);
  app.exit(1);
});
app.on('window-all-closed', () => app.quit());
