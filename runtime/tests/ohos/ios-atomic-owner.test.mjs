// Uses the iOS bootstrap with the same patched prefix that ships on OpenHarmony.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import '../../ios/host/worker-preload.cjs';

const prefix = resolve(process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX);
const library = pathToFileURL(join(prefix, 'node_modules/@deepseek-ai/dsh-atomic-write/lib/index.js')).href;
const { withFileLock } = await import(library);

async function fixture(t) {
  const dir = await mkdtemp(join(tmpdir(), 'ios-writer-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return join(dir, 'state');
}

test('iOS main and eval Workers share a writer identity, including explicit empty execArgv', async t => {
  const file = await fixture(t);
  await withFileLock(file, async () => {
    const record = await readFile(file + '.lock', 'utf8');
    assert.match(record, new RegExp('^' + process.pid + '\\nios:[a-f0-9-]{36}\\n$'));
    await assert.rejects(withFileLock(file, () => {}, { waitMs: 0 }), { code: 'FILE_LOCK_TIMEOUT' });
    for (const options of [{}, { execArgv: [] }]) {
      const worker = new Worker(`
        const { workerData: { file, record, library } } = require('node:worker_threads');
        const assert = require('node:assert/strict');
        const fs = require('node:fs/promises');
        import(library).then(async ({ withFileLock }) => {
          await assert.rejects(withFileLock(file, () => {}, { waitMs: 0 }), { code: 'FILE_LOCK_TIMEOUT' });
          await withFileLock(file + '.other', async () => {
            assert.equal(await fs.readFile(file + '.other.lock', 'utf8'), record);
          });
        });
      `, { eval: true, workerData: { file, record, library }, ...options });
      const [status] = await once(worker, 'exit');
      assert.equal(status, 0);
    }
  });
});

test('iOS reopens a writer left by the previous engine under the same PID', async t => {
  const file = await fixture(t);
  await writeFile(file + '.lock', process.pid + '\nios:' + randomUUID() + '\n');
  assert.equal(await withFileLock(file, () => 'written', { waitMs: 0 }), 'written');
  await assert.rejects(readFile(file + '.lock'), { code: 'ENOENT' });
});

test('a live foreign PID or unrecognized writer generation is never proof of a retired engine', async t => {
  const file = await fixture(t);
  for (const holder of [process.ppid + '\nios:' + randomUUID(), process.pid, process.pid + '\n-', process.pid + '\nios:unknown']) {
    await writeFile(file + '.lock', holder + '\n');
    await utimes(file + '.lock', 1, 1);
    await assert.rejects(withFileLock(file, () => {}, { waitMs: 0 }), { code: 'FILE_LOCK_TIMEOUT' });
    assert.equal(await readFile(file + '.lock', 'utf8'), holder + '\n');
  }
});
