// Claude settles attempts with `assistant.message` (without `assistant.attempt.end`).
// Verify both hubs compact Claude's deltas on settled `assistant.message`, keep `host.state`
// resident across `MAX_LOG` feed trims so `activeTurn` survives for cancel, and ignore
// subagent `parentCallId` turn events when tracking main-thread `activeTurn`.
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { serve as serveHost } from '../agent-host/lib/agents/routes.js';
import { Node } from '../agent-host/lib/hive/node.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';
import { serve as serveBridge } from '../bridge/dsh-go-bridge/lib/agents/routes.js';

const settle = async () => { for (let i = 0; i < 12; i++) await new Promise(resolve => setImmediate(resolve)); };

async function fixture(t, Hub) {
  const root = mkdtempSync(join(tmpdir(), 'agent-compaction-'));
  let emit;
  const cancels = [];
  const session = {
    ref: { backendId: 'claude', sessionId: 's1' },
    cwd: root,
    status: 'idle',
    capabilities: {},
    history: async () => [{ type: 'session.ready', sessionId: 's1', cwd: root }],
    subscribe(listener) { emit = listener; return () => {}; },
    cancel(cause) { cancels.push(cause); return Promise.resolve({ outcome: 'confirmed', stillQueued: [] }); },
    dispose: async () => { session.status = 'disposed'; },
  };
  const hub = new Hub({
    dataRoot: root,
    load: async () => ({
      claudeBackend: { id: 'claude', descriptor: { label: 'Claude' }, detect: async () => ({ installed: true }), open: async () => session },
      codexBackend: { id: 'codex', descriptor: { label: 'Codex' }, detect: async () => ({ installed: false }) },
      ACP_PRESETS: [],
      createAcpBackend: spec => ({ id: `acp:${spec.key}`, descriptor: { label: spec.label }, detect: async () => ({ installed: false }) }),
    }),
  });
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  const key = await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: root } });
  return { hub, key, session, cancels, emit: events => emit(events) };
}

function linkClient(hub, serve) {
  const socket = new EventEmitter(), replies = new Map(), node = new Node(`client-${Math.random()}`);
  const early = [];
  let link, id = 0;
  socket.close = () => {};
  socket.send = text => {
    const message = JSON.parse(text);
    if (Array.isArray(message)) link ? link.receive(message) : early.push(message);
    else if (message.id) replies.get(message.id)(message);
  };
  serve(socket, hub);
  const request = (op, fields = {}) => new Promise(resolve => {
    replies.set(++id, resolve);
    socket.emit('message', JSON.stringify({ id, op, ...fields }));
  });
  return {
    node,
    request,
    async link() {
      const { result } = await request('link', { node: node.id });
      link = node.link(result.node, frame => socket.emit('message', JSON.stringify(frame)));
      early.splice(0).forEach(link.receive);
      return result;
    },
    drop() { link?.down(); socket.emit('close'); },
  };
}

function turns(first, last) {
  const events = [];
  for (let turn = first; turn <= last; turn++) {
    events.push(
      { type: 'turn.start', turn, time: turn },
      { type: 'user.message', id: 'u' + turn, text: 'question ' + turn, turn, seq: turn * 2 },
      { type: 'turn.start', parentCallId: 'lane', turn },
      { type: 'assistant.message', turn, seq: turn * 2 + 1, blocks: [{ type: 'text', text: 'answer ' + turn }] },
      { type: 'turn.end', turn, time: turn, cost: { amount: turn, currency: 'USD' } },
    );
  }
  return events;
}

for (const [name, Hub, serve] of [['host', HostHub, serveHost], ['bridge', BridgeHub, serveBridge]]) {
  test(`${name}: linked history pages keep whole turns and live state while new events arrive`, async t => {
    const f = await fixture(t, Hub);
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    f.session.status = 'running';
    f.emit([
      { type: 'effort.changed', effort: 'high' },
      { type: 'task.start', taskId: 'working', description: 'build' },
      { type: 'task.update', taskId: 'working', patch: { progress: 'half' } },
      { type: 'task.update', taskId: 'working', patch: { background: true } },
      { type: 'task.output', taskId: 'working', text: 'a' },
      { type: 'task.output', taskId: 'working', text: 'b' },
      { type: 'task.start', taskId: 'gone' },
      { type: 'tasks.snapshot', taskIds: ['working'] },
      { type: 'subagent.start', parentCallId: 'previous', agentId: 'finished' },
      { type: 'tool.result', callId: 'previous', text: 'done' },
      { type: 'subagent.start', parentCallId: 'lane', agentId: 'lane' },
      { type: 'subagent.progress', agentId: 'lane', summary: 'reading', lastTool: 'read', usage: { total: 32, toolUses: 1 } },
      { type: 'subagent.start', parentCallId: 'lane', agentId: 'child' },
      { type: 'subagent.start', agentId: 'child', background: true },
      { type: 'subagent.progress', agentId: 'child', usage: { durationMs: 1200 } },
      { type: 'question.request', request: { requestId: 'open', questions: [] } },
      { type: 'pending.changed', items: [{ id: 'retry', text: 'repeat' }, { id: 'sent', text: 'question 1' }] },
      { type: 'pending.changed', items: [], dropped: ['retry', 'sent'] },
      { type: 'pending.changed', items: [{ id: 'queued', text: 'next' }] },
      ...turns(1, 71),
      { type: 'turn.start', turn: 72 },
    ]);
    const { result: old } = await c.request('attach', { key: f.key, feed: true });
    assert.equal(old.history, undefined, 'older client still follows the full feed');
    const { result } = await c.request('attach', { key: f.key, feed: true, historyTurns: 30 });
    const { before, epoch, seed } = result.history;
    assert.equal(result.activeTurn.turn, 72);
    assert.equal(result.cost.amount, 71);
    assert.equal(seed.some(e => e.type === 'turn.start' || e.type === 'user.message'), false);
    assert.equal(seed.some(e => e.taskId === 'gone' || e.agentId === 'finished'), false);
    assert.equal(seed.find(e => e.type === 'task.output').text, 'ab');
    assert.deepEqual(seed.find(e => e.type === 'task.update').patch, { progress: 'half', background: true });
    assert.deepEqual(seed.filter(e => e.type.startsWith('subagent.')), [
      { type: 'subagent.start', parentCallId: 'lane', agentId: 'child', background: true },
      { type: 'subagent.progress', agentId: 'child', summary: 'reading', lastTool: 'read',
        usage: { total: 32, toolUses: 1, durationMs: 1200 } },
    ]);
    assert.equal(seed.find(e => e.type === 'question.request').request.requestId, 'open');
    const pending = seed.find(e => e.type === 'pending.changed');
    assert.deepEqual(pending.items.map(item => item.id), ['retry', 'queued']);
    assert.equal(seed.find(e => e.type === 'effort.changed').effort, 'high');
    const live = [];
    c.node.subscribe(result.feed, { epoch, after: before - 1 }, entries => {
      for (const [, body] of entries) live.push(body);
    });
    await settle();
    const starts = events => events.filter(e => e.type === 'turn.start' && !e.parentCallId).map(e => e.turn);
    assert.equal(live[0].turn, 43);
    assert.equal(starts(live).length, 30);
    f.emit([{ type: 'turn.end', turn: 72 }, ...turns(73, 73)]);
    const page = cursor => c.request('session-earlier', { key: f.key, instanceId: result.instanceId, epoch, before, ...cursor });
    const { result: middle } = await page();
    const { result: first } = await page({ before: middle.history.before });
    assert.equal(first.history, undefined);
    assert.equal(starts(middle.events).length, 30);
    assert.ok(!middle.events.some(e => e.type.startsWith('host.')));
    await settle();
    assert.deepEqual(starts([...first.events, ...middle.events, ...live]), Array.from({ length: 73 }, (_, i) => i + 1));
    assert.equal((await page({ epoch: 'another' })).error.code, 'history-expired');
    assert.equal((await page({ instanceId: 'another' })).error.code, 'history-expired');
    assert.equal((await page({ before: before + 1 })).error.code, 'history-expired');
    f.emit([{ type: 'session.reset' }, ...turns(74, 104)]);
    assert.equal((await page()).error.code, 'history-expired');
    const next = await f.hub.view(f.key, 30);
    const { result: resetPage } = await page({ before: next.history.before });
    assert.deepEqual(starts(resetPage.events), [74]);
    assert.equal(resetPage.events.some(e => e.type === 'question.request'), false);
    const feed = f.hub.node.feed(`s/${f.key}`);
    feed.trim(next.history.before);
    assert.equal((await page({ before: next.history.before })).error.code, 'history-expired');
    f.emit([{ type: 'session.reset' }, ...turns(105, 108)]);
    const short = await f.hub.view(f.key, 30);
    const retained = feed.after(short.history.before - 1).map(([, event]) => event);
    assert.equal(retained[0].type, 'session.reset');
    assert.deepEqual(starts(retained), [105, 106, 107, 108]);
  });

  test(`${name}: flat histories stream unchanged and expired task output is absent from the window`, async t => {
    const f = await fixture(t, Hub);
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    const fields = { key: f.key, feed: true, historyTurns: 30 };
    const flat = Array.from({ length: 64 }, (_, i) => ({ type: 'user.message', id: String(i), text: String(i) }));
    f.emit(flat);
    const { result } = await c.request('attach', fields);
    assert.equal(result.history, undefined);
    const received = [];
    c.node.subscribe(result.feed, {}, entries => {
      for (const [, event] of entries) if (event.type === 'user.message') received.push(event.text);
    });
    await settle();
    assert.deepEqual(received, flat.map(event => event.text));
    f.emit([
      { type: 'session.reset' },
      { type: 'task.output', taskId: 'unknown', text: 'a discarded task' },
      { type: 'task.start', taskId: 'ended' },
      { type: 'task.output', taskId: 'ended', text: 'done' },
      { type: 'task.end', taskId: 'ended', status: 'completed' },
      { type: 'permission.request', request: { requestId: 'answered' } },
      { type: 'permission.settled', requestId: 'answered', outcome: 'allowed' },
      ...turns(1, 32),
    ]);
    const next = await c.request('attach', fields);
    assert.deepEqual(next.result.history.seed.map(event => event.type), ['session.ready']);
  });

  test(`${name}: an oversized approval prefix falls back to the full stream`, async t => {
    const f = await fixture(t, Hub);
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    const description = 'x'.repeat(64 * 1024);
    f.emit([
      ...Array.from({ length: 65 }, (_, i) => ({ type: 'permission.request', request: { requestId: String(i), description } })),
      ...turns(1, 31),
    ]);
    const { result } = await c.request('attach', { key: f.key, feed: true, historyTurns: 30 });
    assert.equal(result.history, undefined);
    let permissions = 0, starts = 0;
    c.node.subscribe(result.feed, {}, entries => {
      for (const [, event] of entries) {
        if (event.type === 'permission.request') permissions++;
        if (event.type === 'turn.start' && !event.parentCallId) starts++;
      }
    });
    await settle();
    assert.equal(permissions, 65);
    assert.equal(starts, 31);
  });

  test(`${name}: retention never exposes an orphan reply before a short first window`, async t => {
    const f = await fixture(t, Hub);
    const feed = f.hub.node.feed(`s/${f.key}`);
    for (const kept of [1, 29, 30, 31]) {
      const first = turns(1, 1), active = { type: 'task.start', taskId: 'working' };
      const events = [...first.slice(0, 2), active, ...first.slice(2), ...turns(2, kept + 1)];
      feed.maxEntries = events.length - 2; // Evict turn 1's start and prompt, but not its answer.
      for (const event of events) feed.append(event);
      assert.equal(feed.after(feed.floor)[0][1], active);
      const { history, instanceId } = await f.hub.view(f.key, 30);
      assert.ok(history);
      assert.deepEqual(history.seed, [active]);
      assert.equal(history.hasEarlier !== false, kept > 30);
      const tail = feed.after(history.before - 1).map(([, event]) => event);
      assert.equal(tail[0].type, 'turn.start');
      assert.equal(tail[0].turn, kept > 30 ? 3 : 2);
      // Clients that do not recognize hasEarlier may still ask for the last page.
      const page = f.hub.earlier(f.key, { instanceId, ...history }, 30);
      assert.equal(page.history, undefined);
      assert.deepEqual([...page.events, ...tail], [active, ...turns(2, kept + 1)]);
    }
    feed.maxEntries = 3;
    for (let i = 0; i < 4; i++) feed.append({ type: 'user.message', text: 'flat ' + i });
    assert.equal((await f.hub.view(f.key, 30)).history, undefined);
    assert.deepEqual(feed.after(feed.floor).map(([, e]) => e.text), ['flat 1', 'flat 2', 'flat 3']);
  });

  test(`${name}: the oldest page omits a turn already split by retention`, async t => {
    const f = await fixture(t, Hub);
    f.emit(turns(1, 35));
    const feed = f.hub.node.feed(`s/${f.key}`);
    const [trim] = [...feed.entries.values()].find(([, event]) => event.type === 'turn.start');
    feed.trim(trim);
    const view = await f.hub.view(f.key, 30);
    const page = f.hub.earlier(f.key, { instanceId: view.instanceId, ...view.history }, 30);
    assert.equal(page.events[0].type, 'turn.start');
    assert.equal(page.events[0].turn, 2);
    assert.equal(page.events.at(-1).turn, 5);
    assert.equal(page.history, undefined);
  });

  test(`${name}: #4535 one large old turn can be read from the feed without increasing the message limit`, async t => {
    const f = await fixture(t, Hub);
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    const big = turns(2, 2);
    const output = Array.from({ length: 72 }, (_, part) => ({
      type: 'tool.output', turn: 2, part, callId: 'build', text: 'x'.repeat(65536),
    }));
    f.emit([...turns(1, 1), ...big.slice(0, 2), ...output, ...big.slice(2), ...turns(3, 32)]);
    const { result: view } = await c.request('attach', { key: f.key, feed: true, historyTurns: 30 });
    const cursor = { key: f.key, instanceId: view.instanceId, epoch: view.history.epoch, before: view.history.before };
    const legacy = await c.request('session-earlier', cursor);
    assert.equal(legacy.error.code, 'history-too-large');
    const { result: page } = await c.request('session-earlier', { ...cursor, feed: true });
    assert.deepEqual(page.events, []);
    assert.equal(page.streamFrom, page.history.before);
    assert.ok(page.streamFrom < cursor.before);
    const feed = f.hub.node.feed('s/' + f.key);
    assert.equal(feed.entries.get(page.streamFrom)[1].turn, 2);
    assert.equal(feed.entries.get(cursor.before)[1].turn, 3);
  });

  test(`${name}: long older turns reduce the page count without splitting a turn`, async t => {
    const f = await fixture(t, Hub);
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    const large = 'x'.repeat(160000);
    const history = turns(1, 60);
    for (const e of history) if (e.type === 'user.message' && e.turn <= 30) e.text = large;
    f.emit(history);
    const { result } = await c.request('attach', { key: f.key, feed: true, historyTurns: 30 });
    const { result: page } = await c.request('session-earlier', {
      key: f.key, instanceId: result.instanceId, epoch: result.history.epoch, before: result.history.before,
    });
    assert.ok(page.history && page.events.length < 30 * 5);
    assert.equal(page.events[0].type, 'turn.start');
    assert.equal(page.events.at(-1).type, 'turn.end');
    assert.equal(page.events.at(-1).turn, 30);
  });
  test(`${name}: canonical assistant.message compacts prior Claude deltas without assistant.attempt.end`, async t => {
    const f = await fixture(t, Hub);
    f.session.status = 'running';
    f.emit([
      { type: 'turn.start', turn: 1, origin: 'user', time: 1 },
      { type: 'assistant.attempt.start', attemptId: 'm1', turn: 1, step: 1, time: 2 },
      { type: 'assistant.delta', attemptId: 'm1', index: 0, time: 3, delta: { kind: 'reasoning', text: 'think 1' } },
      { type: 'assistant.delta', attemptId: 'm1', index: 0, time: 4, delta: { kind: 'reasoning', text: 'think 2' } },
      { type: 'assistant.message', seq: 1, attemptId: 'm1', turn: 1, step: 1, time: 5, canonical: true, blocks: [{ type: 'reasoning', text: 'think 1think 2' }] },
      // Subagent lane non-canonical message must not clear an active main attempt's deltas.
      { type: 'assistant.attempt.start', attemptId: 'm2', turn: 1, step: 2, time: 6 },
      { type: 'assistant.delta', attemptId: 'm2', index: 0, time: 7, delta: { kind: 'reasoning', text: 'live' } },
      { type: 'assistant.message', seq: 2, attemptId: 'm2', parentCallId: 'sub1', canonical: false, blocks: [{ type: 'text', text: 'lane' }] },
    ]);
    const attached = f.hub.attach(f.key, () => {});
    attached.detach();
    const m1Deltas = attached.events.filter(e => e.type === 'assistant.delta' && e.attemptId === 'm1');
    const m2Deltas = attached.events.filter(e => e.type === 'assistant.delta' && e.attemptId === 'm2');
    assert.equal(m1Deltas.length, 0, 'settled Claude attempt deltas must be compacted');
    assert.equal(m2Deltas.length, 1, 'still-streaming main attempt deltas must be retained');
    assert.ok(attached.events.some(e => e.type === 'turn.start'));
  });

  test(`${name}: a child ending its attempt cannot erase a parent or sibling draft`, async t => {
    const f = await fixture(t, Hub);
    const delta = { type: 'assistant.delta', attemptId: 'a1', index: 0, delta: { kind: 'text', text: 'live' } };
    f.emit([
      delta, { ...delta, parentCallId: 'left' }, { ...delta, parentCallId: 'right' },
      { type: 'assistant.attempt.end', attemptId: 'a1', parentCallId: 'left' },
    ]);
    const attached = f.hub.attach(f.key, () => {});
    attached.detach();
    assert.deepEqual(attached.events.filter(e => e.type === 'assistant.delta').map(e => e.parentCallId), [undefined, 'right']);
  });

  test(`${name}: child context usage does not evict the latest parent reading`, async t => {
    const f = await fixture(t, Hub);
    f.emit([
      { type: 'context.usage', used: 1 },
      { type: 'context.usage', used: 2 },
      { type: 'context.usage', used: 3, parentCallId: 'child' },
    ]);
    const attached = f.hub.attach(f.key, () => {});
    attached.detach();
    assert.deepEqual(attached.events.filter(e => e.type === 'context.usage').map(e => e.used), [2, 3]);
  });

  test(`${name}: a child disposing leaves the parent attached to its active turn`, async t => {
    const f = await fixture(t, Hub);
    f.session.status = 'running';
    f.emit([{ type: 'turn.start', turn: 1 }]);
    f.emit([{ type: 'session.status', status: 'disposed', parentCallId: 'child' }]);
    const attached = f.hub.attach(f.key, () => {});
    attached.detach();
    assert.equal(attached.activeTurn.turn, 1);
    assert.equal(attached.events.at(-1).parentCallId, 'child');
  });

  test(`${name}: child settings and synthetic model reports do not replace the parent’s settings`, async t => {
    const f = await fixture(t, Hub);
    f.session.capabilities.modes = { current: () => 'default', list: () => [] };
    f.emit([
      { type: 'session.ready', model: 'parent', title: 'Original' },
      { type: 'session.ready', model: 'other', title: 'Worker', parentCallId: 'child' },
      { type: 'mode.changed', modeId: 'plan', parentCallId: 'child' },
      { type: 'model.changed', model: '<synthetic>' },
    ]);
    const view = await f.hub.view(f.key);
    assert.deepEqual([view.model, view.title, view.capabilities.modes.current], ['parent', 'Original', 'default']);
  });

  test(`${name}: a refused model switch keeps the model the backend accepted`, async t => {
    const f = await fixture(t, Hub);
    f.session.capabilities.models = {
      list: async () => [], current: () => ({ model: 'old' }), set: async () => ({ kind: 'refused' }),
    };
    f.emit([{ type: 'model.changed', model: 'old' }]);
    assert.equal((await f.hub.setModel(f.key, 'declined')).kind, 'refused');
    assert.equal((await f.hub.view(f.key)).model, 'old');
  });

  test(`${name}: #4009 idle pushes and host.state identify the turn that actually ended`, async t => {
    const f = await fixture(t, Hub);
    const frames = [];
    const view = f.hub.attach(f.key, frame => frames.push(frame));
    const feed = f.hub.node.feed(`s/${f.key}`);
    const state = () => [...feed.entries.values()].map(([, body]) => body).find(e => e.type === 'host.state');
    f.emit([{ type: 'turn.start', turn: 1 }]);
    const first = frames.at(-1).activeTurn.turnToken;
    await f.hub.cancel(f.key, 'user', { instanceId: view.instanceId, turnToken: first });
    assert.equal(state().lastTurnToken, undefined);
    f.emit([{ type: 'turn.end', turn: 1 }]);
    assert.equal(frames.at(-1).lastTurnToken, first);
    assert.equal(state().lastTurnToken, first);
    f.emit([{ type: 'turn.start', turn: 2 }, { type: 'turn.end', turn: 1 }]);
    assert.equal(state().lastTurnToken, undefined);
    assert.equal(frames.at(-1).lastTurnToken, undefined);
    assert.equal(state().activeTurn.turn, 2);
    view.detach();
  });

  test(`${name}: host.state stays resident in feed across MAX_LOG trims so feed readers keep activeTurn for cancel`, async t => {
    const f = await fixture(t, Hub);
    f.session.status = 'running';
    f.emit([{ type: 'turn.start', turn: 1, origin: 'user', time: 1 }]);
    const feed = f.hub.node.feed(`s/${f.key}`);
    // Lower the feed cap on this instance to exercise real MAX_LOG trimming quickly.
    feed.maxEntries = 12;

    f.emit([{ type: 'assistant.attempt.start', attemptId: 'huge', turn: 1, step: 1, time: 2 }]);
    for (let i = 0; i < 30; i += 1) {
      f.emit([{ type: 'assistant.delta', attemptId: 'huge', index: 0, time: 3 + i, delta: { kind: 'reasoning', text: `r${i}` } }]);
    }

    const hostStates = [...feed.entries.values()].map(([, body]) => body).filter(e => e.type === 'host.state');
    assert.equal(hostStates.length, 1, 'host.state must remain resident after feed trims');
    assert.deepEqual(hostStates[0].activeTurn, { turn: 1, turnToken: 1 });

    // A linked client attaching after the trim still gets activeTurn from the feed and can cancel.
    const c = linkClient(f.hub, serve);
    t.after(() => c.drop());
    await c.link();
    const { result } = await c.request('attach', { key: f.key, feed: true });
    let seenState = null;
    c.node.subscribe(result.feed, {}, entries => {
      for (const [, body] of entries) if (body.type === 'host.state') seenState = body;
    });
    await settle();
    assert.ok(seenState, 'linked reader must observe host.state after trim');
    assert.deepEqual(seenState.activeTurn, { turn: 1, turnToken: 1 });

    const cancelled = await c.request('cancel', {
      key: f.key,
      target: { instanceId: seenState.instanceId, turnToken: seenState.activeTurn.turnToken },
    });
    assert.equal(cancelled.ok, true);
    assert.equal(cancelled.result.outcome, 'confirmed');
    assert.deepEqual(f.cancels, ['user']);
  });

  test(`${name}: subagent turn events with parentCallId do not clobber main-thread activeTurn`, async t => {
    const f = await fixture(t, Hub);
    f.session.status = 'running';
    f.emit([{ type: 'turn.start', turn: 1, origin: 'user', time: 1 }]);
    const before = f.hub.attach(f.key, () => {});
    before.detach();
    assert.deepEqual(before.activeTurn, { turn: 1, turnToken: 1 });

    f.emit([
      { type: 'turn.start', turn: 1, parentCallId: 'sub1', origin: 'system', time: 2 },
      { type: 'turn.end', turn: 1, parentCallId: 'sub1', reason: { kind: 'completed' }, time: 3 },
    ]);
    const after = f.hub.attach(f.key, () => {});
    after.detach();
    assert.deepEqual(after.activeTurn, { turn: 1, turnToken: 1 });
  });
}
