// Regression checks against the actual bundle with local SDK and ACP peers.
import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { setImmediate as tick } from 'node:timers/promises';
import { claudeBackend, codexBackend, createAcpBackend, getUserBinDirs, useClaudeSdkModule } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

test('#3939 Windows checks the per-user agy installation alongside the Programs layout', () => {
  const local = String.raw`C:\Users\小陈\AppData\Local`;
  const bins = getUserBinDirs({ LOCALAPPDATA: local, USERPROFILE: String.raw`C:\Users\小陈` }, { platform: 'win32' });
  const native = bins.filter(b => b.source === 'native').map(b => b.dir);
  assert.ok(native.includes(local + String.raw`\Programs\agy\bin`));
  assert.ok(native.includes(local + String.raw`\agy\bin`));
});

function host(t) {
  const cwd = mkdtempSync(join(tmpdir(), 'agent-vendor-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  return { cwd, dataDir: cwd, env: { CLAUDE_CONFIG_DIR: cwd, CLAUDE_CODE_EXECUTABLE: process.execPath },
    debug() {}, warn() {}, locale: () => 'en' };
}

test('#3846 Windows agy launches from a native directory but resumes with its original ACP cwd', async t => {
  const client = host(t);
  const script = join(client.cwd, 'cwd.cjs');
  writeFileSync(script, `require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
    const { id, method, params } = JSON.parse(line);
    if (method === 'session/load') require('node:fs').writeFileSync('loaded', params.cwd);
    const result = method === 'initialize' ? { protocolVersion: 1, agentCapabilities: { loadSession: true } } : {};
    console.log(JSON.stringify({ jsonrpc: '2.0', id, result }));
  });`);
  const { spawn } = childProcess;
  const platform = Object.getOwnPropertyDescriptor(process, 'platform');
  let launched;
  try {
    childProcess.spawn = (_, __, options) => {
      launched = options.cwd;
      return spawn(process.execPath, [script], { ...options, cwd: client.cwd });
    };
    syncBuiltinESMExports();
    for (const [os, key, cwd, expected = cwd] of [
      ['win32', 'agy', '/d%3A/my%20work', String.raw`D:\my work`],
      ['win32', 'agy', '/D:/repo%2520', String.raw`D:\repo%20`],
      ['win32', 'agy', String.raw`D:\native%20path`],
      ['linux', 'agy', '/d%3A/posix'],
      ['win32', 'custom', '/d%3A/other'],
    ]) {
      Object.defineProperty(process, 'platform', { value: os });
      const backend = createAcpBackend({ key, label: 'Fixture', command: process.execPath, args: [script] });
      const session = await backend.open({ kind: 'resume', sessionId: 's', cwd }, client);
      await session.dispose();
      assert.equal(launched, expected);
      assert.equal(readFileSync(join(client.cwd, 'loaded'), 'utf8'), cwd);
    }
  } finally {
    Object.defineProperty(process, 'platform', platform);
    childProcess.spawn = spawn;
    syncBuiltinESMExports();
  }
});

test('Codex npm launcher metadata alone cannot hide a missing platform binary', {
  skip: !['linux', 'darwin'].includes(process.platform) || !['x64', 'arm64'].includes(process.arch),
}, async t => {
  const fixture = host(t);
  const bin = join(fixture.cwd, 'bin');
  const backup = join(fixture.cwd, 'backup');
  const root = join(fixture.cwd, 'lib', 'node_modules', '@openai', 'codex');
  for (const dir of [bin, backup, join(root, 'bin')]) mkdirSync(dir, { recursive: true });
  const name = `codex-${process.platform}-${process.arch}`;
  const manifest = { name: '@openai/codex', version: '0.177.4', optionalDependencies: { [`@openai/${name}`]: '0.177.4' } };
  writeFileSync(join(root, 'package.json'), JSON.stringify(manifest));
  const js = join(root, 'bin', 'codex.js');
  writeFileSync(js, `#!/bin/sh\necho 'Missing optional dependency @openai/${name}' >&2\nexit 1\n`, { mode: 0o755 });
  symlinkSync(js, join(bin, 'codex'));
  writeFileSync(join(backup, 'codex'), '#!/bin/sh\necho codex-cli 0.177.4\n', { mode: 0o755 });
  fixture.env = { HOME: fixture.cwd, CODEX_HOME: fixture.cwd, CODEX_EXECUTABLE: '', PATH: `${bin}:${backup}` };
  // A broken launcher must not shadow a working executable on PATH.
  const fallback = await codexBackend.detect(fixture);
  assert.equal(fallback.executablePath, join(backup, 'codex'));
  assert.equal(fallback.installed, true);

  // A normal installation still uses the metadata fast path without running the shim.
  const cpu = process.arch === 'x64' ? 'x86_64' : 'aarch64';
  const triple = cpu + (process.platform === 'linux' ? '-unknown-linux-musl' : '-apple-darwin');
  const native = join(root, 'node_modules', '@openai', name, 'vendor', triple, 'bin');
  mkdirSync(native, { recursive: true });
  writeFileSync(join(native, 'codex'), 'fixture', { mode: 0o755 });
  const ready = await codexBackend.detect(fixture);
  assert.equal(ready.executablePath, join(bin, 'codex'));
  assert.equal(ready.installed, true);
});

test('Claude preview follows the last appended retry and excludes abandoned branches and sidechains', async t => {
  const { cwd } = host(t);
  const previous = process.env.CLAUDE_CONFIG_DIR;
  process.env.CLAUDE_CONFIG_DIR = cwd;
  t.after(() => {
    if (previous === undefined) delete process.env.CLAUDE_CONFIG_DIR;
    else process.env.CLAUDE_CONFIG_DIR = previous;
  });
  const folder = join(cwd, 'projects', 'fixture');
  mkdirSync(folder, { recursive: true });
  const prompt = { type: 'user', uuid: 'u', parentUuid: null, message: { role: 'user', content: 'test' } };
  const reply = (uuid, parentUuid) => ({ type: 'assistant', uuid, parentUuid,
    message: { role: 'assistant', id: uuid, model: 'demo', content: [{ type: 'text', text: uuid }] } });
  const preview = (...rows) => {
    writeFileSync(join(folder, 'saved.jsonl'), rows.map(row => JSON.stringify(row)).join('\n') + '\n');
    return claudeBackend.catalog.preview('saved', { cwd });
  };
  const page = await preview(prompt, reply('old', 'u'), reply('new', 'u'), { ...reply('child', 'new'), isSidechain: true });
  assert.deepEqual(page.events.filter(e => e.type === 'assistant.message').map(e => e.attemptId), ['new']);
  assert.equal(page.hasEarlier, true);
  assert.equal(await preview(prompt, reply('broken', 'missing')), undefined);
  assert.equal(await preview(prompt, reply('a', 'b'), reply('b', 'a')), undefined);
});

// Claude's dynamic SDK import can use this module; no executable or network is needed.
export const resolveSettings = async () => ({ effective: {} });
export const filterEscalatingDefaultMode = settings => settings.effective;
const base = 'ccs-claude-demo--flash';
const selected = base + '[1m]';
const models = [{ value: selected, displayName: 'Flash', supportedEffortLevels: ['low', 'max'] }];
const messages = new PassThrough({ objectMode: true });
export const query = () => Object.assign(messages, {
  initializationResult: async () => ({ models, model: selected }),
  supportedModels: async () => models,
  close: () => messages.end(),
});

test('Claude keeps CC Switch menu selection and effort when the reply omits [1m] or a local command runs', async t => {
  const client = host(t);
  useClaudeSdkModule(import.meta.url);
  const session = await claudeBackend.open({ kind: 'create', cwd: client.cwd }, client);
  t.after(() => session.dispose());
  const events = [];
  session.subscribe(batch => events.push(...batch));
  const { models: menu, effort } = session.capabilities;
  const start = (id, model) => messages.write({ type: 'stream_event', event: { type: 'message_start', message: { id, model } } });
  start('response', base);
  start('local', '<synthetic>');
  await tick();
  assert.equal(menu.current().model, selected);
  assert.deepEqual(effort.levels().map(x => x.id), ['low', 'max']);
  assert.equal(events.find(e => e.type === 'assistant.attempt.start').model, base);
  assert.deepEqual(events.filter(e => e.type === 'model.changed').map(e => e.model), [selected, selected]);
  models.push({ value: base, displayName: 'Flash', supportsEffort: false });
  await menu.list();
  assert.equal(menu.current().model, base);
  assert.deepEqual(effort.levels(), []);
  messages.supportedModels = async () => { throw new Error('offline'); };
  await assert.rejects(menu.list({ refresh: true }), /offline/);
  assert.equal((await menu.list()).length, models.length, 'attachment can still use the last good catalog');
  messages.supportedModels = async () => [{ value: 'new-model', displayName: 'New model' }];
  assert.equal((await menu.list({ refresh: true }))[0].id, 'new-model');
});

test('Antigravity replays a mixed update_steps list without dropping completed progress', async t => {
  const client = host(t);
  const script = join(client.cwd, 'agent.cjs');
  writeFileSync(script, `const send = payload => console.log(JSON.stringify({ jsonrpc: '2.0', ...payload }));
    const update = update => send({ method: 'session/update', params: { sessionId: 's', update } });
    require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
      const { id, method } = JSON.parse(line);
      if (method === 'initialize') return send({ id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } });
      if (method === 'session/load') {
        const steps = ['done', 'skipped', 'failed', 'in_progress', 'pending'].map(status => ({ title: status, status }));
        update({ sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'go' } });
        update({ sessionUpdate: 'tool_call', name: 'update_steps', toolCallId: 'c', status: 'pending', rawInput: { steps: [...steps, {}] } });
        update({ sessionUpdate: 'tool_call_update', toolCallId: 'c', status: 'completed' });
        send({ id, result: {} });
      }
    });`);
  const backend = createAcpBackend({ key: 'agy', label: 'Fixture', command: process.execPath, args: [script] });
  const session = await backend.open({ kind: 'resume', sessionId: 's', cwd: client.cwd }, client);
  t.after(() => session.dispose());
  const todo = (await session.history()).find(e => e.type === 'todo.write');
  assert.deepEqual(todo.items.map(item => item.status), ['completed', 'completed', 'pending', 'in_progress', 'pending']);
});
