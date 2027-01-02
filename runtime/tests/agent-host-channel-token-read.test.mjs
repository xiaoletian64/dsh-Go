// #4424 — use the bundled YAML parser and synthetic records only. Reads of an
// unchanged store should not parse the unrelated device login journal again.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import os, { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileChannelTokens } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

function fixture(t) {
  const home = fs.mkdtempSync(join(tmpdir(), 'synthetic-channels-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  return { home, file: join(home, '.credentials.yaml'), store: fileChannelTokens(home) };
}
const ref = 'CHANNEL_EXAMPLE_TOKEN';

test('repeated reads share only the byte range of the refs block', t => {
  const { home, file, store } = fixture(t);
  const records = Array.from({ length: 512 }, (_, n) => `      fixture-${n}: { device: 设备-${n}, revoked: false }`);
  fs.writeFileSync(file, ['version: 1', 'records:', '  sample:', '    credentials:', ...records,
    'refs:', `  "${ref}": "测试🚀"`, '  CHANNEL_ALT_TOKEN: |-', '    first', '    second', ''].join('\r\n'));
  assert.equal(store.read(ref), '测试🚀');
  const read = t.mock.method(fs, 'readSync');
  const full = t.mock.method(fs, 'readFileSync');
  syncBuiltinESMExports();
  try {
    assert.equal(fileChannelTokens(home).declared(ref), true);
    assert.equal(store.read('CHANNEL_ALT_TOKEN'), 'first\nsecond');
    assert.equal(store.read(ref), '测试🚀');
    assert.equal(full.mock.callCount(), 0, 'do not read the entire store again');
    assert.ok(read.mock.callCount() > 0);
    assert.ok(read.mock.calls.every(call => call.result < 128));
  } finally {
    read.mock.restore();
    full.mock.restore();
    syncBuiltinESMExports();
  }
});

test('provider fallback uses the indexes of both homes, even across adapters', t => {
  const { home, file } = fixture(t);
  const fallback = join(home, '.dsh');
  fs.mkdirSync(fallback);
  fs.writeFileSync(file, 'records: { device: {} }\nrefs: { ACTIVE_API_KEY: active }\n');
  fs.writeFileSync(join(fallback, '.credentials.yaml'), 'refs: { PROVIDER_API_KEY: fallback }\n');
  const location = t.mock.method(os, 'homedir', () => home);
  const full = t.mock.method(fs, 'readFileSync');
  syncBuiltinESMExports();
  try {
    const store = fileChannelTokens(home);
    assert.equal(store.read('PROVIDER_API_KEY'), 'fallback');
    assert.equal(full.mock.callCount(), 2);
    assert.equal(store.declared('PROVIDER_API_KEY'), true);
    assert.equal(fileChannelTokens(home).read('ACTIVE_API_KEY'), 'active');
    assert.equal(store.read('MISSING_API_KEY'), undefined);
    assert.equal(full.mock.callCount(), 2, 'neither lookup should evict the other home');
  } finally {
    full.mock.restore();
    location.mock.restore();
    syncBuiltinESMExports();
  }
});

test('read-through index tracks edits, replacement, deletion, invalid YAML and writes', t => {
  const { file, store } = fixture(t);
  const text = value => `{version: 1, refs: {${ref}: "${value}"}, records: {}}\n`;
  fs.writeFileSync(file, text('one'));
  assert.equal(store.read(ref), 'one');
  assert.equal(store.read(ref), 'one');
  fs.writeFileSync(file + '.new', text('two'));
  fs.renameSync(file + '.new', file);
  assert.equal(store.read(ref), 'two');
  fs.writeFileSync(file, text('three'));
  assert.equal(store.read(ref), 'three');
  fs.writeFileSync(file, `refs: {${ref}: initial}\nrefs: {}\n`);
  assert.equal(store.declared(ref), false);
  assert.equal(store.read(ref), undefined);
  fs.rmSync(file);
  assert.equal(store.read(ref), undefined);
  fs.writeFileSync(file, 'version: 1\nrecords: {}\n');
  assert.equal(store.read(ref), undefined);
  store.write(ref, 'fresh');
  assert.equal(store.read(ref), 'fresh');
  store.erase(ref);
  assert.equal(store.declared(ref), false);
  assert.equal(store.read(ref), undefined);
});

test('indexed YAML preserves scalar types, aliases and strict whole-document validation', t => {
  const { home, file, store } = fixture(t), messages = [];
  const probe = fileChannelTokens(home, line => messages.push(line));
  fs.writeFileSync(file, [
    'version: 1', 'records:', '  sample: &elsewhere fixture-private', 'refs:',
    '  CHANNEL_EXAMPLE_TOKEN: *elsewhere', '  CHANNEL_STRING_TOKEN: !!str 0102',
    '  CHANNEL_BOOL_TOKEN: false', '  CHANNEL_NUMBER_TOKEN: 123', '  CHANNEL_NULL_TOKEN: null',
    '  CHANNEL_BLOCK_TOKEN: >-', '    first', '    second', '',
  ].join('\n'));
  for (const active of [store, probe]) {
    for (const name of ['EXAMPLE', 'NUMBER', 'BOOL', 'NULL']) {
      assert.equal(active.declared(`CHANNEL_${name}_TOKEN`), true);
      assert.equal(active.read(`CHANNEL_${name}_TOKEN`), undefined);
    }
    assert.equal(active.read('CHANNEL_STRING_TOKEN'), '0102');
    assert.equal(active.read('CHANNEL_BLOCK_TOKEN'), 'first second');
  }
  fs.writeFileSync(file, `refs: {${ref}: fixture-private}\nrecords: {a: 1, a: 2}\n`);
  assert.equal(probe.read(ref), undefined);
  assert.ok(messages.length > 0);
  assert.ok(messages.every(line => !line.includes('fixture-private')));
});

test('#4424 a gateway refresh does not rewrite or reparse an unchanged login journal', t => {
  const { home, file, store } = fixture(t);
  const before = [
    'version: 1', 'records:', '  sample:', '    payload:', '      credentials:',
    '        fixture-a: { device: 设备, revoked: false }', 'refs:', '  ' + ref + ': "same"', '',
  ].join('\r\n');
  fs.writeFileSync(file, before);
  assert.equal(store.read(ref), 'same');
  const full = t.mock.method(fs, 'readFileSync');
  const rename = t.mock.method(fs, 'renameSync');
  syncBuiltinESMExports();
  try {
    for (let i = 0; i < 3; i++) {
      fileChannelTokens(home).write(ref, 'same');
      store.erase('CHANNEL_ALREADY_GONE_TOKEN');
      assert.equal(store.read(ref), 'same');
    }
    assert.equal(rename.mock.callCount(), 0);
    assert.equal(full.mock.callCount(), 0);
  } finally {
    full.mock.restore();
    rename.mock.restore();
    syncBuiltinESMExports();
  }
  assert.equal(fs.readFileSync(file, 'utf8'), before);
  fs.writeFileSync(file, before.replace('same', 'other'));
  store.write(ref, 'same');
  assert.equal(store.read(ref), 'same', 'external changes must invalidate an indexed value');
  store.erase(ref);
  assert.equal(store.declared(ref), false);
});

test('#4424 duplicate keys elsewhere in the document still block both updates and removals', t => {
  const { file, store } = fixture(t);
  for (const bad of ['{ a: 1, "a": 2 }', '[{ nested: true, nested: false }]', '{ 1: a, 01: b }']) {
    const original = 'refs: { ' + ref + ': same }\nrecords: ' + bad + '\n';
    fs.writeFileSync(file, original);
    assert.equal(store.read(ref), undefined);
    store.write(ref, 'changed');
    store.erase(ref);
    assert.equal(fs.readFileSync(file, 'utf8'), original);
  }
});
