// #4529. A local agy-shaped ACP endpoint. Each PID owns its own sessions,
// prompts and request ids, so a process switch cannot accidentally pass.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createAcpBackend } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

function endpoint() {
  const trace = item => require('node:fs').appendFileSync(process.env.TRACE, JSON.stringify([process.pid, ...item]) + '\n');
  const send = message => console.log(JSON.stringify({ jsonrpc: '2.0', ...message }));
  const update = (sessionId, text) => send({ method: 'session/update', params: {
    sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text } },
  } });
  if (process.argv[2] === 'login') return;
  const prompts = new Map();
  let seq = 0, authorized = false, finishLoad, finishList;
  require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
    const { id, method, params, result } = JSON.parse(line);
    const sessionId = params?.sessionId ?? (method === 'session/new' ? 'new' + (++seq) : undefined);
    const reply = result => send({ id, result });
    if (!method) {
      const prompt = prompts.get(id);
      if (!prompt) return trace(['unowned', id, result]);
      update(id, 'only-' + id);
      trace(['answer', id, result]);
      return send({ id: prompt, result: { stopReason: 'end_turn' } });
    }
    trace([method, sessionId, params.mcpServers?.[0]?.name]);
    switch (method) {
      case 'initialize': return reply({
        protocolVersion: 1, authMethods: [{ id: 'gemini-api-key', name: 'Key' }, { id: 'oauth-personal', name: 'OAuth' }],
        agentCapabilities: { auth: { logout: {} }, loadSession: true, sessionCapabilities: {
          list: {}, resume: {}, ...(process.env.LEGACY ? {} : { close: {} }),
        } },
      });
      case 'authenticate': authorized = true; return reply({});
      case 'logout':
        reply({});
        return finishLoad?.();
      case 'session/list':
        if (process.env.HOLD_LIST) { finishList = () => reply({ sessions: [] }); return; }
        return reply({ sessions: [] });
      case 'session/close':
        if (sessionId === 'bad-close') return send({ id, error: { code: -32601, message: 'Unavailable' } });
        return reply({});
      case 'session/new':
      case 'session/load':
        if (sessionId === 'late') { finishLoad = () => reply({ sessionId }); return; }
        if (sessionId === 'renew' && !authorized) return send({ id, error: { code: -32000, message: 'Sign in' } });
        if (sessionId === 'broken') return send({ id, error: { code: -32602, message: 'session missing' } });
        update(sessionId, 'setup-' + sessionId);
        return reply({ sessionId });
      case 'session/prompt': {
        const mode = params.prompt[0].text;
        if (mode === 'exit') return process.exit(3);
        if (mode === 'wait') return;
        if (mode === 'done') {
          finishList?.();
          update(sessionId, 'live-' + sessionId);
          return reply({ stopReason: 'end_turn' });
        }
        prompts.set(sessionId, id);
        if (mode === 'ask') return send({ id: sessionId, method: 'elicitation/create', params: {
          sessionId, mode: 'form', message: 'choose-' + sessionId,
          requestedSchema: { type: 'object', properties: { ready: { type: 'boolean' } }, required: ['ready'] },
        } });
        return send({ id: sessionId, method: 'session/request_permission', params: {
          sessionId, toolCall: { toolCallId: 'tool', title: 'permission-' + sessionId },
          options: [{ optionId: 'yes', kind: 'allow_once', name: 'Allow' }],
        } });
      }
      default: return reply({});
    }
  });
}

function fixture(t, env = {}) {
  const cwd = mkdtempSync(join(tmpdir(), 'agy-sessions-'));
  const script = join(cwd, 'endpoint.cjs');
  const trace = join(cwd, 'calls');
  writeFileSync(script, '(' + endpoint.toString() + ')()');
  const backend = createAcpBackend({ key: 'agy', label: 'Fixture', command: process.execPath, args: [script, 'acp'] });
  const host = { cwd, dataDir: cwd, env: { TRACE: trace, GEMINI_API_KEY: 'local-only', ...env }, debug() {}, warn() {}, locale: () => 'en' };
  const sessions = [];
  const open = async (id, overrides = {}) => {
    const target = id ? { kind: 'resume', sessionId: id } : { kind: 'create' };
    const session = await backend.open({ ...target, cwd: overrides.cwd ?? cwd }, {
      ...host, mcpServers: [{ name: 'mcp-' + (id ?? 'new'), args: [], command: 'fake' }], ...overrides,
    });
    sessions.push(session);
    return session;
  };
  t.after(async () => {
    await Promise.all(sessions.map(session => session.dispose()));
    rmSync(cwd, { recursive: true, force: true });
  });
  const calls = method => readFileSync(trace, 'utf8').trim().split('\n').map(row => JSON.parse(row)).filter(row => row[1] === method);
  return { backend, host, open, calls, cwd };
}

const watch = session => {
  const idle = Promise.withResolvers();
  const disposed = Promise.withResolvers();
  const events = [];
  session.subscribe(batch => {
    for (const event of batch) {
      events.push(event);
      if (event.type === 'session.status' && event.status === 'idle') idle.resolve();
      if (event.type === 'session.status' && event.status === 'disposed') disposed.resolve();
      if (event.type === 'question.request') {
        session.capabilities.questions.respond(event.request.requestId, { answers: [{ selected: ['Yes'] }] });
      }
      if (event.type === 'permission.request') session.capabilities.permissions.respond(event.request.requestId, { kind: 'allow-once' });
    }
  });
  const run = async text => {
    assert.equal((await session.submit({ text, clientMessageId: text }, 'turn')).accepted, true);
    await idle.promise;
  };
  return { run, events, disposed: disposed.promise };
};

test('#4529 shared agy routes simultaneous prompts, approvals and forms, then closes one session', { timeout: 10000 }, async t => {
  const { backend, open, calls } = fixture(t);
  const [a, b] = await Promise.all([open(), open('saved')]);
  assert.equal(calls('initialize').length, 1);
  assert.equal(calls('authenticate').length, 1);
  assert.equal(calls('session/new')[0][3], 'mcp-new');
  assert.equal(calls('session/load')[0][3], 'mcp-saved');
  assert.match(JSON.stringify(await b.history()), /setup-saved/);
  assert.doesNotMatch(JSON.stringify(await a.history()), /setup-saved/);
  const first = watch(a), second = watch(b);
  await Promise.all([first.run('ask'), second.run('approve')]);
  assert.match(JSON.stringify(first.events), /only-new1/);
  assert.doesNotMatch(JSON.stringify(first.events), /permission-saved|only-saved/);
  assert.match(JSON.stringify(second.events), /only-saved/);
  assert.doesNotMatch(JSON.stringify(second.events), /choose-new1|only-new1/);
  const answers = Object.fromEntries(calls('answer').map(([, , id, result]) => [id, result]));
  assert.deepEqual(answers.new1, { action: 'accept', content: { ready: true } });
  assert.deepEqual(answers.saved, { outcome: { outcome: 'selected', optionId: 'yes' } });
  await Promise.all([a.dispose(), a.dispose()]);
  assert.deepEqual(calls('session/close').map(row => row[2]), ['new1']);
  assert.equal(b.status, 'idle');
  await backend.catalog.list();
  const live = watch(b);
  await live.run('done');
  assert.match(JSON.stringify(live.events), /live-saved/);
  assert.equal(calls('initialize').length, 1);
});

test('#4529 opening failure and disposing a running session leave the shared process usable', { timeout: 10000 }, async t => {
  const { open, calls } = fixture(t);
  const a = await open('one');
  await assert.rejects(open('broken'), /session missing/);
  const b = await open('two');
  await a.submit({ text: 'wait', clientMessageId: 'pending' }, 'turn');
  await a.dispose();
  await watch(b).run('done');
  assert.equal(calls('initialize').length, 1);
  assert.deepEqual(calls('session/close').map(row => row[2]), ['one']);
});

test('#4529 an agy exit retires every affected session and a later open starts clean', { timeout: 10000 }, async t => {
  const { open, calls } = fixture(t);
  const [a, b] = await Promise.all([open('one'), open('two')]);
  assert.equal(calls('initialize').length, 1);
  const left = watch(a), right = watch(b);
  await b.submit({ text: 'exit', clientMessageId: 'exit' }, 'turn');
  await Promise.all([left.disposed, right.disposed]);
  await watch(await open('one')).run('done');
  assert.equal(calls('initialize').length, 2);
});

test('#4529 incompatible processes, workspaces and credentials stay separate', async t => {
  const { open, calls, cwd, host } = fixture(t);
  mkdirSync(join(cwd, 'other'));
  await open('one');
  await open('two', { cwd: join(cwd, 'other') });
  await open('three', { env: { ...host.env, GEMINI_API_KEY: 'different' } });
  await open('four', { dataDir: join(cwd, 'other') });
  await open('five', { env: { ...host.env, LEGACY: '1' } });
  await open('six', { env: { ...host.env, LEGACY: '1' } });
  assert.equal(calls('initialize').length, 6);
});

test('#4529 shared agy reauthenticates a new session on its own connection', { timeout: 10000 }, async t => {
  const { open, calls } = fixture(t, { GEMINI_API_KEY: '' });
  const original = await open('original');
  const renewed = await open('renew');
  assert.equal(calls('initialize').length, 2);
  assert.notEqual(calls('initialize')[0][0], calls('authenticate')[0][0]);
  await Promise.all([watch(original).run('done'), watch(renewed).run('done')]);
});

test('#4529 logout drops shared account metadata and never lends that process to a new chat', async t => {
  const { open, calls } = fixture(t, { GEMINI_API_KEY: '' });
  const a = await open('one');
  const b = await open('two');
  assert.ok(a.capabilities.rateLimits && b.capabilities.rateLimits);
  await a.capabilities.auth.logout();
  assert.equal(a.capabilities.rateLimits, undefined);
  assert.equal(b.capabilities.rateLimits, undefined);
  await open('fresh');
  assert.equal(calls('initialize').length, 2);
});

test('#4529 a pending load cannot return a logged-out process to catalog discovery', { timeout: 10000 }, async t => {
  const { open, backend, calls } = fixture(t, { GEMINI_API_KEY: '' });
  const a = await open('one');
  const pending = open('late');
  while (!calls('session/load').some(row => row[2] === 'late')) await delay(5);
  await a.capabilities.auth.logout();
  const b = await pending;
  assert.equal(b.capabilities.rateLimits, undefined);
  await backend.catalog.list();
  assert.notEqual(calls('session/list')[0][0], calls('initialize')[0][0]);
});

test('#4529 an unsupported close retires the process without ending other sessions', { timeout: 10000 }, async t => {
  const { open, calls } = fixture(t);
  const a = await open('bad-close');
  const b = await open('two');
  await a.dispose();
  await watch(b).run('done');
  await open('three');
  assert.equal(calls('initialize').length, 2);
});

test('#4529 an old agy catalog cannot publish after a new host sign-in', { timeout: 10000 }, async t => {
  const { backend, open, calls } = fixture(t, { GEMINI_API_KEY: '', HOLD_LIST: '1' });
  const session = await open('one');
  const result = backend.catalog.list().then(() => 'resolved', error => error.name);
  while (!calls('session/list').length) await delay(5);
  backend.resetAgyLogin();
  await watch(session).run('done');
  assert.equal(await result, 'AbortError');
});

test('#4529 a new host sign-in detaches the previous process without killing existing work', { timeout: 10000 }, async t => {
  const { open, calls, backend } = fixture(t, { GEMINI_API_KEY: '' });
  const a = await open('one');
  backend.resetAgyLogin();
  const b = await open('two');
  assert.equal(calls('initialize').length, 2);
  await Promise.all([watch(a).run('done'), watch(b).run('done')]);
});
