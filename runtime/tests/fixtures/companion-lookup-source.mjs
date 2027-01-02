// Integrity-bound provider source. On rc.2 its real schema and auth services
// use controlled credentials. The provider, serialization, dispatch and
// result decoders execute unchanged against a real loopback HTTP peer.
// This is SOURCE_HTTP evidence, not a full Cordis/engine boot or paid API test.
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

export async function lookupPeer(t, respond = (_request, response) => {
  response.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
  response.end(JSON.stringify({ results: [{ url: 'https://museum.invalid/notice', title: '馆方公告',
    snippet: '短摘录', summary: '按测试日期临时闭馆', date: null }] }));
}) {
  const requests = [], received = deferred();
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const captured = { url: request.url, headers: request.headers,
      body: JSON.parse(Buffer.concat(chunks).toString('utf8')) };
    requests.push(captured); received.resolve();
    respond(captured, response);
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  return { requests, received, baseURL: `http://127.0.0.1:${server.address().port}/v1/tools` };
}

async function load(path, fetch) {
  const source = await readFile(path, 'utf8');
  const digest = createHash('sha256').update(source).digest('hex');
  const key = `companion-lookup-source-${randomUUID()}`;
  const inject = async (code, globals) => {
    globalThis[Symbol.for(key)] = globals;
    try {
      const setup = `const { ${Object.keys(globals).join(',')} } = globalThis[Symbol.for(${JSON.stringify(key)})];\n`;
      return await import(`data:text/javascript;base64,${Buffer.from(setup + code).toString('base64')}`);
    } finally { delete globalThis[Symbol.for(key)]; }
  };

  // The historical rc.1 after-image was distributed as a standalone file.
  // Current rc.2 tests use the actual imports from the checked prefix.
  if (digest !== 'de76f558035c3a69fbb62e51de928a04d10e13f8cefcd20ed3fdb48b0af06224') {
    const pins = JSON.parse(await readFile(new URL('../../patches/pins.json', import.meta.url), 'utf8'));
    const relative = 'node_modules/@deepseek-ai/dsh-web-deepseek-api/lib/index.js';
    assert.equal(digest, pins.patches['companion/dsh-web-deepseek-api.diff']['0.3.0-rc.2'][relative].after);
    assert.equal(source.match(/^import .+;$/gm).length, 5, 'use the five rc.2 framework imports');
    const require = createRequire(resolve(path));
    const local = spec => pathToFileURL(require.resolve(spec)).href;
    const code = source.replace(/ from "(@deepseek-ai\/[^"]+)";$/gm, (_, spec) => ` from "${local(spec)}";`);
    const plugin = await inject(code, { fetch });
    return { plugin, dependency: name => import(local('@deepseek-ai/' + name)) };
  }
  const schema = { role() { return this; }, volatile() { return this; }, default() { return this; },
    step() { return this; }, min() { return this; }, max() { return this; } };
  const globals = {
    z: { object: () => schema, string: () => schema, number: () => schema, boolean: () => schema },
    credentialRef: value => value, launchEnvironmentOf: () => ({ get: () => undefined }),
    WebError: class extends Error { constructor(message, code, options) { super(message, options); this.code = code; } },
    fetch,
  };
  const imports = source.match(/^import .+;$/gm);
  assert.equal(imports.length, 4, 'only the four framework imports are replaced');
  return { plugin: await inject(source.replace(/^import .+;\n/gm, ''), globals) };
}

export async function lookupSource(path, baseURL, options = {}) {
  const network = [];
  const { plugin, dependency } = await load(path, (url, init) => {
    const address = new URL(url);
    assert.equal(address.hostname, '127.0.0.1', 'source tests never contact a public endpoint');
    assert.equal(init.redirect, 'error');
    network.push({ url, init });
    return options.fetch ? options.fetch(url, init) : globalThis.fetch(url, init);
  });
  const values = { apiKey: undefined, apiKeyEnv: 'LOOKUP_TEST_KEY', baseURL, count: 9, sendOriginalQuestion: true };
  const config = Object.fromEntries(Object.keys(values).map(key => [key, { get: () => values[key] }]));
  const search = new Map(), fetch = new Map(), effects = [], credentialReads = [], accountReads = [];
  const web = { registerSearchProvider(provider) { search.set(provider.id, provider); },
    registerFetchProvider(provider) { fetch.set(provider.id, provider); } };
  const credentials = {
    async describe(reference) { return { configured: options.missingKey !== true }; },
    async resolve(reference) {
      credentialReads.push(reference); options.authEntered?.resolve();
      await options.authGate;
      return options.missingKey ? undefined : { value: 'synthetic-lookup-key' };
    },
  };
  const ctx = { web, effect(fn) { effects.push(fn()); },
    get(name) {
      if (name === 'credentials') return credentials;
      if (name === 'agents') return { currentInitiator: () => ({ session: {
        requestContext: () => ({ provider: 'deepseek-account' }),
        deriveMessages: () => [{ role: 'user', source: { kind: 'user' },
          content: [{ type: 'text', text: 'UNRELATED_PRIVATE_PROMPT' }] }],
      } }) };
      if (name === 'deepseekAccount') return { async resolveToken(endpoint) {
        accountReads.push(endpoint); return options.accountToken;
      } };
    },
  };
  if (dependency) {
    const { Context } = await dependency('cordis');
    const { DeepSeekAuth } = await dependency('dsh-deepseek-auth');
    const owner = new Context();
    owner.provide('credentials', credentials);
    owner.provide('deepseekAccount', {
      async resolveRequestCredential(endpoint) {
        accountReads.push(endpoint);
        if (options.accountToken) return { headers: { 'x-dsh-auth-token': options.accountToken } };
      },
    });
    ctx.deepseekAuth = new DeepSeekAuth(owner);
    ctx.deepseekAuth.connect('account', 'deepseek-account', () => ({ baseURL }));
    // On rc.2 a capability with an explicit endpoint/ref always uses an API
    // key. An account follows the connected deployment instead.
    if (options.accountToken) {
      values.baseURL = undefined;
      values.apiKeyEnv = undefined;
    }
    values.billing = 'auto';
    config.searchBaseURL = config.fetchBaseURL = config.baseURL;
    config.searchApiKeyEnv = config.fetchApiKeyEnv = config.apiKeyEnv;
    config.searchBilling = config.fetchBilling = { get: () => values.billing };
    config.searchRequestsPerSecond = { get: () => 5 };
  }
  plugin.apply(ctx, config);
  const events = [], abort = new AbortController();
  const observer = { guard() { return options.guard?.(); }, observe(event) { events.push(event); options.observe?.(event); } };
  const prepare = request => web.prepareCompanionLookupCall({ llmProvider: 'chosen-other-model-provider', ...request }, abort.signal, observer);
  return { plugin, web, values, search, fetch, events, network, credentialReads, accountReads, abort, prepare,
    dispose() { for (const effect of effects.splice(0)) effect(); } };
}
