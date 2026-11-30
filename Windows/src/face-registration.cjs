const { execFile } = require('node:child_process');
const { createHash } = require('node:crypto');
const { access, mkdir, mkdtemp, readFile, rename, rm, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { promisify } = require('node:util');

const run = promisify(execFile);
const uvArchive = 'https://github.com/astral-sh/uv/releases/download/0.9.17/uv-x86_64-pc-windows-msvc.zip';
const uvDigest = 'ebc76197bf3e1a58f9dac6f70f49b0ebd3e6907ab35289ce228bce5ba8a3f201';
const processOptions = { windowsHide: true, env: { ...process.env, PYTHONUTF8: '1' } };

async function canRun(program, args) {
  try {
    await run(program, args, { ...processOptions, timeout: 8_000 });
    return true;
  } catch {
    return false;
  }
}

async function windowsUV(cache, download) {
  await mkdir(cache, { recursive: true });
  const executable = path.join(cache, 'uv-0.9.17.exe');
  if (await canRun(executable, ['--version'])) return executable;

  const stage = await mkdtemp(path.join(cache, 'uv-'));
  try {
    const response = await download(uvArchive, { signal: AbortSignal.timeout(120_000) });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const archive = Buffer.from(await response.arrayBuffer());
    if (createHash('sha256').update(archive).digest('hex') !== uvDigest) {
      throw new Error('ダウンロードしたファイルを確認できませんでした。');
    }
    const archivePath = path.join(stage, 'uv.zip');
    await writeFile(archivePath, archive);
    await run(path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'tar.exe'),
      ['-xf', archivePath, '-C', stage], { ...processOptions, timeout: 20_000 });
    const root = path.join(stage, 'uv.exe');
    const nested = path.join(stage, 'uv-x86_64-pc-windows-msvc', 'uv.exe');
    const unpacked = await access(root).then(() => root, () => nested);
    try {
      await rename(unpacked, executable);
    } catch (error) {
      if (!(await canRun(executable, ['--version']))) throw error;
    }
    return executable;
  } catch (error) {
    throw new Error(`顔の位置合わせに必要な実行環境を取得できませんでした。 ${error.message}`);
  } finally {
    await rm(stage, { recursive: true, force: true });
  }
}

async function alignFaces({ files, zoomPercent = 100, script, cache, download }) {
  const stage = await mkdtemp(path.join(os.tmpdir(), 'led-board-faces-'));
  try {
    const project = path.join(stage, 'faces.json');
    const inputs = path.join(stage, 'inputs.json');
    await writeFile(inputs, JSON.stringify(files), 'utf8');
    const workerArgs = [
      script, '-o', project, '--inputs-file', inputs, '--sort-by-name', '--zoom-percent', String(zoomPercent),
    ];
    const interpreters = process.platform === 'win32'
      ? [['py', '-3.12']]
      : [['/Library/Frameworks/Python.framework/Versions/3.12/bin/python3'], ['python3.12']];
    let command;
    for (const [program, ...args] of interpreters) {
      if (await canRun(program, [...args, script, '--check-runtime'])) {
        command = [program, ...args, ...workerArgs];
        break;
      }
    }
    if (!command) {
      const uv = process.platform === 'win32' && !(await canRun('uv', ['--version']))
        ? await windowsUV(cache, download) : 'uv';
      command = [uv, 'run', '--python', '3.12', '--script', ...workerArgs];
    }
    const [program, ...args] = command;
    try {
      await run(program, args, { ...processOptions, timeout: 240_000 });
    } catch (error) {
      const details = error.stderr?.trim().split(/\r?\n/).at(-1);
      throw new Error(details || '顔の位置合わせを完了できませんでした。もう一度お試しください。');
    }
    return await readFile(project, 'utf8');
  } finally {
    await rm(stage, { recursive: true, force: true });
  }
}

module.exports = { alignFaces };
