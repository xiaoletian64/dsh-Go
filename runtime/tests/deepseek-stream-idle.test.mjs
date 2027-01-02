// #4399: measure outstanding reads with a virtual clock, without a model or network.
import assert from 'node:assert/strict';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { setImmediate as flush } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

const prefix = process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX;
if (!prefix) throw new Error('Set DSH_TEST_PREFIX or DSH_PREFIX to the prepared runtime');
const load = name => import(pathToFileURL(join(resolve(prefix), 'node_modules/@deepseek-ai', name, 'lib/index.js')));
const [{ DeepSeekAdapter, resolveAdapterOptions }, { createUserMessage, LlmError }] =
  await Promise.all([load('dsh-llm-deepseek'), load('dsh-llm')]);

const frame = (type, fields = {}) => 'event: ' + type + '\ndata: ' + JSON.stringify({ type, ...fields }) + '\n\n';

async function messages(t, { purpose, idle, pause, fetchError } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const user = new AbortController();
  let body;
  let requests = 0;
  t.mock.method(globalThis, 'fetch', async (_, { signal }) => {
    requests++;
    if (fetchError) throw fetchError;
    return new Response(new ReadableStream({
      start(controller) {
        body = controller;
        signal.addEventListener('abort', () => controller.error(signal.reason), { once: true });
      },
    }), { headers: { 'content-type': 'text/event-stream' } });
  });
  const model = 'fixture-model';
  const connection = resolveAdapterOptions({
    baseURL: 'https://fixture.invalid/v1', models: [{ id: model, inputModalities: ['text'] }],
    streamIdleTimeoutMs: idle, maxTokens: 64,
  });
  const adapter = new DeepSeekAdapter({
    options: () => connection,
    resolveAuth: async () => ({ headers: {} }),
    resolveUserId: () => 'fixture',
    prepareExtensions: async () => ({ fields: {}, accept: async () => {} }),
  });
  const chunks = [];
  const done = (async () => {
    for await (const chunk of adapter.stream({
      model, provider: 'fixture', purpose, signal: user.signal,
      messages: [createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text: 'fixture' }] })],
    })) {
      chunks.push(chunk);
      if (pause && chunk.type === 'block-start') await pause;
    }
  })();
  // Observe rejections immediately even when the test first advances the clock.
  done.catch(() => {});
  await flush();
  assert.equal(requests, 1);
  t.after(() => {
    user.abort();
    assert.equal(requests, 1);
  });
  return {
    chunks, done, user,
    close: () => body.close(),
    async send(text) {
      body.enqueue(new TextEncoder().encode(text));
      await flush();
    },
    async advance(ms) {
      t.mock.timers.tick(ms);
      await flush();
    },
  };
}

for (const [name, keepalive, idle, purpose] of [
  ['comments', ': still connected\n\n'],
  ['ping during auto-review', frame('ping'), 100, 'auto-review'],
  ['unrecognized SSE events', frame('future_event'), 100],
]) {
  test(name + ' cannot keep an idle Messages response alive', async t => {
    const window = idle ?? 300_000; // Keep the adapter's existing five-minute default.
    const stream = await messages(t, { purpose, idle });
    for (let i = 0; i < 3; i++) {
      await stream.advance(window * 0.3);
      await stream.send(keepalive);
    }
    await stream.advance(window * 0.1);
    stream.user.abort(); // Bound the negative control if a heartbeat reset the deadline.
    await assert.rejects(stream.done, e => e instanceof LlmError && e.code === 'TIMEOUT');
    assert.deepEqual(stream.chunks, []);
  });
}

test('reasoning and signature deltas keep a long request alive without a wall-clock cap', async t => {
  const stream = await messages(t, { idle: 100 });
  await stream.send(frame('message_start', { message: { usage: {} } }) +
    frame('content_block_start', { index: 0, content_block: { type: 'thinking', thinking: '' } }));
  for (const delta of [{ type: 'thinking_delta', thinking: 'reason' },
    { type: 'signature_delta', signature: 'first' }, { type: 'signature_delta', signature: 'second' }]) {
    await stream.advance(75);
    await stream.send(frame('content_block_delta', { index: 0, delta }));
  }
  await stream.advance(75);
  await stream.send(frame('content_block_stop', { index: 0 }) +
    frame('message_delta', { delta: { stop_reason: 'end_turn' } }) + frame('message_stop'));
  await stream.done;
  assert.equal(stream.chunks.find(chunk => chunk.type === 'reasoning-delta').text, 'reason');
  assert.equal(stream.chunks.at(-1).type, 'finish');
});

test('a slow consumer between reads does not count as an idle response', async t => {
  const pause = Promise.withResolvers();
  t.after(() => pause.resolve());
  const stream = await messages(t, { idle: 100, pause: pause.promise });
  await stream.send(frame('message_start', { message: { usage: {} } }) +
    frame('content_block_start', { index: 0, content_block: { type: 'text', text: '' } }));
  assert.equal(stream.chunks.at(-1).type, 'block-start');
  await stream.advance(500);
  pause.resolve();
  await flush();
  await stream.send(frame('content_block_delta', { index: 0, delta: { type: 'text_delta', text: 'done' } }) +
    frame('content_block_stop', { index: 0 }) + frame('message_delta', { delta: { stop_reason: 'end_turn' } }) +
    frame('message_stop'));
  await stream.done;
  assert.equal(stream.chunks.at(-1).type, 'finish');
});

test('cancelling an idle auto-review still reports ABORTED', async t => {
  const stream = await messages(t, { purpose: 'auto-review' });
  await stream.send(frame('ping'));
  stream.user.abort();
  await assert.rejects(stream.done, { code: 'ABORTED' });
});

test('an early EOF without message_stop remains STREAM_CLOSED', async t => {
  const stream = await messages(t);
  await stream.send(frame('ping'));
  stream.close();
  await assert.rejects(stream.done, { code: 'STREAM_CLOSED' });
});

for (const code of ['EAI_AGAIN', 'UND_ERR_CONNECT_TIMEOUT', 'ECONNRESET', 'CERT_HAS_EXPIRED', 'CUSTOM_PRIVATE_HOST']) {
  test('transport records only a recognized network error code: ' + code, async t => {
    const cause = Object.assign(new Error('private target and headers'), { code });
    const fetchError = new TypeError('fetch failed for private endpoint', { cause });
    const { done } = await messages(t, { fetchError });
    await assert.rejects(done, error => {
      assert.ok(error instanceof LlmError);
      assert.equal(error.code, 'TRANSPORT');
      assert.equal(error.cause, fetchError);
      const suffix = code === 'CUSTOM_PRIVATE_HOST' ? '' : ' (' + code + ')';
      assert.equal(error.message, 'DeepSeek Messages transport failed' + suffix);
      return true;
    });
  });
}
