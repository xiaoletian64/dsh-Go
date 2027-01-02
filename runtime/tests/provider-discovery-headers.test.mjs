// Real pinned Cordis/Loader, Typert codecs, LlmRuntime, pi-ai plugin and loopback HTTP only.
// DSH_PREFIX=<private patched prefix> node --test runtime/tests/provider-discovery-headers.test.mjs
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { runInNewContext } from 'node:vm';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import test from 'node:test';

if (!process.env.DSH_PREFIX) throw Error('Set DSH_PREFIX to the pinned test prefix');
const base = join(resolve(process.env.DSH_PREFIX), 'node_modules/@deepseek-ai');
const load = (pkg, file = 'lib/index.js') => import(pathToFileURL(join(base, pkg, file)));
const { TYPERT } = await load('dsh-llm', 'lib/typert.host.js');
const { TYPERT_REMOTE } = await load('dsh-llm', 'lib/typert.remote-client.js');
const { Context } = await load('cordis');
const { default: Loader } = await load('cordis-plugin-loader');
const { LlmRuntime, attributionHeaders } = await load('dsh-llm');
const PiAi = await load('dsh-llm-pi-ai');
const { SettingsForms } = await load('dsh-settings');
const descriptor = TYPERT.invocations.find(item => item.method === 'discoverModels');
const route = 'custom-header-fixture';
let fixtureSequence = 0;

async function fixture(t, { headers = {}, api = 'openai-completions', requiredHeader, unavailable = false } = {}) {
  const received = [];
  const server = createServer(async (request, response) => {
    const body = Buffer.concat(await Array.fromAsync(request)).toString('utf8');
    received.push({ path: request.url, headers: request.headers, body });
    if (requiredHeader && request.headers['x-opencode-session'] !== requiredHeader) {
      response.writeHead(403).end();
    } else if (request.url.startsWith('/v1/models')) {
      response.writeHead(200, { 'content-type': 'application/json' });
      response.end(JSON.stringify(api === 'google-generative-ai'
        ? { models: [{ name: 'models/fixture-model', displayName: 'Fixture Model', supportedGenerationMethods: ['generateContent'] }] }
        : { data: [{ id: 'fixture-model', name: 'Fixture Model' }] }));
    } else if (request.url === '/v1/chat/completions') {
      if (unavailable) {
        response.writeHead(503, { 'content-type': 'application/json' });
        response.end(JSON.stringify({ error: { type: 'server_error', message: 'unavailable' } }));
        return;
      }
      response.writeHead(200, { 'content-type': 'text/event-stream' });
      for (const choice of [{ delta: { role: 'assistant', content: 'ok' }, finish_reason: null },
        { delta: {}, finish_reason: 'stop' }]) {
        response.write(`data: ${JSON.stringify({ id: 'fixture', object: 'chat.completion.chunk', created: 1,
          model: 'fixture-model', choices: [{ index: 0, ...choice }] })}\n\n`);
      }
      response.end('data: [DONE]\n\n');
    } else {
      response.writeHead(404).end();
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => { server.closeAllConnections(); return new Promise(resolve => server.close(resolve)); });
  const baseURL = `http://127.0.0.1:${server.address().port}/v1`;
  const credentialVariable = 'DSH_PROVIDER_HEADERS_FIXTURE_' + ++fixtureSequence;
  const previousCredential = process.env[credentialVariable];
  process.env[credentialVariable] = 'fixture-key';
  t.after(() => {
    if (previousCredential === undefined) delete process.env[credentialVariable];
    else process.env[credentialVariable] = previousCredential;
  });
  let profiles = {
    [route]: { api, baseURL, headers, apiKeyEnv: credentialVariable, models: [{ id: 'fixture-model' }] },
  };
  const ctx = new Context();
  t.after(() => ctx.fiber.dispose());
  await ctx.plugin(LlmRuntime);
  await ctx.plugin(Loader);
  ctx.loader.builtins['provider-headers-fixture'] = PiAi;
  const entryId = await ctx.loader.create({
    id: 'llm-pi-ai', name: 'cordis:provider-headers-fixture', config: { providers: profiles },
  });
  const entry = ctx.loader.resolve(entryId);
  await entry.fiber.await();
  // Use the same Loader update sequence as upstream settings/tests/live-config.ts.
  const setConfig = async value => {
    entry.fiber.resolveConfig(value);
    await entry.update({ config: value });
    await entry.fiber.await();
    ctx.emit('app-boot/config-reload');
    profiles = structuredClone(value.providers);
  };
  return { baseURL, get profiles() { return profiles; }, setConfig, entry,
    received, service: ctx.llm,
    discover(request) {
      const decoded = descriptor.input().create().parse({ settingsNs: 'llm-pi-ai', request });
      return ctx.llm.remoteDiscoverModels(decoded.settingsNs, decoded.request, new AbortController().signal);
    },
  };
}

test('Host and remote client normal and strict codecs carry draft headers', () => {
  const args = { settingsNs: 'llm-pi-ai', request: { baseURL: 'http://127.0.0.1/v1',
    headers: [{ name: 'x-opencode-session', value: 'synthetic-route' }, { name: 'x-empty', value: '' }] } };
  for (const method of [descriptor, TYPERT_REMOTE.methods['llm/discoverModels']]) {
    for (const strict of [false, true]) {
      assert.deepEqual(method.input({ strict }).create().parse(args), args);
      assert.equal(method.input({ strict }).jsonSchemaError, undefined);
      assert.equal(method.input({ strict }).jsonSchema.properties.request.properties.headers.type, 'array');
      assert.throws(() => method.input({ strict }).create().parse({ ...args, request: {
        ...args.request, headers: [{ name: 'x-number', value: 42 }],
      } }));
    }
  }
});

test('header-aware Remote capability delegates through the same real HTTP adapter', async t => {
  const f = await fixture(t, { requiredHeader: 'named-entry' });
  const method = TYPERT_REMOTE.methods['llm/discoverModelsWithHeaders'];
  assert(method, 'older Hosts have no header-aware entry point');
  const hostMethod = TYPERT.invocations.find(item => item.method === 'discoverModelsWithHeaders');
  assert(hostMethod);
  const args = { settingsNs: 'llm-pi-ai', request: { baseURL: f.baseURL, apiKey: 'draft-key',
    headers: [{ name: 'x-opencode-session', value: 'named-entry' }] } };
  for (const item of [method, hostMethod]) {
    assert.deepEqual(item.input({ strict: true }).create().parse(args), args);
    assert.equal(item.input({ strict: true }).jsonSchemaError, undefined);
  }
  const result = await f.service.remoteDiscoverModelsWithHeaders('llm-pi-ai', args.request, new AbortController().signal);
  assert.equal(result[0].id, 'fixture-model');
  assert.equal(f.received[0].headers['x-opencode-session'], 'named-entry');
});

test('bundled browser Remote assembly retains the typed headers and tool schema', async () => {
  let module;
  const require = createRequire(join(base, 'dsh-api-remotes/package.json'));
  runInNewContext(readFileSync(join(base, 'dsh-api-remotes/lib/client.js'), 'utf8'), {
    window: { __ModuleLoader__: { load(entry) { module = entry.factory(require); } } },
  });
  const contributions = [];
  const dispose = await module.apply({ remote: { async $mount(value) { contributions.push(value); return () => {}; } } });
  const method = contributions.flatMap(value => Object.entries(value.methods))
    .find(([key]) => key === 'llm/discoverModelsWithHeaders')?.[1];
  assert(method, 'the browser bundle includes the new Host capability');
  const args = { settingsNs: 'llm-pi-ai', request: { headers: [{ name: '__proto__', value: 'ordinary-header' }] } };
  for (const strict of [false, true]) {
    assert.deepEqual(method.input({ strict }).create().parse(args), args);
    assert.equal(method.input({ strict }).jsonSchemaError, undefined);
  }
  await dispose();
});

test('new draft reaches a real gateway that requires its request header', async t => {
  const f = await fixture(t, { requiredHeader: 'draft-route' });
  const result = await f.discover({ baseURL: f.baseURL, apiKey: 'draft-key',
    headers: [{ name: 'x-opencode-session', value: 'draft-route' }] });
  assert.equal(result[0].id, 'fixture-model');
  assert.equal(f.received[0].headers['x-opencode-session'], 'draft-route');
  assert.equal(f.received[0].headers.authorization, 'Bearer draft-key');
  assert.deepEqual(f.profiles[route].headers, {}, 'a discovery request does not persist its draft');
});

test('omitted headers preserve the stored profile and credential', async t => {
  const f = await fixture(t, { headers: { 'x-opencode-session': 'stored-route' }, requiredHeader: 'stored-route' });
  await f.discover({ provider: route, baseURL: f.baseURL });
  assert.equal(f.received[0].headers['x-opencode-session'], 'stored-route');
  assert.equal(f.received[0].headers.authorization, 'Bearer fixture-key');
});

function settingsFor(f) {
  const inherited = { providers: structuredClone(f.profiles) };
  const entry = f.entry;
  const editor = {
    entries: () => [entry],
    configuration: () => [{ entry, inherited, override: entry.options.config }],
    async edit(target, change) {
      assert.equal(target, entry);
      await f.setConfig(change(structuredClone(entry.options.config), structuredClone(inherited)));
    },
  };
  const settings = Object.create(SettingsForms.prototype);
  Object.assign(settings, { ownerContext: { configEditor: editor, emit() {} },
    revisions: new Map(), presentations: new Map() });
  const revision = () => settings.describe().find(item => item.ns === 'llm-pi-ai').revision;
  return { settings, revision };
}

test('actual settings mutation replaces or clears headers; unset restores the inherited layer', async t => {
  const f = await fixture(t, { headers: { 'x-inherited': 'base' } });
  const { settings, revision } = settingsFor(f);
  const entry = f.entry;
  const headersPath = ['providers', route, 'headers'];
  await settings.mutate('llm-pi-ai', [{ op: 'set', path: headersPath, value: { 'x-saved': 'next' } }], revision());
  await f.discover({ provider: route, baseURL: f.baseURL });
  assert.equal(f.received[0].headers['x-saved'], 'next');
  assert.equal(f.received[0].headers['x-inherited'], undefined);
  await settings.mutate('llm-pi-ai', [{ op: 'set', path: headersPath, value: {} }], revision());
  assert.deepEqual(entry.options.config.providers[route].headers, {});
  await f.discover({ provider: route, baseURL: f.baseURL });
  assert.equal(f.received[1].headers['x-saved'], undefined);
  assert.equal(f.received[1].headers['x-inherited'], undefined);
  await settings.mutate('llm-pi-ai', [{ op: 'unset', path: headersPath }], revision());
  await f.discover({ provider: route, baseURL: f.baseURL });
  assert.equal(f.received[2].headers['x-inherited'], 'base');
});

test('explicit draft headers replace stored keys and an empty list clears them for this request', async t => {
  const f = await fixture(t, { headers: { 'x-old': 'old', 'x-opencode-session': 'stored-route' } });
  await f.discover({ provider: route, baseURL: f.baseURL, headers: [{ name: 'x-new', value: 'next' }] });
  assert.equal(f.received[0].headers['x-new'], 'next');
  assert.equal(f.received[0].headers['x-old'], undefined);
  assert.equal(f.received[0].headers['x-opencode-session'], undefined);
  await f.discover({ provider: route, baseURL: f.baseURL, headers: [] });
  assert.equal(f.received[1].headers['x-old'], undefined);
  assert.equal(f.received[1].headers['x-opencode-session'], undefined);
  assert.deepEqual(f.profiles[route].headers, { 'x-old': 'old', 'x-opencode-session': 'stored-route' });
});

for (const api of ['openai-completions', 'openai-responses', 'anthropic-messages', 'google-generative-ai']) {
  test(`${api} retains controlled auth, version and attribution precedence`, async t => {
    const f = await fixture(t, { api });
    const result = await f.discover({ baseURL: f.baseURL, api, apiKey: 'draft-key', headers: [
      { name: 'x-custom', value: 'visible' }, { name: 'authorization', value: 'ignored-bearer' },
      { name: 'x-api-key', value: 'ignored-key' }, { name: 'anthropic-version', value: 'ignored-version' },
      { name: 'x-goog-api-key', value: 'ignored-google-key' },
      { name: 'user-agent', value: 'ignored-agent' }, { name: 'accept', value: 'ignored-accept' },
    ] });
    assert.equal(result[0].id, 'fixture-model');
    const sent = f.received[0].headers;
    assert.equal(sent['x-custom'], 'visible');
    assert.equal(sent.accept, 'application/json');
    assert.equal(sent['user-agent'], attributionHeaders()['user-agent']);
    if (api === 'anthropic-messages') {
      assert.equal(sent['x-api-key'], 'draft-key');
      assert.equal(sent['anthropic-version'], '2023-06-01');
    } else if (api === 'google-generative-ai') {
      assert.equal(sent['x-goog-api-key'], 'draft-key');
    } else {
      assert.equal(sent.authorization, 'Bearer draft-key');
    }
  });
}

test('OpenCode Go routes each conversation independently, preserving a configured header', async () => {
  const { opencodeGoProvider } = await import(pathToFileURL(join(base, '../@earendil-works/pi-ai/dist/providers/opencode-go.js')));
  const provider = opencodeGoProvider();
  const model = (await provider.getModels()).find(item => item.api === 'openai-completions');
  assert.ok(model);
  const seen = [];
  for (const options of [
    { sessionId: 'first' }, { sessionId: 'second' }, {},
    { sessionId: 'third', headers: { 'X-OpenCode-Session': 'manual-route' } },
  ]) {
    const reply = await provider.stream(model, {
      messages: [{ role: 'user', content: 'Capture only', timestamp: 0 }],
    }, {
      ...options, apiKey: 'fixture-only', maxRetries: 0, maxTokens: 8,
      fetch: async (input, init) => {
        seen.push(new Headers(init?.headers ?? input.headers).get('x-opencode-session'));
        return Response.json({ error: { type: 'invalid_request_error', message: 'fixture' } }, { status: 400 });
      },
    }).result();
    assert.equal(reply.stopReason, 'error');
  }
  assert.deepEqual(seen, ['first', 'second', null, 'manual-route']);
});

test('stored custom headers reach actual inference and attribution still wins', async t => {
  const f = await fixture(t, { headers: { 'x-opencode-session': 'saved-route', 'user-agent': 'ignored-agent' },
    requiredHeader: 'saved-route' });
  const chunks = await Array.fromAsync(f.service.stream({ provider: route, model: 'fixture-model',
    tools: [], messages: [{ role: 'user', content: [{ type: 'text', text: 'synthetic prompt' }] }] }));
  assert.equal(chunks.at(-1).reason.kind, 'stop');
  const sent = f.received.find(item => item.path === '/v1/chat/completions');
  assert(sent);
  assert.equal(sent.headers['x-opencode-session'], 'saved-route');
  assert.equal(sent.headers['user-agent'], attributionHeaders()['user-agent']);
  assert.equal(sent.headers.authorization, 'Bearer fixture-key');
});

test('malformed draft header fails before network and does not echo its value', async t => {
  const f = await fixture(t);
  await assert.rejects(f.discover({ baseURL: f.baseURL, apiKey: 'draft-key',
    headers: [{ name: 'x-route', value: 'synthetic\nprivate-value' }] }), error =>
    error.code === 'llm/model-discovery-rejected' && !error.message.includes('private-value'));
  assert.equal(f.received.length, 0);
});


test('a gateway output limit reaches inference and an explicit model limit wins', async t => {
  const f = await fixture(t);
  for (const maxTokens of [undefined, 65536]) {
    const model = { id: 'fixture-model', ...(maxTokens ? { maxTokens } : {}) };
    await f.setConfig({ providers: {
      [route]: { ...f.profiles[route], defaultContextWindow: 200000, defaultMaxTokens: 64000, models: [model] },
    } });
    const chunks = await Array.fromAsync(f.service.stream({ provider: route, model: model.id,
      tools: [], messages: [{ role: 'user', content: [{ type: 'text', text: 'synthetic prompt' }] }] }));
    assert.equal(chunks.at(-1).reason.kind, 'stop');
    const request = JSON.parse(f.received.at(-1).body);
    assert.equal(request.max_tokens ?? request.max_completion_tokens, maxTokens ?? 64000);
  }
});

test('model off uses the protocol default or the exact configured wire value', async t => {
  const f = await fixture(t);
  for (const off of ['off', null, 'none']) {
    const model = { id: 'fixture-model', reasoningEfforts: { off, high: 'high' } };
    await f.setConfig({ providers: {
      [route]: { ...f.profiles[route], compat: { supportsDeveloperRole: false }, models: [model] },
    } });
    for (const effort of [undefined, 'off', 'high']) {
      const chunks = await Array.fromAsync(f.service.stream({
        provider: route, model: model.id, reasoningEffort: effort, system: 'Synthetic instruction',
        tools: [], messages: [{ role: 'user', content: [{ type: 'text', text: 'synthetic prompt' }] }],
      }));
      assert.equal(chunks.at(-1).reason.kind, 'stop');
      const request = JSON.parse(f.received.at(-1).body);
      assert.equal(request.messages[0].role, 'system');
      assert.equal(request.reasoning_effort, effort === 'high' ? 'high' : (off ?? undefined));
    }
  }
  assert.equal(f.received.length, 9);
});

test('Codex exposes the installed subscription catalog without a second model allowlist', async t => {
  const f = await fixture(t);
  const { openaiCodexProvider } = await import(pathToFileURL(join(base, '../@earendil-works/pi-ai/dist/providers/openai-codex.js')));
  const catalog = await openaiCodexProvider().getModels();
  assert.ok(catalog.length);
  await f.setConfig({ providers: { ...f.profiles, 'openai-codex': {} } });
  const models = await f.service.listModels('openai-codex');
  assert.deepEqual(models.map(m => m.id).sort(), catalog.map(m => m.id).sort());
  assert.deepEqual(f.received, []);
});

test('custom provider retry count survives reload, zero skips recovery, clearing restores the host', async t => {
  const f = await fixture(t, { unavailable: true });
  const { settings, revision } = settingsFor(f);
  const path = ['providers', route, 'retryPolicy'];
  const count = [...path, 'maxRetries'];
  const write = ops => settings.mutate('llm-pi-ai', ops, revision());
  const prepare = () => f.service.prepareCall({ provider: route, model: 'fixture-model' }, new AbortController().signal);
  const initial = (await prepare()).retryPolicy;
  const advanced = { mode: 'normal', retryableCodes: ['SERVER'], backoff: { initialDelayMs: 1, jitterRatio: 0 } };
  await write([{ op: 'set', path, value: advanced }]);
  const setCount = value => write([
    { op: 'set', path: [...path, 'mode'], value: 'normal' },
    { op: 'set', path: count, value },
  ]);
  await setCount(0);
  const zero = (await prepare()).retryPolicy;
  assert.equal(zero.maxRetries, 0);
  assert.deepEqual(zero.retryableCodes, advanced.retryableCodes);
  assert.equal(zero.initialDelayMs, 1);

  // The real recovery listener reads the policy captured by the prepared call.
  const retry = await load('dsh-llm-retry');
  let recover, projection, state;
  const events = [];
  await retry.apply({
    fiber: { uid: 1 },
    sessionProjections: { register(definition) {
      projection = definition;
      state = projection.init();
      return Promise.resolve({ stateOf: () => state });
    } },
    effect(dispose) { t.after(dispose); },
    on(name, callback) {
      assert.equal(name, 'agent/request-error');
      recover = callback;
      return () => {};
    },
  });
  const attempt = async () => {
    const call = await prepare();
    const chunks = await Array.fromAsync(call.stream({ ...call.config, tools: [],
      messages: [{ role: 'user', content: [{ type: 'text', text: 'synthetic prompt' }] }] }));
    const reason = chunks.at(-1).reason;
    assert.equal(reason.kind, 'error');
    assert.equal(reason.failure.code, 'SERVER');
    return recover({
      agent: { session: { append(type, data) {
        events.push(type);
        state = projection.apply(state, { type, data });
      } } },
      turn: 1, step: 1, provider: route, retryPolicy: call.retryPolicy,
      failure: reason.failure, signal: new AbortController().signal,
    }, () => 'stop');
  };
  assert.equal(await attempt(), 'stop');
  assert.equal(f.received.length, 1);
  assert.deepEqual(events, []);

  await setCount(1);
  assert.deepEqual(await attempt(), { kind: 'retry' });
  assert.equal(await attempt(), 'stop');
  assert.equal(f.received.length, 3);
  assert.deepEqual(events, ['llm/retry', 'llm/retry-started']);
  await write([{ op: 'unset', path: count }]);
  assert.equal((await prepare()).retryPolicy.maxRetries, initial.maxRetries);
  assert.deepEqual(f.profiles[route].retryPolicy, advanced);
});
