// A local CLI settings file, an SDK fixture, and no account or network.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { claudeBackend, useClaudeSdkModule } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';
import { detectOAuth } from '../agent-host/lib/agents/oauth-detect.js';

const id = 'gateway/small';
const long = id + '[1m]';
const rows = [
  { value: 'default', displayName: 'Automatic' },
  { value: 'gateway/second', displayName: 'Second' },
  { value: long, displayName: 'Built in', supportedEffortLevels: ['low', 'high'] },
  { value: 'opus', displayName: 'Opus', resolvedModel: id },
];

export const resolveSettings = async () => ({ effective: {} });
export const filterEscalatingDefaultMode = settings => settings.effective;
export const query = () => {
  const stream = new PassThrough({ objectMode: true });
  return Object.assign(stream, {
    initializationResult: async () => ({ models: rows, model: id }),
    supportedModels: async () => rows,
    close: () => stream.end(),
  });
};

function fixture(t) {
  useClaudeSdkModule(import.meta.url);
  const cwd = mkdtempSync(join(tmpdir(), 'claude-settings-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const env = { CLAUDE_CONFIG_DIR: cwd, CLAUDE_CODE_EXECUTABLE: process.execPath };
  const host = { cwd, dataDir: cwd, env, debug() {}, warn() {}, locale: () => 'en' };
  const write = value => writeFileSync(join(cwd, 'settings.json'), JSON.stringify(value));
  return { host, write };
}

test('#4494 Claude user settings can supply CLI credentials without claiming official OAuth', async t => {
  const { host, write } = fixture(t);
  const env = { ANTHROPIC_BASE_URL: 'https://example.invalid/v1', ANTHROPIC_AUTH_TOKEN: 'fixture-only' };
  write({ env });
  const found = await claudeBackend.detect(host);
  assert.equal(found.auth, 'ok');
  assert.equal(JSON.stringify(found).includes('fixture-only'), false);
  assert.notEqual(detectOAuth('claude', { env: host.env }).status, 'ok');
  write({ env: { ANTHROPIC_API_KEY: 'fixture-only' } });
  assert.equal((await claudeBackend.detect(host)).auth, 'ok');
  for (const value of [' ', 42, undefined]) {
    write({ env: { ...env, ANTHROPIC_AUTH_TOKEN: value } });
    assert.notEqual((await claudeBackend.detect(host)).auth, 'ok');
  }
});

test('#4507 explicit picker rows retain labels and ordering, and an exact concrete route wins over an alias', async t => {
  const { host, write } = fixture(t);
  const modelPicker = { options: [
    { model: 'opus' }, { model: long, label: 'My small model', description: 'Fast' },
    { model: 'gateway/second' }, { model: 'retired' }, { model: long, label: 'Duplicate' },
  ] };
  write({ modelPicker, env: { ANTHROPIC_MODEL: 'alt' } });
  const session = await claudeBackend.open({ kind: 'create', cwd: host.cwd }, host);
  t.after(() => session.dispose());
  const { models, effort } = session.capabilities;
  const menu = await models.list();
  assert.deepEqual(menu.map(m => [m.id, m.label]), [[long, 'My small model'], ['gateway/second', 'Second']]);
  assert.equal(menu[0].description, 'Fast');
  assert.equal(models.current().model, long);
  assert.deepEqual(effort.levels().map(e => e.id), ['low', 'high']);
  write({ modelPicker: { options: [{ model: 'opus' }] } });
  assert.deepEqual((await models.list({ refresh: true })).map(m => m.id), rows.map(r => r.value));
});
