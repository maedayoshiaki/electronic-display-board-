import {
  amber, decodeProject, drawLine, encodeProject, frame, frameIndexAt, grid,
  maxDuration, maxFrames, resizeGrid, rgbTestFrame, stampGrid, validInteger, validSize,
} from './model.mjs';
import { loadImage, loadMedia, paintGrid, readMirroredFrame, textGrid } from './media.mjs';
import { mirrorPanel, writePanel } from './serial.mjs';

const $ = id => document.getElementById(id);
const history = [];
const future = [];
const matrix = $('matrix');
const panel = $('panel');
let color = amber;
let tool = 'pen';
let stamp;
let drag;
let playing = false;
let playbackID = 0;
let sending = false;
let usbRequest;
let sendingColorTest = false;
let mirrorControl;
let captureRequest;
let state = { frames: [frame(experiment(64, 64))], selected: 0 };

const current = () => state.frames[state.selected];

function experiment(width, height) {
  const target = grid(width, height);
  const text = textGrid('実験中', Math.max(1, width - 8), Math.max(1, height - 2), 32, amber);
  return text ? centerStamp(target, text) : target;
}

function centerStamp(target, stamp) {
  return stampGrid(target, stamp, Math.floor((target.width - stamp.width) / 2),
    Math.floor((target.height - stamp.height) / 2));
}

function report(message, error = false) {
  $('status').textContent = message;
  $('status').classList.toggle('error', error);
}

function remember(previous) {
  history.push(previous);
  if (history.length > 30) history.shift();
  future.length = 0;
}

function setState(frames, selected = state.selected) {
  stopPreview();
  stamp = undefined;
  remember(state);
  state = { frames, selected };
  render();
}

function replaceFrame(item, previous = state) {
  const frames = previous.frames.slice();
  frames[previous.selected] = item;
  return { frames, selected: previous.selected };
}

function applyFrame(item) {
  setState(replaceFrame(item).frames);
}

function travel(from, to) {
  if (!from.length) return;
  stopPreview();
  stamp = undefined;
  to.push(state);
  state = from.pop();
  render();
}

function render() {
  if (!playing) paintGrid(matrix, current().grid);
  const { width, height, pixels } = current().grid;
  panel.style.setProperty('--aspect', width / height);
  panel.style.setProperty('--columns', width);
  panel.style.setProperty('--rows', height);
  $('size').textContent = `${width} × ${height} ドット`;
  $('lit').textContent = `${pixels.filter(Boolean).length} ドット点灯`;
  $('pen').setAttribute('aria-pressed', tool === 'pen' && !stamp);
  $('eraser').setAttribute('aria-pressed', tool === 'eraser' && !stamp);
  for (const swatch of document.querySelectorAll('[data-color]')) {
    swatch.setAttribute('aria-pressed', color === parseInt(swatch.dataset.color, 16) && tool === 'pen');
  }
  $('color').value = `#${color.toString(16).padStart(6, '0')}`;
  $('hint').textContent = playing ? 'アニメーションをループ再生中'
    : stamp ? 'グリッドをクリックして文字を配置  ·  Escでキャンセル'
      : 'クリックまたはドラッグでドットを編集';
  updateActions(width, height);
  renderTimeline();
}

function updateActions(width, height) {
  $('undo').disabled = history.length === 0;
  $('redo').disabled = future.length === 0;
  $('send').disabled = sending || !!mirrorControl || width !== 64 || height !== 64;
  $('send').title = width === 64 && height === 64 ? '' : '実機に書き込むには64 × 64ドットに設定します';
  $('send').textContent = sending ? '書き込み中…' : '掲示板に書き込む';
  $('mirror').disabled = sending;
  $('mirror').textContent = mirrorControl ? 'ミラーリングを停止' : '画面ミラーリング';
  $('preview').setAttribute('aria-pressed', playing);
  panel.classList.toggle('preview', playing);
}

function renderTimeline() {
  const container = $('frames');
  const oldScroll = container.scrollLeft;
  const buttons = state.frames.map((item, index) => {
    const button = document.createElement('button');
    button.className = 'frame';
    button.setAttribute('aria-label', `フレーム ${index + 1}、${item.milliseconds}ミリ秒`);
    button.setAttribute('aria-pressed', index === state.selected);
    const thumbnail = document.createElement('canvas');
    paintGrid(thumbnail, item.grid);
    const title = document.createElement('strong');
    title.textContent = index + 1;
    const timing = document.createElement('small');
    timing.textContent = `${item.milliseconds} ms`;
    const labels = document.createElement('span');
    labels.append(title, timing);
    button.append(thumbnail, labels);
    button.onclick = () => {
      stopPreview();
      stamp = undefined;
      state = { ...state, selected: index };
      render();
      $('frames').children[index].focus({ preventScroll: true });
    };
    return button;
  });
  container.replaceChildren(...buttons);
  container.scrollLeft = oldScroll;
  buttons[state.selected].scrollIntoView({ block: 'nearest', inline: 'nearest' });
  const count = state.frames.length;
  $('count').textContent = `${state.selected + 1} / ${count}`;
  for (const id of ['duplicate', 'blank', 'blink']) $(id).disabled = count >= maxFrames;
  $('remove').disabled = count === 1;
  $('left').disabled = state.selected === 0;
  $('right').disabled = state.selected + 1 === count;
  $('duration').value = current().milliseconds;
}

function stopPreview() {
  playing = false;
  cancelAnimationFrame(playbackID);
}

function togglePreview() {
  if (playing) {
    stopPreview();
    render();
    return;
  }
  playing = true;
  stamp = undefined;
  const start = performance.now();
  let last = -1;
  function tick(now) {
    const index = frameIndexAt(state.frames, now - start);
    if (last !== index) {
      paintGrid(matrix, state.frames[index].grid);
      last = index;
    }
    playbackID = requestAnimationFrame(tick);
  }
  tick(start);
  render();
}

function chooseTool(next, rgb = color) {
  stopPreview();
  tool = next;
  color = Math.max(1, rgb);
  stamp = undefined;
  render();
}

function addFrame(blank, changeSelection = true) {
  if (state.frames.length >= maxFrames) return;
  const frames = state.frames.slice();
  const { grid: source, milliseconds } = current();
  frames.splice(state.selected + 1, 0,
    blank ? frame(grid(source.width, source.height), milliseconds) : current());
  setState(frames, state.selected + (changeSelection ? 1 : 0));
}

function moveFrame(offset) {
  const destination = state.selected + offset;
  if (destination < 0 || destination >= state.frames.length) return;
  const frames = state.frames.slice();
  [frames[state.selected], frames[destination]] = [frames[destination], frames[state.selected]];
  setState(frames, destination);
}

function point(event) {
  const bounds = matrix.getBoundingClientRect();
  return {
    x: Math.min(matrix.width - 1, Math.max(0, Math.floor((event.clientX - bounds.left) * matrix.width / bounds.width))),
    y: Math.min(matrix.height - 1, Math.max(0, Math.floor((event.clientY - bounds.top) * matrix.height / bounds.height))),
  };
}

matrix.addEventListener('pointerdown', event => {
  if (playing || event.button !== 0 || drag) return;
  const location = point(event);
  if (stamp) {
    applyFrame(frame(stampGrid(current().grid, stamp, location.x, location.y), current().milliseconds));
    return;
  }
  const previous = state;
  const copy = { ...current().grid, pixels: current().grid.pixels.slice() };
  state = replaceFrame(frame(copy, current().milliseconds));
  drag = { previous, pointer: event.pointerId, last: location };
  matrix.setPointerCapture(event.pointerId);
  drawLine(copy, location, location, tool === 'pen' ? color : 0);
  paintGrid(matrix, copy);
});
matrix.addEventListener('pointermove', event => {
  if (!drag || event.pointerId !== drag.pointer) return;
  const location = point(event);
  drawLine(current().grid, drag.last, location, tool === 'pen' ? color : 0);
  drag.last = location;
  paintGrid(matrix, current().grid);
});
function finishDrag(event) {
  if (!drag || event.pointerId !== drag.pointer) return;
  const old = drag.previous.frames[drag.previous.selected].grid.pixels;
  if (current().grid.pixels.some((pixel, index) => pixel !== old[index])) remember(drag.previous);
  else state = drag.previous;
  drag = undefined;
  render();
}
matrix.addEventListener('pointerup', finishDrag);
matrix.addEventListener('pointercancel', finishDrag);
matrix.addEventListener('lostpointercapture', finishDrag);

function addText(center) {
  const { width, height } = current().grid;
  const value = Number($('text-size').value);
  const words = textGrid($('words').value, width, height, validInteger(value, 4, 96) ? value : 20, color);
  if (!words) {
    report('このグリッドに表示できる文字列を入力してください。', true);
    return;
  }
  if (center) applyFrame(frame(centerStamp(grid(width, height), words), current().milliseconds));
  else {
    stopPreview();
    stamp = words;
    render();
  }
}

async function save(format) {
  try {
    let contents = encodeProject(state.frames);
    if (format === 'png') {
      const canvas = document.createElement('canvas');
      paintGrid(canvas, current().grid);
      const image = await new Promise(resolve => canvas.toBlob(resolve));
      contents = new Uint8Array(await image.arrayBuffer());
    }
    const name = await window.board.save(format, contents);
    if (name) report(`${name} に保存しました`);
  } catch (error) {
    report(error.message, true);
  }
}

function pickFile(id, input, handle) {
  $(id).onclick = () => $(input).click();
  $(input).onchange = async event => {
    const file = event.target.files[0];
    event.target.value = '';
    if (!file) return;
    $(id).disabled = true;
    try { await handle(file); }
    catch (error) { report(error.message, true); }
    finally { $(id).disabled = false; }
  };
}

pickFile('open', 'project-file', async file => {
  setState(decodeProject(await file.text()), 0);
  report(`${file.name} を開きました`);
});
pickFile('image', 'image-file', async file => {
  const target = state;
  const { width, height } = current().grid;
  const image = await loadImage(file, width, height);
  if (target !== state) throw new Error('編集中のフレームが変わりました。画像をもう一度読み込んでください。');
  applyFrame(frame(image, current().milliseconds));
  report(`${file.name} を読み込みました`);
});
pickFile('movie', 'movie-file', async file => {
  const { width, height } = current().grid;
  report('動画を取り込み中…');
  const frames = await loadMedia(file, width, height);
  setState(frames, 0);
  report(`${file.name} を ${frames.length} フレームで取り込みました`);
});

$('save').onclick = () => save('json');
$('export').onclick = () => save('png');
$('pen').onclick = () => chooseTool('pen');
$('eraser').onclick = () => chooseTool('eraser');
$('color').oninput = () => chooseTool('pen', parseInt($('color').value.slice(1), 16));
for (const swatch of document.querySelectorAll('[data-color]')) {
  swatch.onclick = () => chooseTool('pen', parseInt(swatch.dataset.color, 16));
}
$('center-text').onclick = () => addText(true);
$('place-text').onclick = () => addText(false);
$('preset').onclick = () => {
  $('words').value = '実験中';
  applyFrame(frame(experiment(current().grid.width, current().grid.height), current().milliseconds));
};
$('clear').onclick = () => applyFrame(frame(grid(current().grid.width, current().grid.height), current().milliseconds));
$('undo').onclick = () => travel(history, future);
$('redo').onclick = () => travel(future, history);
$('preview').onclick = togglePreview;
$('duplicate').onclick = () => addFrame(false);
$('blank').onclick = () => addFrame(true);
$('blink').onclick = () => addFrame(true, false);
$('left').onclick = () => moveFrame(-1);
$('right').onclick = () => moveFrame(1);
$('remove').onclick = () => {
  if (state.frames.length === 1) return;
  const frames = state.frames.filter((_, index) => index !== state.selected);
  setState(frames, Math.min(state.selected, frames.length - 1));
};
$('duration').onchange = () => {
  const milliseconds = Number($('duration').value);
  if (validInteger(milliseconds, 50, maxDuration) && milliseconds !== current().milliseconds) {
    applyFrame(frame(current().grid, milliseconds));
  } else $('duration').value = current().milliseconds;
};
$('size').onclick = () => {
  $('width').value = current().grid.width;
  $('height').value = current().grid.height;
  $('size-dialog').showModal();
};
$('cancel-size').onclick = () => $('size-dialog').close();
$('size-form').onsubmit = event => {
  event.preventDefault();
  const width = Number($('width').value);
  const height = Number($('height').value);
  if (!validSize(width, height)) return;
  $('size-dialog').close();
  if (width === current().grid.width && height === current().grid.height) return;
  setState(state.frames.map(item => frame(resizeGrid(item.grid, width, height), item.milliseconds)));
};

const usbDialog = $('usb-dialog');
const colorOrder = $('color-order');
const savedOrder = localStorage.getItem('panel-color-order');
if ([...colorOrder.options].some(option => option.value === savedOrder)) colorOrder.value = savedOrder;
colorOrder.onchange = () => localStorage.setItem('panel-color-order', colorOrder.value);

function updateUsbActions() {
  $('confirm-usb').disabled = !$('ports').value;
  $('test-colors').disabled = !$('ports').value;
  $('confirm-usb').textContent = mirrorControl ? '共有する画面を選ぶ' : '書き込む';
  $('test-colors').hidden = !!mirrorControl;
}

window.board.onPortChoices(({ request, ports }) => {
  const select = $('ports');
  const previous = select.value;
  usbRequest = request;
  select.replaceChildren();
  if (!ports.length) select.add(new Option('USBポート未接続', ''));
  if (ports.length > 1) select.add(new Option('ポートを選択', ''));
  for (const port of ports) select.add(new Option(port.label, port.id));
  if (ports.some(port => port.id === previous)) select.value = previous;
  updateUsbActions();
  if (!usbDialog.open) usbDialog.showModal();
});
function choosePort(id = '') {
  if (!usbRequest) return;
  window.board.choosePort(usbRequest, id);
  usbRequest = undefined;
  usbDialog.close();
}
$('ports').onchange = updateUsbActions;
$('cancel-usb').onclick = () => choosePort();
usbDialog.oncancel = event => { event.preventDefault(); choosePort(); };
$('confirm-usb').onclick = () => {
  if (mirrorControl) {
    captureRequest = navigator.mediaDevices.getDisplayMedia({
      audio: false, video: { frameRate: { ideal: 8, max: 10 } },
    });
    captureRequest.catch(() => {});
  }
  choosePort($('ports').value);
};
$('test-colors').onclick = () => {
  sendingColorTest = true;
  choosePort($('ports').value);
};
$('brightness').oninput = () => {
  $('brightness-value').textContent = `${Math.round(Number($('brightness').value) / 255 * 100)}%`;
};
$('send').onclick = async () => {
  if (sending || mirrorControl || current().grid.width !== 64 || current().grid.height !== 64) return;
  const { frames } = state;
  sending = true;
  sendingColorTest = false;
  updateActions(64, 64);
  try {
    const port = await navigator.serial.requestPort();
    report(`掲示板に書き込み中（${frames.length}フレーム）…`);
    if (sendingColorTest) {
      await writePanel(port, [rgbTestFrame()], Number($('brightness').value), 'RGB');
      report('RGB見本を書き込みました。掲示板の左からの色順を確認してください');
    } else {
      await writePanel(port, frames, Number($('brightness').value), colorOrder.value,
        (sent, total) => report(`掲示板に書き込み中  ${sent} / ${total} フレーム`));
      report('掲示板に表示を保存しました');
    }
  } catch (error) {
    if (error.name === 'NotFoundError') report('USBポートの選択をキャンセルしました');
    else report(error.message, true);
  } finally {
    sending = false;
    updateActions(current().grid.width, current().grid.height);
  }
};

const screenDialog = $('screen-dialog');
let screenRequest;
window.board.onScreenChoices(({ request, sources }) => {
  const select = $('screens');
  screenRequest = request;
  select.replaceChildren(new Option(sources.length ? '共有する画面を選択' : '共有できる画面がありません', ''));
  for (const source of sources) select.add(new Option(source.name, source.id));
  $('confirm-screen').disabled = true;
  if (!screenDialog.open) screenDialog.showModal();
});
function chooseScreen(id = '') {
  if (!screenRequest) return;
  window.board.chooseScreen(screenRequest, id);
  screenRequest = undefined;
  screenDialog.close();
}
$('screens').onchange = () => { $('confirm-screen').disabled = !$('screens').value; };
$('cancel-screen').onclick = () => chooseScreen();
$('confirm-screen').onclick = () => chooseScreen($('screens').value);
screenDialog.oncancel = event => { event.preventDefault(); chooseScreen(); };
$('mirror').onclick = async () => {
  if (mirrorControl) {
    mirrorControl.abort();
    return;
  }
  if (sending) return;
  const controller = new AbortController();
  mirrorControl = controller;
  updateActions(current().grid.width, current().grid.height);
  let stream;
  const video = document.createElement('video');
  video.muted = true;
  try {
    const port = await navigator.serial.requestPort();
    if (!captureRequest) return;
    stream = await captureRequest;
    controller.signal.throwIfAborted();
    for (const track of stream.getVideoTracks()) track.addEventListener('ended', () => controller.abort(), { once: true });
    video.srcObject = stream;
    await video.play();
    report('掲示板と接続中…');
    await mirrorPanel(port, Number($('brightness').value), colorOrder.value,
      () => readMirroredFrame(video), controller.signal, () => report('画面を掲示板にミラーリング中'));
    report('画面ミラーリングを終了しました');
  } catch (error) {
    if (['NotFoundError', 'NotAllowedError', 'AbortError'].includes(error.name) || controller.signal.aborted) {
      report('画面ミラーリングを終了しました');
    } else report(error.message, true);
  } finally {
    video.srcObject = null;
    if (stream) for (const track of stream.getTracks()) track.stop();
    else captureRequest?.then(started => started.getTracks().forEach(track => track.stop()), () => {});
    captureRequest = undefined;
    mirrorControl = undefined;
    updateActions(current().grid.width, current().grid.height);
  }
};

document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && stamp) { stamp = undefined; render(); }
  if (!(event.ctrlKey || event.metaKey) || event.altKey) return;
  const key = event.key.toLowerCase();
  if (key === 'z' && !event.target.matches('input, textarea')) {
    event.preventDefault();
    if (event.shiftKey) travel(future, history);
    else travel(history, future);
  } else if (key === 's' || key === 'o') {
    event.preventDefault();
    $(key === 's' ? 'save' : 'open').click();
  }
});

render();
