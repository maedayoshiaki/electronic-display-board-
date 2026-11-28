const { app, BrowserWindow, dialog, ipcMain, net, protocol, session } = require('electron');
const { randomUUID } = require('node:crypto');
const { readFile, writeFile } = require('node:fs/promises');
const path = require('node:path');
const { pathToFileURL } = require('node:url');

const scheme = 'ledboard';
const host = 'editor';
const entry = `${scheme}://${host}/index.html`;
const assets = new Set(['/index.html', '/style.css', '/editor.mjs', '/model.mjs', '/media.mjs', '/serial.mjs']);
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
  protocol.handle(scheme, request => {
    const url = new URL(request.url);
    if (!isEditorURL(request.url) || request.method !== 'GET' || !assets.has(url.pathname)) {
      return new Response('Not found', { status: 404 });
    }
    return net.fetch(pathToFileURL(path.join(__dirname, url.pathname.slice(1))).href);
  });

  const window = new BrowserWindow({
    width: 1090, height: 844, minWidth: 780, minHeight: 690, show: !smokeTest,
    autoHideMenuBar: true, backgroundColor: '#f5f7fa',
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'), sandbox: true, contextIsolation: true,
      nodeIntegration: false, spellcheck: false,
    },
  });
  window.removeMenu();
  window.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  window.webContents.on('will-navigate', event => event.preventDefault());

  const browser = session.defaultSession;
  const isWindow = contents => contents === window.webContents && contents.getURL() === entry;
  browser.setPermissionCheckHandler((contents, permission, origin) =>
    isWindow(contents) && permission === 'serial' && isEditorURL(origin));
  browser.setPermissionRequestHandler((contents, permission, callback, details) =>
    callback(isWindow(contents) && permission === 'serial' && isEditorURL(details.requestingUrl)));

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

  ipcMain.handle('board:save', async (event, format, contents) => {
    if (!isWindow(event.sender)) throw new Error('アクセスできません。');
    const json = format === 'json' && typeof contents === 'string' && contents.length < 40_000_000;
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
      const { loadMedia } = await import('./media.mjs');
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
      return true;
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
      document.querySelector('#send').click();
      await opened;
    })()`, true);
    console.log('Editor, GIF/MP4 and USB selection smoke tests passed');
    app.exit(0);
  }
}

app.whenReady().then(start).catch(error => {
  console.error(error);
  app.exit(1);
});
app.on('window-all-closed', () => app.quit());
