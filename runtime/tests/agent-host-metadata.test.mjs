// A session's model and title follow its latest events, even after the log that set them is clipped.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentHub } from '../agent-host/lib/agents/hub.js';

const ready = (model, title) => ({ type: 'session.ready', sessionId: 's1', cwd: '/w', model, title });
const changed = model => ({ type: 'model.changed', model, source: 'settings' });
const renamed = title => ({ type: 'session.title', title, source: 'auto' });

function view(hub, key) {
  const { model, title, events, detach } = hub.attach(key, () => {});
  detach();
  return { model, title, events };
}

async function fixture(t, seed, backendId = 'codex') {
  const root = mkdtempSync(join(tmpdir(), 'agent-metadata-'));
  const listeners = new Set();
  const session = {
    ref: { backendId, sessionId: 's1' }, cwd: '/w', status: 'idle', capabilities: {},
    history: async () => seed,
    subscribe(listener) { listeners.add(listener); return () => listeners.delete(listener); },
    emit(batch) { for (const listener of listeners) listener(batch); },
    async dispose() { session.status = 'disposed'; },
  };
  const hub = new AgentHub({ dataRoot: root, load: async () => ({
    claudeBackend: { id: 'claude', open: async () => session }, codexBackend: { id: 'codex', open: async () => session }, ACP_PRESETS: [],
  }) });
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  const key = await hub.start({ backendId, target: { kind: 'create', cwd: '/w' } });
  return { hub, session, key };
}

test('history sets the model from its last change and the title from session.ready', async t => {
  const seed = [ready('initial', 'saved title'), changed('resumed')];
  const { hub, key } = await fixture(t, seed);
  assert.deepEqual(view(hub, key), { model: 'resumed', title: 'saved title', events: seed });
});

test('live changes are current when observers see them; a later ready without a title keeps it', async t => {
  const { hub, session, key } = await fixture(t, [ready('initial', 'saved title')]);
  const seen = [];
  const { detach } = hub.attach(key, frame => { if (frame.op === 'events') seen.push(view(hub, key)); });
  t.after(detach);
  session.emit([changed('next'), renamed('new title')]);
  assert.deepEqual([seen[0].model, seen[0].title], ['next', 'new title']);
  session.emit([{ type: 'session.reset', trigger: 'clear-context' }, ready('after reset')]);
  assert.deepEqual([view(hub, key).model, view(hub, key).title], ['after reset', 'new title']);
});

test('model and title survive clipping the events that set them', async t => {
  const { hub, session, key } = await fixture(t, [ready('initial', 'saved title'), changed('current'), renamed('current title')]);
  session.emit(Array.from({ length: 20_001 }, (_, i) => ({ type: 'notice', level: 'info', text: String(i) })));
  const snapshot = view(hub, key);
  assert.ok(snapshot.events.every(event => event.type === 'notice'));
  assert.deepEqual([snapshot.model, snapshot.title], ['current', 'current title']);
  assert.deepEqual([hub.liveSessions()[0].model, hub.liveSessions()[0].title], ['current', 'current title']);
});

test('model, mode and effort use the same refreshed menu when a provider resolves a suffix', async t => {
  const base = 'ccs-claude-demo--flash';
  const option = { id: base + '[1m]', label: 'Flash' };
  const { hub, session, key } = await fixture(t, [ready(base)]);
  let listed = false;
  session.capabilities.models = {
    async list() { listed = true; return [option]; },
    current: () => ({ model: listed ? option.id : base }),
  };
  session.capabilities.modes = {
    list: () => listed ? [{ id: 'auto', label: 'Auto' }] : [],
    current: () => 'default',
  };
  session.capabilities.effort = {
    levels: () => listed ? [{ id: 'max', label: 'Max' }] : [],
    current: () => 'max',
  };
  const caps = await hub.capabilities(key);
  assert.equal(caps.models.current, option.id);
  assert.deepEqual(caps.models.options, [option]);
  assert.equal(caps.modes.options[0].id, 'auto');
  assert.equal(caps.effort.levels[0].id, 'max');
  assert.equal(view(hub, key).model, base); // The raw reply remains intact.
});

test('a Claude model switch returns the new model’s levels without refreshing the catalog', async t => {
  const extended = 'ccs-claude-demo--flash[1m]';
  const { hub, session, key } = await fixture(t, [ready('plain')], 'claude');
  let active = 'plain';
  session.capabilities.models = {
    current: () => ({ model: active }),
    async set({ model }) {
      if (model === 'invalid') return { kind: 'refused' };
      active = model;
      return { kind: 'switched' };
    },
  };
  const levels = [{ id: 'low', label: 'Low' }, { id: 'max', label: 'Max' }];
  session.capabilities.effort = {
    levels: () => active === extended ? levels : [],
    current: () => active === extended ? 'low' : undefined,
  };
  assert.deepEqual(await hub.setModel(key, extended), { kind: 'switched', effort: { current: 'low', levels } });
  assert.deepEqual(await hub.setModel(key, 'invalid'), { kind: 'refused' });
  assert.deepEqual(await hub.setModel(key, 'plain'), { kind: 'switched', effort: { current: null, levels: [] } });
});

test('#4516 Codex reports model-specific levels to connected and cached pickers', async t => {
  const { hub, session, key } = await fixture(t, [ready('extended')]);
  const rows = { extended: ['max', 'ultra', 'persistent'], compact: ['low', 'xhigh'], plain: [] };
  const levels = id => rows[id].map(id => ({ id, label: id }));
  let active = 'extended';
  session.capabilities.models = {
    current: () => ({ model: active }),
    list: async () => Object.keys(rows).map(id => ({ id, label: id })),
    async set({ model }) { active = model; return { kind: 'switched' }; },
  };
  session.capabilities.effort = {
    levels: () => levels(active),
    current: () => rows[active][0],
    forModel: ({ model }) => ({ levels: levels(model) }),
  };
  const { models } = await hub.capabilities(key);
  assert.deepEqual(models.options.map(row => row.efforts), Object.keys(rows).map(levels));
  assert.deepEqual((await hub.modelMenu('codex')).models.options, models.options);
  assert.deepEqual(await hub.setModel(key, 'compact'), { kind: 'switched', effort: { current: 'low', levels: levels('compact') } });
  assert.deepEqual(await hub.setModel(key, 'plain'), { kind: 'switched', effort: { current: null, levels: [] } });
});
