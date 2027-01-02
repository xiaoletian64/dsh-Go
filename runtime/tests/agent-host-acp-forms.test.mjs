// Exercise the shipped adapter across the same JSON-RPC pipes as a local ACP CLI.
import assert from 'node:assert/strict';
import { once, EventEmitter } from 'node:events';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { createAcpBackend } from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';

function agent() {
  const send = message => console.log(JSON.stringify({ jsonrpc: '2.0', ...message }));
  const save = (key, data) => require('node:fs').writeFileSync(key, JSON.stringify(data));
  let prompt;
  const open = new Set();
  require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
    const { id, method, params, error, result } = JSON.parse(line);
    if (method === 'initialize') {
      save('client', params.clientCapabilities);
      require('node:fs').appendFileSync('initialized', process.pid + '\n');
      send({ id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true, sessionCapabilities: { resume: {} } } } });
    } else if (method === 'session/load') {
      save('replay', process.pid);
      send({ method: 'session/update', params: { sessionId: 's', update: {
        sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'previous prompt' },
      } } });
      send({ id, result: {} });
    } else if (method === 'session/resume') {
      send({ id, result: {} });
    } else if (method === 'session/new') {
      send({ id, result: { sessionId: 's' } });
    } else if (method === 'session/prompt') {
      save('live', process.pid);
      prompt = id;
      for (const [id, request] of Object.entries(JSON.parse(params.prompt[0].text))) {
        open.add(id);
        send({ id, method: 'elicitation/create', params: request });
      }
    } else if (method === 'session/cancel' && open.has('stop')) {
      open.add('late');
      send({ id: 'late', method: 'session/request_permission', params: {
        sessionId: 's', toolCall: { toolCallId: 'cancelled', title: 'Too late' },
        options: [{ kind: 'allow_once', optionId: 'allow', name: 'Allow' }],
      } });
    } else if (open.delete(id)) {
      save(id, error ?? result);
      if (!open.size) send({ id: prompt, result: { stopReason: 'end_turn' } });
    }
  });
}

async function start(t, target = { kind: 'create' }, cwd = mkdtempSync(join(tmpdir(), 'acp-forms-'))) {
  const script = join(cwd, 'peer.cjs');
  writeFileSync(script, '(' + agent.toString() + ')()');
  const backend = createAcpBackend({ key: 'agy', label: 'Fixture', command: process.execPath, args: [script] });
  const session = await backend.open({ ...target, cwd }, { cwd, dataDir: cwd, env: {}, debug() {}, warn() {}, locale: () => 'en' });
  t.after(async () => {
    await session.dispose();
    rmSync(cwd, { recursive: true, force: true });
  });
  const bus = new EventEmitter();
  const events = [];
  session.subscribe(batch => {
    events.push(...batch);
    for (const event of batch) {
      if (event.type === 'question.request') bus.emit('ask', event.request);
      if (event.type === 'session.status' && event.status === 'idle') bus.emit('idle');
    }
  });
  const read = key => JSON.parse(readFileSync(join(cwd, key), 'utf8'));
  assert.deepEqual(read('client').elicitation, { form: {} });
  const ask = async () => (await once(bus, 'ask'))[0];
  const run = async requests => {
    const sent = await session.submit({ text: JSON.stringify(requests), clientMessageId: 'msg' }, 'turn');
    assert.equal(sent.accepted, true);
    await once(bus, 'idle');
  };
  return { cwd, session, questions: session.capabilities.questions, events, ask, read, run };
}

const form = (properties, required = []) => ({
  sessionId: 's', mode: 'form', message: 'Choose settings',
  requestedSchema: { type: 'object', properties, required },
});
const pick = (...selected) => ({ selected });
const text = custom => ({ selected: [], custom });

test('#4558 a delayed response cannot answer a different form after reopening', { timeout: 10000 }, async t => {
  const target = { kind: 'resume', sessionId: 's' };
  const prev = await start(t, target);
  const waiting = prev.ask();
  const closed = prev.run({ first: form({ previous: { type: 'boolean' } }, ['previous']) });
  const old = await waiting;
  prev.questions.cancel(old.requestId);
  await closed;
  await prev.session.dispose();

  const next = await start(t, target, prev.cwd);
  const offered = next.ask();
  const finished = next.run({ second: form({ current: { type: 'boolean' } }, ['current']) });
  const fresh = await offered;
  next.questions.respond(old.requestId, { answers: [pick('Yes')] });
  next.questions.respond(fresh.requestId, { answers: [pick('No')] });
  await finished;
  assert.deepEqual(next.read('second'), { action: 'accept', content: { current: false } });
});

test('#4558 ACP cards retain choices, paired custom fields and good answers through a re-ask', { timeout: 10000 }, async t => {
  const { session, questions, events, ask, run, read } = await start(t);
  const first = ask();
  const done = run({ one: form({
    color: { type: 'string', title: 'Color', oneOf: [{ const: 'r', title: 'Red', description: 'Warm' }, { const: 'b', title: 'Blue' }] },
    color_other: { type: 'string', title: 'Other' },
    tags: { type: 'array', items: { anyOf: [{ const: 'a', title: 'A' }, { const: 'b', title: 'B' }] } },
    tags_other: { type: 'string' },
    count: { type: 'integer', minimum: 2 },
    save: { type: 'boolean' },
    extra: { type: 'string', enum: ['a', 'b'] },
    notes: { type: 'string', minLength: 3 },
  }, ['count', 'save', 'notes']) });
  const card = await first;
  assert.equal(session.status, 'requires-action');
  assert.equal(card.questions.length, 6);
  const [color, tags, , save, extra] = card.questions;
  assert.equal(color.detail, 'Choose settings');
  assert.deepEqual(color.options.slice(0, 2), [{ label: 'Red', description: 'Warm' }, { label: 'Blue' }]);
  assert.equal(color.options.at(-1).label, 'Skip');
  assert.equal(tags.options.at(-1).label, 'Skip');
  assert.ok(!color.hideCustomInput && !tags.hideCustomInput && tags.multiSelect);
  assert.equal(save.options[1].label, 'No');
  assert.equal(extra.options.at(-1).label, 'Skip');
  const next = ask();
  questions.respond(card.requestId, { answers: [{ custom: 'green' }, { ...pick('A', 'B'), custom: 'C' }, text('1.5'), pick('No'), pick('Skip'), text('ab')] });
  const retry = await next;
  assert.notEqual(retry.requestId, card.requestId);
  assert.deepEqual(retry.questions.map(q => q.question), ['count', 'notes']);
  questions.cancel(card.requestId);
  questions.respond(retry.requestId, { answers: [text('4'), text('done')] });
  await done;
  assert.deepEqual(read('one'), { action: 'accept', content: { color_other: 'green', tags: ['a', 'b'], tags_other: 'C', count: 4, save: false, notes: 'done' } });
  assert.deepEqual(events.filter(e => e.type === 'question.settled').map(e => e.requestId), [card.requestId, retry.requestId]);
});

test('#4558 ACP rejects unsupported modes, cancels stale requests and releases the turn on cancellation', { timeout: 10000 }, async t => {
  const { session, events, ask, run, read, questions } = await start(t);
  const request = form({ confirm: { type: 'boolean' } });
  await run({ url: { sessionId: 's', mode: 'url' }, stale: { ...request, sessionId: 'someone-else' } });
  assert.equal(read('url').code, -32602);
  assert.deepEqual(read('stale'), { action: 'cancel' });
  const card = ask();
  const done = run({ decline: request });
  questions.cancel((await card).requestId);
  await done;
  assert.deepEqual(read('decline'), { action: 'cancel' });
  const again = ask();
  const idle = run({ stop: request });
  await again;
  await session.cancel('user');
  await idle;
  assert.deepEqual(read('stop'), { action: 'cancel' });
  assert.deepEqual(read('late'), { outcome: { outcome: 'cancelled' } });
  assert.ok(!events.some(event => event.type === 'permission.request'));
  assert.equal(session.status, 'idle');
  assert.equal(events.filter(e => e.type === 'question.settled').length, 2);
});

test('#4529 agy replays and continues with one process, keeping concurrent forms separate', { timeout: 10000 }, async t => {
  const { cwd, session, questions, read, run, events } = await start(t, { kind: 'resume', sessionId: 's' });
  assert.ok((await session.history()).some(e => e.type === 'user.message' && e.text === 'previous prompt'));
  const request = form({ release: { type: 'string', enum: ['draft', 'publish'] } }, ['release']);
  const cards = [];
  session.subscribe(batch => {
    for (const event of batch) {
      if (event.type !== 'question.request') continue;
      cards.push(event.request.requestId);
      if (cards.length === 2) {
        questions.cancel(cards[1]);
        questions.respond(cards[0], { answers: [pick('draft')] });
      }
    }
  });
  await run({ left: request, right: request });
  assert.deepEqual(read('left'), { action: 'accept', content: { release: 'draft' } });
  assert.deepEqual(read('right'), { action: 'cancel' });
  assert.deepEqual(events.filter(e => e.type === 'session.status').map(e => e.status), ['running', 'requires-action', 'running', 'idle']);
  assert.equal(read('replay'), read('live'));
  assert.equal(readFileSync(join(cwd, 'initialized'), 'utf8').trim(), String(read('live')));
});

test('#4558 optional paired fields may be skipped and a malformed answer can be corrected', { timeout: 10000 }, async t => {
  const { ask, questions, run, read } = await start(t);
  const pending = ask();
  const done = run({ settings: form({
    plan: { type: 'string', enum: ['one', 'two'] }, plan_other: { type: 'string' },
    count: { type: 'integer' },
  }, ['count']) });
  const card = await pending;
  const retry = ask();
  questions.respond(card.requestId, { answers: [pick('Skip'), { custom: 4 }] });
  const corrected = await retry;
  assert.equal(corrected.questions.length, 1);
  questions.respond(corrected.requestId, { answers: [{ custom: '4' }] });
  await done;
  assert.deepEqual(read('settings'), { action: 'accept', content: { count: 4 } });
});
