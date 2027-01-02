// DSH_PREFIX=<patched runtime> node --test runtime/tests/jsonl-materialize-frames.test.mjs
// Synthetic SessionStore forks, real JSONL codecs and writer leases.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { zstdDecompressSync } from 'node:zlib';

if (!process.env.DSH_PREFIX) throw Error('Set DSH_PREFIX to a patched runtime');
const base = join(resolve(process.env.DSH_PREFIX), 'node_modules/@deepseek-ai');
const load = name => import(pathToFileURL(join(base, name, 'lib/index.js')));
const { Context } = await load('cordis');
const { Session } = await load('dsh-session-store');
const { PersistedSessionDataService } = await load('dsh-session-data-persisted');
const { createUserMessage } = await load('dsh-llm');
const { apply } = await load('dsh-session-persistence-jsonl');

for (const compression of ['none', 'zstd']) {
  test(compression + ': a large fork streams whole records, publishes once, and retries after a mid-write failure', async t => {
    const root = await mkdtemp(join(tmpdir(), 'materialization-'));
    const builder = new Context(), ctx = new Context();
    t.after(async () => {
      await builder.fiber.dispose();
      await ctx.fiber.dispose();
      await rm(root, { recursive: true, force: true });
    });
    await builder.plugin(PersistedSessionDataService).await();
    await apply(ctx, { root, compression, listConcurrency: 1 });
    const source = Session.fromData(await builder.sessionData.create('source'), { mode: 'create' });
    function append(session, text) {
      session.append('user/message', createUserMessage({
        content: [{ type: 'text', text }], source: { kind: 'user' },
      }), { surfaceOp: 'append' });
    }
    for (let i = 0; i < 22; i++) append(source, i + '测'.repeat(40000));
    append(source, '🐿'.repeat(300000)); // One event may be larger than the frame target.
    const fork = Session.fromData(await source.readonlyView().fork('branch', { at: source.seq - 1 }), { mode: 'create' });
    append(fork, 'branch only');
    const events = await fork.readEvents();
    const storage = ctx.sessionPersistence;
    const path = storage.locate(fork.header).path;
    const writer = await storage.create(fork.header, { inheritedEventCount: fork.inheritedEventCount });
    const original = storage.writeSyncedTempFile;
    const failure = Error('synthetic interrupted write');
    const frames = [];
    let interrupt = true;
    t.mock.method(storage, 'writeSyncedTempFile', function (file, content) {
      // Observe the first write before it reaches the file. Splitting a prebuilt
      // buffer would still retain the entire history on a small device.
      assert.equal(typeof content[Symbol.asyncIterator], 'function');
      async function* observe() {
        for await (const chunk of content) {
          if (interrupt && frames.length === 2) throw failure;
          const text = compression === 'none' ? chunk : zstdDecompressSync(chunk).toString('utf8');
          assert.ok(text.endsWith('\n'));
          const lines = text.trimEnd().split('\n');
          for (const line of lines) JSON.parse(line);
          frames.push({ bytes: Buffer.byteLength(text), lines: lines.length });
          yield chunk;
        }
      }
      return original.call(this, file, observe());
    });
    try {
      await assert.rejects(writer.append(events), error => error === failure);
      assert.equal(frames.length, 2);
      assert.deepEqual((await readdir(dirname(path))).filter(f => f.endsWith('.tmp') || join(dirname(path), f) === path), []);
      interrupt = false;
      frames.length = 0;
      await writer.append(events);
      await writer.flush();
    } finally { await writer.close(); }
    assert.equal(frames[0].lines, 1, 'the header stays a separate frame');
    assert.ok(frames.length >= 5);
    assert.ok(frames.some(frame => frame.lines > 1), 'small events share a frame');
    assert.ok(frames.every(frame => frame.bytes <= 1024 * 1024 || frame.lines === 1));
    const cold = new Context();
    t.after(() => cold.fiber.dispose());
    await apply(cold, { root, compression, listConcurrency: 1 });
    const reader = await cold.sessionPersistence.open(fork.id, 'read');
    try {
      assert.equal(reader.inheritedEventCount, source.seq);
      const saved = (await reader.read()).events;
      assert.equal(saved.length, events.length);
      events.forEach((event, i) => assert.equal(JSON.stringify(saved[i]), JSON.stringify(event)));
    } finally { await reader.close(); }
  });
}
