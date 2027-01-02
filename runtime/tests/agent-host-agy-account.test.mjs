// Local double for agy's interactive ACP endpoint and its non-interactive account commands.
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { createAcpBackend } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

function fixture() {
  const trace = method => require('node:fs').appendFileSync('calls', method + '\n');
  if (process.argv[2] === 'login') {
    trace('login ' + process.argv[3]);
    process.exit(process.env.PROBE === 'ok' ? 0 : 1);
  }
  if (process.argv[2] === 'usage') {
    trace('usage ' + process.argv[3]);
    const report = () => console.log(JSON.stringify({ status: 'SUCCESS', command: { data: { groups: [
      { name: 'Pool', buckets: [
        { window: '5h', remaining_fraction: 0.75, reset_time: '2027-01-01T12:00:00Z' },
        { window: 'weekly', remaining_fraction: 0 },
        { window: 'unknown' },
      ] },
      { name: 'Other', buckets: [{ window: '5h', remaining_fraction: 1, reset_time: 'invalid' }] },
    ] } } }));
    const blocked = () => require('node:fs').existsSync('pause');
    if (!blocked()) return report();
    const interval = setInterval(() => {
      if (blocked()) return;
      clearInterval(interval);
      report();
    }, 10);
    return;
  }
  let ready = process.env.PROBE === 'skip';
  require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
    const { id, method, params } = JSON.parse(line);
    const reply = message => console.log(JSON.stringify({ jsonrpc: '2.0', id, ...message }));
    trace(method);
    if (method === 'initialize') {
      const authMethods = [{ id: 'oauth-personal', name: 'Google' }];
      if (!process.env.ONLY_OAUTH) authMethods.push({ id: 'gemini-api-key', name: 'API Key' });
      return reply({ result: { protocolVersion: 1, agentCapabilities: {
        loadSession: true, auth: { logout: {} }, sessionCapabilities: { resume: {}, list: {} },
      }, authMethods } });
    }
    if (method === 'authenticate') {
      trace(params.methodId);
      ready = true;
      return reply({ result: {} });
    }
    if (method === 'session/list') return reply({ result: { sessions: [] } });
    if (method === 'session/load' && process.env.PARTIAL) {
      console.log(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: 'desk', update: {
        sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'previous message' },
      } } }));
    }
    if (!ready) return reply({ error: { code: -32000, message: 'authenticate first' } });
    return reply({ result: { sessionId: 'desk' } });
  });
}

function host(t, status, env = {}) {
  const cwd = mkdtempSync(join(tmpdir(), 'agy-account-'));
  const script = join(cwd, 'fixture.cjs');
  writeFileSync(script, '(' + fixture.toString() + ')()');
  const backend = createAcpBackend({ key: 'agy', label: 'Fixture', command: process.execPath, args: [script, 'acp'] });
  const client = { cwd, dataDir: cwd, env: { PROBE: status, ...env }, debug() {}, warn() {}, locale: () => 'en' };
  const calls = () => readFileSync(join(cwd, 'calls'), 'utf8').trim().split('\n');
  let session;
  const open = async (target = { kind: 'create' }) => session = await backend.open({ ...target, cwd }, client);
  t.after(async () => { await session?.dispose(); rmSync(cwd, { recursive: true, force: true }); });
  const pause = () => writeFileSync(join(cwd, 'pause'), '');
  const release = () => rmSync(join(cwd, 'pause'), { force: true });
  return { calls, open, pause, release, backend, cwd };
}

test('#4529 listing saved sessions reuses a loaded agy process with or without a key', async t => {
  for (const keyed of [false, true]) {
    const { backend, open, calls } = host(t, 'skip', keyed ? { GEMINI_API_KEY: 'fixture-only' } : {});
    await open({ kind: 'resume', sessionId: 'desk' });
    await backend.catalog.list();
    const login = keyed ? ['authenticate', 'gemini-api-key'] : [];
    assert.deepEqual(calls(), ['initialize', ...login, 'session/load', 'session/list']);
  }
});

test('#4619 a failed load can send partial history before the authenticated replay', async t => {
  const { open, calls } = host(t, 'ok', { PARTIAL: 'yes' });
  const session = await open({ kind: 'resume', sessionId: 'desk' });
  const history = await session.history();
  assert.deepEqual(calls(), ['initialize', 'session/load', 'login --status', 'authenticate', 'oauth-personal', 'session/load']);
  assert.deepEqual(history.filter(e => e.type === 'user.message').map(e => e.text), ['previous message']);
});

test('#4619 a confirmed agy CLI login can authenticate the ACP process before retrying setup once', async t => {
  const { open, calls } = host(t, 'ok');
  await open();
  assert.deepEqual(calls(), ['initialize', 'session/new', 'login --status', 'authenticate', 'oauth-personal', 'session/new']);
});

test('#4619 signing back in through the CLI after logout can reopen an agy session', async t => {
  for (const status of ['ok', 'missing']) {
    const { cwd, open, calls } = host(t, status);
    writeFileSync(join(cwd, 'agy-auth.json'), JSON.stringify({ methodId: 'none' }));
    if (status === 'missing') {
      await assert.rejects(open(), /sign in|authenticat/i);
      assert.deepEqual(calls(), ['initialize', 'session/new', 'login --status']);
    } else {
      const session = await open();
      assert.ok(session.capabilities.rateLimits);
      assert.deepEqual(calls(), ['initialize', 'session/new', 'login --status', 'authenticate', 'oauth-personal', 'session/new']);
    }
  }
});

test('#4619 a signed-out CLI does not start an interactive login or retry a failed load', async t => {
  const { open, calls } = host(t, 'missing');
  await assert.rejects(open({ kind: 'resume', sessionId: 'desk' }), /sign in|authenticat/i);
  assert.deepEqual(calls(), ['initialize', 'session/load', 'login --status']);
});

test('#4623 usage is read on demand, preserving model pools, zeroes and optional reset times', async t => {
  const { open, calls } = host(t, 'skip');
  const session = await open();
  const events = [];
  session.subscribe(batch => events.push(...batch));
  assert.deepEqual(calls(), ['initialize', 'session/new']);
  const limits = session.capabilities.rateLimits;
  await Promise.all([limits.refresh(), limits.refresh()]);
  assert.equal(calls().filter(call => call === 'usage --json').length, 1);
  assert.deepEqual(events.filter(e => e.type === 'rate-limit').map(e => e.info.windows), [[
    { name: 'Pool · 5h', utilization: 0.25, resetsAt: Date.UTC(2027, 0, 1, 12) },
    { name: 'Pool · weekly', utilization: 1 },
    { name: 'Other · 5h', utilization: 0 },
  ]]);
});

test('#4623 API key sessions never probe an unrelated personal account', async t => {
  const { open, calls } = host(t, 'skip', { GEMINI_API_KEY: 'fixture-only' });
  const session = await open();
  await session.capabilities.rateLimits?.refresh();
  assert.deepEqual(calls(), ['initialize', 'authenticate', 'gemini-api-key', 'session/new']);
});

test('#4529 a new host identity clears usage on existing chats and ignores pending results', { timeout: 10000 }, async t => {
  const { backend, open, pause, release, calls } = host(t, 'skip');
  const session = await open();
  const reports = [];
  session.subscribe(batch => {
    for (const event of batch) if (event.type === 'rate-limit') reports.push(event.info.windows.length);
  });
  const limits = session.capabilities.rateLimits;
  pause();
  const pending = limits.refresh();
  while (!calls().includes('usage --json')) await delay(10);
  backend.resetAgyLogin();
  release();
  await pending;
  await limits.refresh();
  assert.deepEqual(reports, [0]);
  assert.equal(session.capabilities.rateLimits, undefined);
  assert.equal(calls().filter(call => call === 'usage --json').length, 1);
});

test('#4623 login and logout discard stale quotas and never wait on the old account', { timeout: 15000 }, async t => {
  const { open, calls, pause, release } = host(t, 'skip', { ONLY_OAUTH: 'yes' });
  const session = await open();
  const caps = session.capabilities;
  const reports = [];
  session.subscribe(batch => {
    for (const event of batch) if (event.type === 'rate-limit') reports.push(event.info.windows.length);
  });
  const pending = async count => {
    pause();
    const request = caps.rateLimits.refresh();
    while (calls().filter(call => call === 'usage --json').length < count) await delay(10);
    return { request };
  };
  await caps.rateLimits.refresh();
  const old = await pending(2);
  await caps.auth.login();
  assert.ok(calls().includes('session/load'));
  assert.ok(!calls().includes('session/resume'));
  assert.deepEqual(reports, [3, 0]);
  const next = caps.rateLimits.refresh();
  assert.notEqual(next, old.request);
  release();
  await Promise.all([next, old.request]);
  assert.deepEqual(reports, [3, 0, 3]);
  const last = await pending(4);
  await caps.auth.logout();
  release();
  await last.request;
  assert.equal(caps.rateLimits, undefined);
  assert.deepEqual(reports, [3, 0, 3, 0]);
});
