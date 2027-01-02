// Session ops for capabilities some backends have and others lack: goals,
// subagents, context detail, MCP control and rename. Each reaches the
// backend's own capability, or is `unsupported` without it.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { createAgentCommands as hostCommands, runAgentCommand as hostRun } from '../agent-host/lib/agents/commands.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';
import { createAgentCommands as bridgeCommands, runAgentCommand as bridgeRun } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

const ok = reply => { assert.equal(reply.ok, true, JSON.stringify(reply.error)); return reply.result; };
const failed = (reply, code) => { assert.equal(reply.ok, false); assert.equal(reply.error.code, code, reply.error.message); };

const image = { id: 'img1', width: 2, height: 3, mediaType: 'image/png', read: async () => new Uint8Array([1]) };

/** Every capability these ops reach, recording what each was asked. */
function fullCapabilities(calls) {
  const record = name => async (...args) => { calls.push([name, ...args]); };
  return {
    goals: { set: record('goal.set'), pause: record('goal.pause'), resume: record('goal.resume'), clear: record('goal.clear') },
    subagents: {
      async interrupt(agentId) { calls.push(['subagent.interrupt', agentId]); return agentId === 'known'; },
      async history(agentId, window) {
        calls.push(['subagent.history', agentId, window]);
        return {
          events: [
            { type: 'assistant.message', id: 'm1', parentCallId: 'task1', text: 'looked', images: [image] },
            { type: 'tool.call', callId: 'c1', parentCallId: 'task1', name: 'Read' },
          ],
          parentAgentId: null, uuids: ['u1', 'u2'], hasOlder: true, skippedFromStart: 40, sourceCursor: 'next',
        };
      },
    },
    context: { async usage(detail) {
      calls.push(['context', detail]);
      return { used: 10, max: 100, categories: [], ...(detail === 'full' ? { files: [{ path: '/work/CLAUDE.md', tokens: 4 }] } : {}) };
    } },
    mcp: { status: async () => [], reconnect: record('mcp.reconnect'), toggle: record('mcp.toggle') },
    rename: { rename: record('rename') },
    fork: { fork: async () => ({ backendId: 'claude', sessionId: 'copy' }) },
    rewind: { rewind: async () => ({ kind: 'refused', reason: 'no' }) },
  };
}

function fixture(t, Hub, commands, run, catalog, codex = {}, claudeCatalog) {
  const root = mkdtempSync(join(tmpdir(), 'agent-session-ops-'));
  const calls = [];
  const state = { status: 'idle' };
  const backend = (id, capabilities) => ({ id, descriptor: { label: id }, detect: async () => ({ installed: true }), async open(target) {
    return {
      ref: { backendId: id, sessionId: target.sessionId }, cwd: root, get status() { return state.status; }, capabilities,
      history: async () => [], subscribe: () => () => {}, dispose: async () => {},
    };
  } });
  const hub = new Hub({ dataRoot: root, maxLive: 8, load: async () => ({
    claudeBackend: { ...backend('claude', fullCapabilities(calls)), catalog: claudeCatalog },
    // Codex reloads every MCP server at once and cannot turn one off.
    codexBackend: { ...backend('codex', { ...codex, mcp: { status: async () => [], reconnect: async () => {} } }), catalog },
    ACP_PRESETS: [], useClaudeSdkModule(url) { state.sdk = url; },
  }) });
  const ops = commands(hub);
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  return { root, hub, calls, state, call: message => run(ops, message),
    async open(backendId) {
      const key = await hub.start({ backendId, target: { kind: 'resume', sessionId: 's1', cwd: root } });
      calls.length = 0; // opening reads the context once by itself
      return key;
    } };
}

for (const [name, Hub, commands, run] of [['host', HostHub, hostCommands, hostRun], ['bridge', BridgeHub, bridgeCommands, bridgeRun]]) {
  test(name + ' #3872 only the managed SDK can be removed, never a shared CLI or a live session', async t => {
    const f = fixture(t, Hub, commands, run);
    const sdk = join(f.root, 'claude-sdk', 'node_modules', '@anthropic-ai', 'claude-agent-sdk');
    const external = join(f.root, 'claude');
    const request = { op: 'remove-component', backend: 'claude' };
    const listed = async () => (await f.hub.list({ only: [] })).find(b => b.id === 'claude');
    mkdirSync(sdk, { recursive: true });
    writeFileSync(join(sdk, 'package.json'), '{"version":"0.3.346"}');
    writeFileSync(external, 'separate executable');
    assert.equal((await listed()).canRemoveComponent, true);
    assert.ok(f.state.sdk);
    failed(await f.call({ ...request, backend: 'codex' }), 'unsupported');
    await f.open('claude');
    failed(await f.call(request), 'busy');
    assert.equal(existsSync(sdk), true);
    await f.hub.close('claude/s1');
    ok(await f.call(request));
    assert.equal(existsSync(sdk), false);
    assert.equal(f.state.sdk, undefined);
    assert.equal((await listed()).canRemoveComponent, undefined);
    assert.equal(readFileSync(external, 'utf8'), 'separate executable');
    failed(await f.call(request), 'unsupported');
  });

  test(`${name}: Codex archives a stored thread and refreshes cached catalogs in every scope`, async t => {
    const rows = new Set(['s1', 's2']);
    const calls = [];
    const catalog = {
      deleteAction: 'archive',
      async list() { return [...rows].map(id => ({ id, title: { text: id }, cwd: '/work' })); },
      async delete(id, cwd) { calls.push([id, cwd]); rows.delete(id); },
    };
    const f = fixture(t, Hub, commands, run, catalog);
    const info = await f.hub.list({ only: [] });
    assert.equal(info.find(b => b.id === 'codex').canArchiveSessions, true);
    assert.equal(info.find(b => b.id === 'claude').canArchiveSessions, undefined);
    for (const cwd of [undefined, '/work']) await f.hub.sessions('codex', { cwd });
    const archive = { op: 'session-archive', backend: 'codex', sessionId: 's2', cwd: '/work' };
    failed(await f.call({ ...archive, sessionId: '' }), 'bad-request');
    failed(await f.call({ ...archive, backend: 'claude' }), 'unsupported');
    ok(await f.call(archive));
    assert.deepEqual(calls, [['s2', '/work']]);
    for (const cwd of [undefined, '/work']) {
      const after = await f.hub.sessions('codex', { cwd, cached: true });
      assert.deepEqual(after.map(s => s.id), ['s1']);
    }
    await f.open('codex');
    failed(await f.call({ ...archive, sessionId: 's1' }), 'session-live');
    assert.equal(calls.length, 1);
  });

  test(`${name}: only a saved, idle Claude session in the chosen folder can be deleted`, async t => {
    const rows = new Set(['s1', 's2']);
    const calls = [];
    const catalog = {
      async list() { return [...rows].map(id => ({ id, title: { text: id }, cwd: '/work' })); },
      async info(id) { if (rows.has(id)) return { id, cwd: '/work' }; },
      async delete(id, cwd) { calls.push([id, cwd]); rows.delete(id); },
    };
    const f = fixture(t, Hub, commands, run, { ...catalog, deleteAction: 'archive' }, {}, catalog);
    const info = await f.hub.list({ only: [] });
    assert.equal(info.find(b => b.id === 'claude').canDeleteSessions, true);
    assert.equal(info.find(b => b.id === 'codex').canDeleteSessions, undefined);
    for (const cwd of [undefined, '/work']) await f.hub.sessions('claude', { cwd });
    const request = { op: 'session-delete', backend: 'claude', sessionId: 's2', cwd: '/work' };
    failed(await f.call({ ...request, sessionId: '' }), 'bad-request');
    failed(await f.call({ ...request, backend: 'codex' }), 'unsupported');
    failed(await f.call({ ...request, op: 'session-archive' }), 'unsupported');
    failed(await f.call({ ...request, cwd: '/other' }), 'session-not-found');
    failed(await f.call({ ...request, sessionId: 'gone' }), 'session-not-found');
    assert.deepEqual(calls, []);
    ok(await f.call(request));
    assert.deepEqual(calls, [['s2', '/work']]);
    for (const cwd of [undefined, '/work']) {
      const after = await f.hub.sessions('claude', { cwd, cached: true });
      assert.deepEqual(after.map(s => s.id), ['s1']);
    }
    await f.open('claude');
    failed(await f.call({ ...request, sessionId: 's1' }), 'session-live');
    assert.equal(calls.length, 1);
  });

  test(`${name}: an unmarked delete method never qualifies for archiving`, async t => {
    let deleted = false;
    const f = fixture(t, Hub, commands, run, { async delete() { deleted = true; } });
    failed(await f.call({ op: 'session-archive', backend: 'codex', sessionId: 's1' }), 'unsupported');
    assert.equal(deleted, false);
  });

  test(`${name}: capabilities flag each op where it works and only there`, async t => {
    const f = fixture(t, Hub, commands, run);
    const flags = ['goals', 'subagents', 'subagentHistory', 'mcpReconnect', 'mcpToggle', 'rename', 'fork', 'rewind'];
    const pick = caps => Object.fromEntries(flags.map(flag => [flag, caps[flag]]));
    assert.deepEqual(pick(ok(await f.call({ op: 'capabilities', key: await f.open('claude') }))), Object.fromEntries(flags.map(flag => [flag, true])));
    assert.deepEqual(pick(ok(await f.call({ op: 'capabilities', key: await f.open('codex') }))), {
      goals: false, subagents: false, subagentHistory: false, mcpReconnect: true, mcpToggle: false, rename: false, fork: false, rewind: false,
    });
  });

  test(`${name}: fork copies only idle sessions, refreshes the catalog and leaves the original open`, async t => {
    const rows = ['s1'];
    const f = fixture(t, Hub, commands, run, {
      async list() { return rows.map(id => ({ id, title: { text: id }, cwd: '/work' })); },
    }, {
      fork: { async fork(...args) {
        assert.deepEqual(args, []);
        rows.push('s2');
        return { backendId: 'codex', sessionId: 's2' };
      } },
    });
    const key = await f.open('codex');
    assert.equal(ok(await f.call({ op: 'capabilities', key })).sessionFork, true);
    const fork = { op: 'session-fork', key };
    for (const status of ['running', 'requires-action']) {
      f.state.status = status;
      failed(await f.call(fork), 'busy');
    }
    f.state.status = 'idle';
    const list = async cached => (await f.hub.sessions('codex', { cached })).map(s => s.id);
    assert.deepEqual(await list(false), ['s1']);
    assert.deepEqual(ok(await f.call(fork)), { backendId: 'codex', sessionId: 's2' });
    assert.deepEqual(await list(true), ['s1', 's2']);
    assert.deepEqual(f.hub.liveSessions().map(row => row.key), [key]);
    const claude = await f.open('claude');
    assert.deepEqual(ok(await f.call({ op: 'session-fork', key: claude })), { backendId: 'claude', sessionId: 'copy' });
    const old = fixture(t, Hub, commands, run);
    const unsupported = await old.open('codex');
    assert.equal(ok(await old.call({ op: 'capabilities', key: unsupported })).sessionFork, false);
    failed(await old.call({ op: 'session-fork', key: unsupported }), 'unsupported');
  });

  test(`${name}: goals are set with an objective and budget, paused, resumed and cleared`, async t => {
    const f = fixture(t, Hub, commands, run);
    const key = await f.open('claude');
    assert.deepEqual(ok(await f.call({ op: 'goal', key, action: 'set', objective: 'ship it', tokenBudget: 50000 })), {});
    ok(await f.call({ op: 'goal', key, action: 'set', objective: 'ship it' }));
    for (const action of ['pause', 'resume', 'clear']) ok(await f.call({ op: 'goal', key, action }));
    assert.deepEqual(f.calls, [
      ['goal.set', 'ship it', { tokenBudget: 50000 }], ['goal.set', 'ship it', undefined],
      ['goal.pause'], ['goal.resume'], ['goal.clear'],
    ]);
    failed(await f.call({ op: 'goal', key, action: 'set', objective: '  ' }), 'bad-request');
    failed(await f.call({ op: 'goal', key, action: 'set', objective: 'x', tokenBudget: 0 }), 'bad-request');
    failed(await f.call({ op: 'goal', key, action: 'finish' }), 'bad-request');
    assert.equal(f.calls.length, 5);
    failed(await f.call({ op: 'goal', key: await f.open('codex'), action: 'pause' }), 'unsupported');
  });

  test(`${name}: a subagent is stopped by its id, and its older transcript comes in pages`, async t => {
    const f = fixture(t, Hub, commands, run);
    const key = await f.open('claude');
    assert.deepEqual(ok(await f.call({ op: 'subagent-stop', key, agentId: 'known' })), { stopped: true });
    assert.deepEqual(ok(await f.call({ op: 'subagent-stop', key, agentId: 'gone' })), { stopped: false });
    const { events, ...paging } = ok(await f.call({ op: 'subagent-history', key, agentId: 'task1' }));
    // The lane's events as live traffic carries them: images as descriptors, readable from the session.
    assert.deepEqual(events[0].images, [{ id: 'img1', width: 2, height: 3, mediaType: 'image/png' }]);
    assert.equal(f.hub.image(key, 'img1'), image);
    assert.deepEqual(paging, { parentAgentId: null, uuids: ['u1', 'u2'], hasOlder: true, skippedFromStart: 40, sourceCursor: 'next' });
    ok(await f.call({ op: 'subagent-history', key, agentId: 'task1', window: { count: 20, skipFromStart: 40, sourceCursor: 'next' } }));
    assert.deepEqual(f.calls.slice(2).map(call => call[2]), [undefined, { count: 20, skipFromStart: 40, sourceCursor: 'next' }]);
    for (const window of [null, { count: 0, skipFromStart: 1 }, { count: 1, skipFromStart: -1 }, { count: 1, skipFromStart: 0, sourceCursor: 3 }]) {
      failed(await f.call({ op: 'subagent-history', key, agentId: 'task1', window }), 'bad-request');
    }
    failed(await f.call({ op: 'subagent-stop', key }), 'bad-request');
    const codex = await f.open('codex');
    failed(await f.call({ op: 'subagent-stop', key: codex, agentId: 'a' }), 'unsupported');
    failed(await f.call({ op: 'subagent-history', key: codex, agentId: 'a' }), 'unsupported');
  });

  test(`${name}: context usage is the summary unless the full detail is asked for`, async t => {
    const f = fixture(t, Hub, commands, run);
    const key = await f.open('claude');
    assert.deepEqual(ok(await f.call({ op: 'context', key })), { used: 10, max: 100, categories: [] });
    assert.deepEqual(ok(await f.call({ op: 'context', key, detail: 'full' })).files, [{ path: '/work/CLAUDE.md', tokens: 4 }]);
    failed(await f.call({ op: 'context', key, detail: 'everything' }), 'bad-request');
    assert.deepEqual(f.calls, [['context', 'summary'], ['context', 'full']]);
  });

  test(`${name}: MCP servers reconnect and turn on or off by name where the session can`, async t => {
    const f = fixture(t, Hub, commands, run);
    const key = await f.open('claude');
    ok(await f.call({ op: 'mcp-reconnect', key, server: 'github' }));
    ok(await f.call({ op: 'mcp-toggle', key, server: 'github', enabled: false }));
    assert.deepEqual(f.calls, [['mcp.reconnect', 'github'], ['mcp.toggle', 'github', false]]);
    failed(await f.call({ op: 'mcp-toggle', key, server: 'github', enabled: 'no' }), 'bad-request');
    failed(await f.call({ op: 'mcp-reconnect', key }), 'bad-request');
    const codex = await f.open('codex');
    ok(await f.call({ op: 'mcp-reconnect', key: codex, server: 'github' }));
    failed(await f.call({ op: 'mcp-toggle', key: codex, server: 'github', enabled: true }), 'unsupported');
  });

  test(`${name}: a session is renamed where its backend keeps titles`, async t => {
    const f = fixture(t, Hub, commands, run);
    const key = await f.open('claude');
    assert.deepEqual(ok(await f.call({ op: 'rename', key, title: 'Release prep' })), {});
    assert.deepEqual(f.calls, [['rename', 'Release prep']]);
    failed(await f.call({ op: 'rename', key, title: ' ' }), 'bad-request');
    failed(await f.call({ op: 'rename', key: await f.open('codex'), title: 'x' }), 'unsupported');
  });
}
