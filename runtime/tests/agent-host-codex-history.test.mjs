// #4479. Exercise the vendored Codex transport without launching a CLI.
// Sparse files set only the size metadata. No user rollouts are read.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, truncateSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setImmediate as settle } from 'node:timers/promises';

for (const dir of ['agent-host', 'bridge/dsh-go-bridge']) {
  const { codexBackend, closeAllCodexHubs } = await import(`../${dir}/lib/vendor/agent-backends/agent-backends.mjs`);
  for (const kind of [
    'small', 'large', 'compressed', 'missing', 'daemon', 'no-metadata', 'late-small', 'late-large', 'response-large',
  ]) {
    test(`${dir}: Codex preserves history cursors and active turns on ${kind} rollouts`, { timeout: kind === 'no-metadata' ? 2500 : 8000 }, async t => {
      const cwd = mkdtempSync(join(tmpdir(), 'codex-history-'));
      t.after(() => rmSync(cwd, { recursive: true, force: true }));
      t.after(() => closeAllCodexHubs());
      const path = join(cwd, kind === 'compressed' ? 'rollout.jsonl.zst' : 'rollout.jsonl');
      if (kind !== 'missing') writeFileSync(path, '{}\n');
      if (kind.endsWith('large') || kind === 'daemon') truncateSync(path, 721 * 1024 * 1024);
      const summary = !kind.endsWith('small') && kind !== 'no-metadata';
      const requests = [], interrupts = [];
      const thread = { id: 'thread', cwd, path, status: { type: 'idle' } };
      const turn = (id, status) => ({
        id, status, items: [{ type: 'userMessage', id: 'ask-' + id, content: [{ type: 'text', text: 'prompt-' + id }] }],
      });
      let connection, reconnecting = false;
      const transportFactory = options => {
        connection = options;
        const daemon = options.args.includes('proxy');
        return {
          write(line) {
            const { id, method, params } = JSON.parse(line);
            if (id === undefined) return;
            const answer = result => options.onLine(JSON.stringify({ id, result }));
            queueMicrotask(() => {
              switch (method) {
                case 'initialize': return answer({ codexHome: cwd });
                case 'thread/loaded/list': return answer({ data: ['thread'] });
                case 'thread/read':
                  // Metadata can arrive after config and auth, or never arrive.
                  if (kind === 'no-metadata') return;
                  if (kind.startsWith('late-')) return setImmediate(() => answer({ thread }));
                  if (kind === 'response-large') return answer({ thread: { id: thread.id, cwd } });
                  return answer({ thread });
                case 'thread/resume':
                  if (kind === 'daemon' && !daemon) {
                    options.onLine(JSON.stringify({ id, error: { code: -32600, message: 'thread already has an active writer' } }));
                    return;
                  }
                  requests.push(params.initialTurnsPage);
                  return answer({
                    thread: { ...thread, status: { type: 'active' } },
                    initialTurnsPage: reconnecting
                      ? { data: [turn('latest', 'inProgress')], nextCursor: 'backfill' }
                      : { data: [turn('new', 'inProgress')], nextCursor: 'older-1' },
                  });
                case 'turn/interrupt':
                  interrupts.push(params);
                  return answer({});
                case 'thread/turns/list':
                  requests.push(params);
                  return answer({ data: [turn(reconnecting ? 'new' : 'old', 'completed')], nextCursor: null });
                default: return answer({});
              }
            });
          },
          async close() {},
        };
      };
      const explicit = ['large', 'no-metadata', 'late-small', 'late-large', 'response-large'].includes(kind);
      const session = await codexBackend.open({
        kind: 'resume', sessionId: thread.id, ...(explicit ? { cwd } : {}),
      }, { cwd, locale: () => 'en', debug() {}, warn() {} }, {
        executable: { path: join(cwd, 'fake-codex'), version: '0.177.4' },
        // The fake transport has no child process handle to keep RPC timeouts alive.
        env: { CODEX_HOME: cwd }, hubDeps: { transportFactory, restartDelaysMs: [0], clock: { setTimeout, clearTimeout } },
      });
      t.after(() => session.dispose());
      const events = [];
      const off = session.subscribe(batch => events.push(...batch));
      t.after(off);
      assert.match(JSON.stringify(await session.history()), /prompt-new/);
      await settle();
      const transcript = session.capabilities.transcript;
      assert.equal(session.status, 'running');
      assert.equal(transcript.hasOlder(), true);
      assert.match(JSON.stringify(transcript.older()), /prompt-old/);
      assert.equal(transcript.hasOlder(), false);
      assert.equal(requests.length, 2);
      assert.equal(requests[1].cursor, 'older-1');
      for (const page of requests) {
        assert.equal(page.limit, 20);
        assert.equal(page.sortDirection, 'desc');
      }
      assert.equal(requests[0].itemsView, summary && kind !== 'response-large' ? 'summary' : 'full');
      assert.equal(requests[1].itemsView, summary ? 'summary' : 'full');
      assert.equal(events.some(event => event.key === 'codex-history-summary'), summary);
      if (kind === 'small') {
        // A previously small rollout grew while connected. The restarted child
        // must also use summaries to fill the gap back to our last active turn.
        truncateSync(path, 721 * 1024 * 1024);
        reconnecting = true;
        const restored = Promise.withResolvers();
        const unsubscribe = session.subscribe(batch => {
          if (batch.some(event => event.key === 'codex-connection' && event.level === 'info')) restored.resolve();
        });
        t.after(unsubscribe);
        connection.onExit({ code: 1, signal: null });
        await restored.promise;
        assert.equal(session.status, 'running');
        assert.equal(requests.length, 4);
        assert.equal(requests[2].itemsView, 'summary');
        assert.equal(requests[3].cursor, 'backfill');
        assert.equal(requests[3].itemsView, 'summary');
        assert.equal(events.filter(event => event.key === 'codex-history-summary').length, 1);
      }
      await session.cancel('user');
      assert.deepEqual(interrupts, [{ threadId: thread.id, turnId: reconnecting ? 'latest' : 'new' }]);
    });
  }
}
