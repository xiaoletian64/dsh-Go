// A client that links as a node reads a session as a feed: over the channel's own
// socket, or over Remote, where frames come as a watch and go out as commands.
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
import { takeFrames, watchFrames } from '../bridge/dsh-go-bridge/lib/agents/link.js';
import { serve as serveBridge } from '../bridge/dsh-go-bridge/lib/agents/routes.js';

const settle = async () => { for (let i = 0; i < 12; i++) await new Promise(resolve => setImmediate(resolve)); };
const delta = text => ({ type: 'assistant.delta', attemptId: 'a1', delta: { kind: 'text', text } });

async function until(check) {
  for (let n = 0; n < 200; n++) {
    if (check()) return;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  assert.fail(`timed out waiting for ${check}`);
}

async function freshHost(t, Hub, { auth, vendor, slow } = {}) {
  const dataRoot = mkdtempSync(join(tmpdir(), 'agent-presence-'));
  const env = { DSH_HOME: join(dataRoot, 'dsh'), HOME: dataRoot, USERPROFILE: dataRoot };
  const saved = Object.fromEntries(Object.keys(env).map(key => [key, process.env[key]]));
  Object.assign(process.env, env);
  const calls = [], release = Promise.withResolvers();
  const signedIn = new Set();
  const backend = id => ({
    id, descriptor: { label: id },
    async open(target) {
      return {
        ref: { backendId: id, sessionId: 'local' }, cwd: target.cwd, status: 'idle',
        capabilities: { auth: { login: async () => { signedIn.add(id); } } },
        history: async () => [], subscribe: () => () => {}, dispose: async () => {},
      };
    },
    async detect() {
      calls.push(id);
      if (id === slow) await release.promise;
      return { installed: id !== 'claude', auth: signedIn.has(id) ? 'ok' : auth };
    },
  });
  const dsh = {
    owns: key => key.startsWith('dsh/'), sessions: () => [],
    agents: async () => [{ id: 'dsh', label: 'DSH' }],
  };
  let resolves = 0;
  const cliEnv = {
    invalidate() {},
    cachedEnv: () => process.env, cachedDelta: () => ({}),
    async resolve() { resolves++; return { env: process.env }; },
  };
  const hub = new Hub({ dataRoot, peers: [dsh], cliEnv, load: async () => ({
    ...vendor, claudeBackend: backend('claude'), codexBackend: backend('codex'),
    ACP_PRESETS: [{ key: 'qwen', label: 'Qwen', command: 'qwen', args: [] }],
    createAcpBackend: spec => backend(`acp:${spec.key}`),
  }) });
  t.after(async () => {
    release.resolve();
    await hub.dispose();
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    rmSync(dataRoot, { recursive: true, force: true });
  });
  await hub.rooms.ready;
  const here = () => [...hub.node.feed('hive').entries.values()].map(([, body]) => body.here).findLast(Boolean);
  const ids = () => here()?.agents.map(agent => agent.id);
  await settle();
  assert.deepEqual(ids(), ['dsh']);
  assert.deepEqual(here().sessions, []);
  assert.equal(resolves, 0, 'cold presence must not even resolve the CLI environment');
  return { hub, calls, here, ids, release, resolves: () => resolves };
}

async function fixture(t, Hub, options = {}) {
  const root = mkdtempSync(join(tmpdir(), 'agent-link-')), answered = [];
  let emit;
  const session = {
    ref: { backendId: 'claude', sessionId: 's1' }, cwd: root, status: 'idle',
    capabilities: { permissions: { respond: (...answer) => answered.push(answer) } },
    history: async () => [{ type: 'user.message', id: 'u1', text: 'before', source: 'user' }],
    subscribe(listener) { emit = listener; return () => {}; }, dispose: async () => {},
  };
  const hub = new Hub({ dataRoot: root, ...options, load: async () => ({
    claudeBackend: { id: 'claude', descriptor: { label: 'Claude' }, detect: async () => ({ installed: true }), open: async () => session },
    codexBackend: { id: 'codex', descriptor: { label: 'Codex' }, detect: async () => ({ installed: false }) },
    ACP_PRESETS: [],
    createAcpBackend: spec => ({ id: `acp:${spec.key}`, descriptor: { label: spec.label }, detect: async () => ({ installed: false }) }),
  }) });
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  const key = await hub.start({ backendId: 'claude', target: { kind: 'resume', sessionId: 's1', cwd: root } });
  return { hub, key, session, answered, emit: events => emit(events) };
}

/** A client on the channel's socket: commands get replies, arrays are frames. */
function client(hub, serve) {
  const socket = new EventEmitter(), replies = new Map(), node = new Node(`phone-${Math.random()}`);
  const early = []; // frames right behind the answer that names the host
  let link, id = 0;
  socket.close = () => {};
  socket.send = text => {
    const message = JSON.parse(text);
    if (Array.isArray(message)) link ? link.receive(message) : early.push(message); else if (message.id) replies.get(message.id)(message);
  };
  serve(socket, hub);
  const request = (op, fields = {}) => new Promise(resolve => { replies.set(++id, resolve); socket.emit('message', JSON.stringify({ id, op, ...fields })); });
  return { node, request, async link() {
    const { result } = await request('link', { node: node.id });
    link = node.link(result.node, frame => socket.emit('message', JSON.stringify(frame)));
    early.splice(0).forEach(link.receive);
    return result;
  }, drop() { link?.down(); socket.emit('close'); } };
}

for (const [name, Hub, serve] of [['host', HostHub, serveHost], ['bridge', BridgeHub, serveBridge]]) {
  test(`${name}: directory retries stop for pure relays and cancel on route loss`, async t => {
    const { hub } = await fixture(t, Hub, { peers: [] });
    await hub.rooms.ready;
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const watch = t.mock.method(hub.node, 'subscribe');
    const relay = client(hub, serve), gone = client(hub, serve);
    const opens = peer => watch.mock.calls.filter(call => call.arguments[0] === `${peer.node.id}/hive`).length;
    await relay.link();
    await gone.link();
    await settle();
    gone.drop();
    t.after(() => relay.drop());
    for (const delay of [2_000, 5_000, 10_000, 60_000]) {
      t.mock.timers.tick(delay);
      await settle();
    }
    assert.equal(opens(relay), 4);
    assert.equal(opens(gone), 1);
  });

  test(`${name}: a late phone directory becomes selectable on the same mesh route`, async t => {
    const { hub } = await fixture(t, Hub, { peers: [] });
    await hub.rooms.ready;
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const relay = client(hub, serve), ui = client(hub, serve);
    await relay.link();
    await ui.link();
    const phone = new Node('late-phone');
    let opens = 0;
    const a = phone.link(relay.node.id, frame => setImmediate(() => b.receive(frame)));
    const b = relay.node.link(phone.id, frame => {
      if (frame[0] === 'open' && frame[2] === 'late-phone/hive') opens++;
      setImmediate(() => a.receive(frame));
    });
    t.after(() => { a.down(); b.down(); relay.drop(); ui.drop(); });
    await settle();
    assert.equal(opens, 1);
    assert.equal(hub.node.reaches(phone.id), true);
    assert.equal(hub.peers.others.reaches('phone-1'), false);

    // The client can read a late feed, but room-open uses the Host's own directory.
    phone.feed('hive').append({
      here: { id: 'phone-1', name: 'Pixel', phone: true, agents: [{ id: 'dsh', label: 'DSH' }], sessions: [] },
    });
    const visible = [];
    ui.node.subscribe('late-phone/hive', {}, entries => visible.push(...entries.map(([, body]) => body.here.id)));
    await settle();
    assert.deepEqual(visible, ['phone-1']);
    t.mock.timers.tick(1_999);
    await settle();
    assert.equal(hub.peers.others.reaches('phone-1'), false);
    t.mock.timers.tick(1);
    await settle();
    assert.equal(hub.peers.others.reaches('phone-1'), true);
    assert.equal(hub.peers.others.nodeOf('phone-1'), phone.id);
    assert.deepEqual(hub.peers.others.agents().map(a => a.id), ['dsh@phone-1']);
    t.mock.timers.reset();
    const opened = await ui.request('room-open', { text: 'check phone', agents: ['claude', 'dsh@phone-1'], cwd: '/work' });
    assert.equal(opened.ok, true, JSON.stringify(opened));
    assert.ok(opened.result.room);
  });

  test(`${name}: a linked client reads the session's feed, and misses nothing when it comes back`, async t => {
    const f = await fixture(t, Hub), seen = [];
    let c = client(f.hub, serve); await c.link();
    const { result } = await c.request('attach', { key: f.key, feed: true });
    assert.equal(result.events, undefined);
    assert.equal(result.feed, `${f.hub.node.id}/s/${f.key}`);
    const read = (entries, { reset }) => { if (reset) seen.length = 0; seen.push(...entries.map(([, event]) => event).filter(event => !event.type.startsWith('host.'))); };
    const sub = c.node.subscribe(result.feed, {}, read);
    await settle();
    f.emit([{ type: 'turn.start', turn: 1 }, delta('hel')]); await settle();
    assert.deepEqual(seen.map(event => event.type), ['user.message', 'turn.start', 'assistant.delta']);
    assert.equal(f.hub.liveSessions()[0].clients, 1);
    const { epoch, after } = sub; c.drop(); await settle();
    assert.equal(f.hub.liveSessions()[0].clients, 0);
    f.emit([delta('lo'), { type: 'assistant.message', attemptId: 'a1', blocks: [] }, { type: 'assistant.attempt.end', attemptId: 'a1', outcome: 'committed' }, { type: 'turn.end', turn: 1, reason: { kind: 'completed' } }]);
    c = client(f.hub, serve); await c.link(); seen.length = 0;
    c.node.subscribe(result.feed, { epoch, after }, read); await settle();
    assert.deepEqual(seen.map(event => event.type), ['assistant.message', 'assistant.attempt.end', 'turn.end'], 'the words streamed meanwhile are in the message');
    c.drop();
  });

  test(`${name}: the turn that runs, and the end, are told on the feed`, async t => {
    const f = await fixture(t, Hub), c = client(f.hub, serve), told = []; await c.link();
    const { result } = await c.request('attach', { key: f.key, feed: true });
    c.node.subscribe(result.feed, {}, entries => told.push(...entries.map(([, event]) => event).filter(event => event.type.startsWith('host.'))));
    await settle(); f.emit([{ type: 'turn.start', turn: 1 }]); await settle();
    assert.deepEqual(told.at(-1).activeTurn, { turn: 1, turnToken: 1 });
    f.emit([{ type: 'turn.end', turn: 1, reason: { kind: 'completed' } }]); await settle();
    assert.equal(told.at(-1).activeTurn, null);
    await f.hub.close(f.key); await settle();
    assert.deepEqual(told.at(-1), { type: 'host.closed', reason: 'closed' });
    let gone = 0; c.node.subscribe(result.feed, {}, () => {}, { onGone: () => { gone += 1; } }); await settle();
    assert.equal(gone, 1);
  });

  test(`${name}: the first answer to an approval counts, the second is told what it was`, async t => {
    const f = await fixture(t, Hub), c = client(f.hub, serve), ask = kind => c.request('permission', { key: f.key, requestId: 'r1', decision: { kind } });
    assert.deepEqual((await ask('reject')).result, {});
    f.emit([{ type: 'permission.settled', requestId: 'r1', outcome: 'rejected' }]);
    assert.deepEqual((await ask('allow-once')).result, { already: 'rejected' });
    assert.equal(f.answered.length, 1);
  });

  test(`${name}: a session somebody reads is not idle`, async t => {
    const f = await fixture(t, Hub), c = client(f.hub, serve); await c.link();
    const { result } = await c.request('attach', { key: f.key, feed: true });
    const sub = c.node.subscribe(result.feed, {}, () => {}); await settle();
    await f.hub.settings({ idleMinutes: 0 });
    assert.equal(f.hub.liveSessions().length, 1);
    sub.close(); await settle();
    assert.equal(f.hub.liveSessions().length, 0);
  });
}

test('over Remote the same frames go through a watch and commands', async t => {
  const f = await fixture(t, BridgeHub), node = new Node('phone'), stop = new AbortController(), frames = watchFrames(f.hub, 'phone', [stop.signal]), seen = [];
  const { value: hello } = await frames.next();
  assert.deepEqual(hello, { v: 1, node: f.hub.node.id });
  const link = node.link(hello.node, frame => setImmediate(() => { try { takeFrames(f.hub, { node: 'phone', frames: [JSON.parse(JSON.stringify(frame))] }); } catch { /* the link is gone */ } }));
  const pumping = (async () => { for await (const { frames: batch } of { [Symbol.asyncIterator]: () => frames }) for (const frame of batch) link.receive(JSON.parse(JSON.stringify(frame))); })();
  node.subscribe(`${f.hub.node.id}/s/${f.key}`, {}, entries => seen.push(...entries.map(([, event]) => event.type)));
  await settle(); f.emit([delta('hi')]); await settle();
  assert.deepEqual(seen.filter(type => !type.startsWith('host.')), ['user.message', 'assistant.delta']);
  stop.abort(); await pumping; await settle();
  assert.equal(f.hub.node.links.size, 0);
  assert.throws(() => takeFrames(f.hub, { node: 'phone', frames: [] }), { code: 'link-lost' });
});

test('leaving a Remote link nothing comes over does not wait for a frame', async t => {
  const f = await fixture(t, BridgeHub), frames = watchFrames(f.hub, 'phone');
  await frames.next(); await frames.next();
  const waiting = frames.next(); await settle();
  await frames.return(); await waiting;
  assert.equal(f.hub.node.links.size, 0);
});

test('host relays neighbour hive, talk and room feeds to a linked desktop UI client while blocking private session feeds', async t => {
  const f = await fixture(t, HostHub, { peers: [] });
  await f.hub.rooms.ready;

  // Phone's local bridge publishes hive (with phone: true), talk, a room, and a private session feed.
  const phoneBridge = new Node('phone-bridge');
  phoneBridge.feed('hive').append({
    here: { id: 'phone-1', name: 'Pixel', phone: true, agents: [{ id: 'dsh', label: 'DSH' }], sessions: [] },
  }, { k: 'here', x: 'here' });
  phoneBridge.feed('hive').append({ room: 'r-phone', title: 'phone work', nodes: ['phone-1'] }, { k: 'r/r-phone', x: 'r/r-phone' });
  phoneBridge.feed('t/r-phone').append({ id: '1.phone-1.1', at: [1, 'phone-1'], time: 1, by: 'you', open: { title: 'phone work', cwd: '/phone' } });
  phoneBridge.feed('talk').append({ time: 2, from: 'dsh/1', to: 'claude/1', kind: 'note', text: 'hello from phone' });
  phoneBridge.feed('s/dsh/1').append({ type: 'user.message', text: 'private chat' });

  // Phone app links phoneBridge <-> desktop agent-host over the channel.
  // Deliberately permissive relay proves desktop's own hub.node enforces the no-private-chat relay fence.
  const phoneRelay = client(f.hub, serveHost);
  await phoneRelay.link();
  let bridgeUp = true;
  const linkA = phoneBridge.link(phoneRelay.node.id, frame => {
    const copy = JSON.parse(JSON.stringify(frame));
    setImmediate(() => bridgeUp && linkB.receive(copy));
  });
  const linkB = phoneRelay.node.link(phoneBridge.id, frame => {
    const copy = JSON.parse(JSON.stringify(frame));
    setImmediate(() => bridgeUp && linkA.receive(copy));
  });
  t.after(() => { bridgeUp = false; linkA.down(); linkB.down(); phoneRelay.drop(); });

  // Desktop UI links to its own agent-host over the channel and subscribes to the phone neighbour.
  const desktopUi = client(f.hub, serveHost);
  t.after(() => desktopUi.drop());
  await desktopUi.link();
  await settle();
  assert.equal(desktopUi.node.reaches('phone-bridge'), true);

  const hiveEntries = [], talkEntries = [], roomEntries = [], privateEntries = [];
  let privateGone = false;
  desktopUi.node.subscribe('phone-bridge/hive', {}, entries => hiveEntries.push(...entries.map(([, body]) => body)));
  desktopUi.node.subscribe('phone-bridge/talk', {}, entries => talkEntries.push(...entries.map(([, body]) => body)));
  desktopUi.node.subscribe('phone-bridge/t/r-phone', {}, entries => roomEntries.push(...entries.map(([, body]) => body)));
  desktopUi.node.subscribe('phone-bridge/s/dsh/1', {}, entries => privateEntries.push(...entries), { onGone: () => { privateGone = true; } });
  await settle();

  assert.equal(hiveEntries.find(e => e.here)?.here.id, 'phone-1');
  assert.equal(hiveEntries.find(e => e.here)?.here.phone, true);
  assert.equal(talkEntries[0]?.text, 'hello from phone');
  assert.equal(roomEntries[0]?.open?.title, 'phone work');
  assert.deepEqual(privateEntries, []);
  assert.equal(privateGone, true, 'hub.node must never relay another host\'s private s/* feed');

  // Desktop UI can open a cross-device room targeting the discovered phone agent.
  const opened = await desktopUi.request('room-open', { text: 'check phone', agents: ['claude', 'dsh@phone-1'], cwd: '/work' });
  assert.equal(opened.ok, true, JSON.stringify(opened));
  assert.ok(opened.result.room);
});

for (const [name, marker] of [['Android', 'DSH_GO_RUNTIME_ROOT'], ['iOS/OHOS', 'DSH_GO_OHOS_NATIVE_LIBRARY_DIR'], ['desktop', undefined]]) {
  test(`${name}: an empty host advertises native DSH without scanning`, async t => {
    for (const key of ['DSH_GO_RUNTIME_ROOT', 'DSH_GO_OHOS_NATIVE_LIBRARY_DIR', 'IS_SANDBOX', 'MCP_TOOL_TIMEOUT']) {
      const saved = process.env[key];
      t.after(() => { if (saved === undefined) delete process.env[key]; else process.env[key] = saved; });
      if (key === marker) process.env[key] = '/fixture-phone'; else delete process.env[key];
    }
    const f = await freshHost(t, marker ? BridgeHub : HostHub);
    assert.equal(f.here().phone, marker ? true : undefined);
    assert.deepEqual(f.calls, []);
  });
}

test('Hive fills selective scan gaps, then probes only TTL-expired backends', async t => {
  t.mock.timers.enable({ apis: ['Date'], now: 10_000 });
  const f = await freshHost(t, HostHub);
  await f.hub.list({ only: ['claude'], cwd: '/other', locale: 'zh' });
  assert.deepEqual(f.calls, ['claude']);
  t.mock.timers.tick(5_000);
  const { agents } = await f.hub.peers.around();
  assert.deepEqual(agents.map(a => a.id), ['codex', 'acp:qwen', 'dsh']);
  assert.deepEqual(f.calls, ['claude', 'codex', 'acp:qwen']);
  t.mock.timers.tick(25_000);
  await f.hub.peers.around({ passive: true });
  assert.equal(f.calls.length, 3);
  f.hub.rooms.look({ discover: true });
  await until(() => f.calls.length > 3);
  assert.deepEqual(f.calls.slice(3), ['claude']);
  t.mock.timers.tick(5_000);
  await f.hub.peers.around();
  assert.deepEqual(f.calls.slice(4), ['codex', 'acp:qwen']);
});

test('socket link publishes DSH before a slow probe, then updates the subscribed client once', async t => {
  const f = await freshHost(t, HostHub, { slow: 'codex' });
  await f.hub.list({ only: ['claude'] });
  const c = client(f.hub, serveHost), seen = [];
  t.after(() => c.drop());
  await c.link();
  c.node.subscribe(`${f.hub.node.id}/hive`, {}, entries => {
    for (const [, { here }] of entries) if (here) seen.push(here.agents.map(a => a.id));
  });
  await until(() => seen.length && f.calls.includes('codex'));
  assert.deepEqual(seen[0], ['dsh']);
  f.hub.rooms.look({ discover: true });
  f.hub.rooms.look({ discover: true });
  await settle();
  assert.equal(f.resolves(), 2, 'the selective list and one shared link scan');
  f.release.resolve();
  await until(() => seen.at(-1)?.includes('codex'));
  assert.deepEqual(seen.at(-1), ['codex', 'acp:qwen', 'dsh']);
  f.hub.rooms.look({ discover: true });
  await settle();
  assert.deepEqual(f.calls, ['claude', 'codex', 'acp:qwen']);
});

test('Remote watch discovers before the first client frame and disposal waits for background detection', async t => {
  const f = await freshHost(t, BridgeHub, { slow: 'codex' });
  const frames = watchFrames(f.hub, 'remote');
  assert.equal((await frames.next()).value.node, f.hub.node.id);
  await until(() => f.calls.includes('codex'));
  assert.deepEqual(f.ids(), ['dsh']);
  await frames.return();
  let disposed = false;
  const stopping = f.hub.dispose().then(() => { disposed = true; });
  await settle();
  assert.equal(disposed, false);
  f.release.resolve();
  await stopping;
  f.hub.peers.discover();
  await settle();
  assert.equal(f.resolves(), 1);
  assert.deepEqual(f.ids(), ['dsh']);
});

test('host keys and bound model channels make installed agents available without account auth', async t => {
  const vendor = await import('../agent-host/lib/vendor/agent-backends/agent-backends.mjs');
  const f = await freshHost(t, HostHub, { vendor, auth: 'missing' });
  const key = 'sk-test-0000000000000000wxyz';
  await f.hub.saveApiKey('codex', { name: 'Relay', key, baseUrl: 'https://relay.example.com/v1' });
  await until(() => f.ids().includes('codex'));
  assert.deepEqual(f.ids(), ['codex', 'dsh']);
  await f.hub.useApiKey('codex', null);
  await until(() => !f.ids().includes('codex'));
  await f.hub.useApiKey('codex', 'relay');
  await until(() => f.ids().includes('codex'));
  await f.hub.removeApiKey('codex', 'relay');
  await until(() => !f.ids().includes('codex'));
  await f.hub.saveChannel({
    name: 'Qwen', key, transport: 'direct', models: ['qwen'],
    endpoints: { openai: 'https://relay.example.com/v1' },
  });
  await f.hub.useChannel('qwen', 'acp:qwen', true);
  await until(() => f.ids().includes('acp:qwen'));
  assert.deepEqual(f.ids(), ['acp:qwen', 'dsh']);
  assert.ok(!JSON.stringify(f.here()).includes(key));
  await f.hub.useChannel('qwen', 'acp:qwen', false);
  await until(() => !f.ids().includes('acp:qwen'));
});

test('a successful in-session login publishes the newly signed-in backend without reconnecting', async t => {
  const f = await freshHost(t, HostHub, { auth: 'missing' });
  await f.hub.list();
  const key = await f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: process.cwd() } });
  await until(() => f.here().sessions.some(s => s.key === key));
  assert.deepEqual(f.ids(), ['dsh']);
  await f.hub.auth(key, 'login');
  await until(() => f.ids().includes('codex'));
  assert.deepEqual(f.ids(), ['codex', 'dsh']);
});

test('restored route metadata alone cannot advertise a backend with missing credentials', async t => {
  const vendor = await import('../agent-host/lib/vendor/agent-backends/agent-backends.mjs');
  const refs = new Map();
  let reads = 0;
  const fileChannelTokens = () => ({
    read: id => { reads++; return refs.get(id); }, write: (id, value) => refs.set(id, value), erase: id => refs.delete(id),
  });
  const f = await freshHost(t, HostHub, { vendor: { ...vendor, fileChannelTokens }, auth: 'missing' });
  const key = 'sk-test-0000000000000000wxyz';
  await f.hub.saveApiKey('codex', { name: 'Relay', key, baseUrl: 'https://relay.example.com/v1' });
  await f.hub.saveChannel({
    name: 'Qwen', key, transport: 'direct', models: ['qwen'],
    endpoints: { openai: 'https://relay.example.com/v1' },
  });
  await f.hub.useChannel('qwen', 'acp:qwen', true);
  await until(() => f.ids().includes('codex') && f.ids().includes('acp:qwen'));
  refs.clear();
  const rows = await f.hub.list({ refresh: true });
  assert.ok(rows.find(row => row.id === 'codex').apiKey);
  assert.ok(rows.find(row => row.id === 'acp:qwen').activeChannel);
  const { agents } = await f.hub.peers.around({ passive: true });
  assert.deepEqual(agents.map(agent => agent.id), ['dsh']);
  const after = reads;
  await f.hub.peers.around({ passive: true });
  assert.equal(reads, after, 'passive updates reuse detection without reopening the credential store');
});

test('a custom agent added during discovery is probed and removed from Hive on deletion', async t => {
  const f = await freshHost(t, HostHub, { slow: 'codex' });
  f.hub.rooms.look({ discover: true });
  await until(() => f.calls.includes('codex'));
  const { id } = await f.hub.addCustomAgent({ label: 'Extra', command: 'extra', args: [] });
  f.release.resolve();
  await until(() => f.ids().includes(id));
  assert.deepEqual(f.calls, ['claude', 'codex', 'acp:qwen', id]);
  await f.hub.removeCustomAgent(id);
  await until(() => !f.ids().includes(id));
});
