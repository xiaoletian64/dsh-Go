// Exercise Codex app-server replies in controlled order.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { codexBackend, closeAllCodexHubs } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

async function codexSession(t, onModels) {
  const cwd = mkdtempSync(join(tmpdir(), 'codex-errors-'));
  const thread = { id: 'thread', cwd, status: { type: 'idle' } };
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  t.after(() => closeAllCodexHubs());
  let send, opened = false;
  const transportFactory = ({ onLine }) => {
    send = (method, params) => onLine(JSON.stringify({ method, params: { threadId: thread.id, ...params } }));
    return {
      write(line) {
        const { id, method } = JSON.parse(line);
        if (id === undefined) return;
        if (opened && method === 'model/list' && onModels) return onModels(reply => queueMicrotask(() => onLine(JSON.stringify({ id, ...reply }))));
        const result = {
          initialize: { codexHome: cwd },
          'thread/loaded/list': { data: [thread.id] },
          'thread/read': { thread },
          'thread/resume': { thread, initialTurnsPage: { data: [], nextCursor: null } },
        }[method] ?? {};
        queueMicrotask(() => onLine(JSON.stringify({ id, result })));
      },
      async close() {},
    };
  };
  const session = await codexBackend.open({ kind: 'resume', sessionId: thread.id, cwd }, {
    cwd, locale: () => 'en', debug() {}, warn() {},
  }, {
    executable: { path: join(cwd, 'fake-codex'), version: '0.177.4' },
    env: { CODEX_HOME: cwd }, hubDeps: { transportFactory },
  });
  t.after(() => session.dispose());
  opened = true;
  return { session, send };
}

for (const failed of [false, true]) {
  test(`Codex preserves the refreshed model list and efforts after a late ${failed ? 'failure' : 'reply'}`, async t => {
    const first = Promise.withResolvers();
    let calls = 0;
    const { session } = await codexSession(t, reply => {
      if (++calls === 1) return first.resolve(reply);
      reply({ result: { data: [{ id: 'fresh', supportedReasoningEfforts: [{ reasoningEffort: 'high' }] }] } });
    });
    const { models, effort } = session.capabilities;
    const initial = models.list({ refresh: true });
    const reply = await first.promise;
    const latest = await models.list({ refresh: true });
    assert.deepEqual(latest.map(row => row.id), ['fresh']);
    if (failed) {
      reply({ error: { code: -32603, message: 'old failed' } });
      await assert.rejects(initial, /old failed/);
    } else {
      reply({ result: { data: [{ id: 'old' }] } });
      assert.deepEqual(await initial, latest);
    }
    assert.deepEqual(effort.forModel({ model: 'fresh' }).levels.map(row => row.id), ['high']);
    assert.deepEqual(await models.list(), latest);
    assert.equal(calls, 2);
  });
}

test('#4626 Codex preserves a terminal error for its turn without promoting earlier retries', async t => {
  const { session, send } = await codexSession(t);
  const events = [];
  session.subscribe(batch => events.push(...batch));
  const finish = (id, error, status = 'failed') => {
    send('turn/started', { turn: { id } });
    send('item/started', { turnId: id, item: { type: 'userMessage', id, content: [{ type: 'text', text: 'test' }] } });
    send('turn/completed', { turn: { id, status, error } });
  };
  const error = { message: 'Quota exhausted', codexErrorInfo: 'usageLimitExceeded' };
  send('error', { turnId: 'a', willRetry: false, error });
  finish('a', null);
  send('error', { turnId: 'b', willRetry: true, error });
  finish('b', null, 'completed');
  send('error', { turnId: 'c', willRetry: true, error });
  finish('c', { message: ' ', additionalDetails: 'Stream closed' });
  send('error', { turnId: 'd', willRetry: false, error });
  finish('d', { message: 'Server refused', codexErrorInfo: 'unauthorized' });
  finish('e', null);
  const reasons = events.filter(event => event.type === 'turn.end').map(event => event.reason);
  assert.deepEqual(reasons.slice(0, 4), [
    { kind: 'error', message: 'Quota exhausted', category: 'usage-limit-exceeded' },
    { kind: 'completed' },
    { kind: 'error', message: 'Stream closed' },
    { kind: 'error', message: 'Server refused', category: 'unauthorized' },
  ]);
  assert.equal(reasons[4].category, undefined);
  assert.notEqual(reasons[4].message, error.message);
});
