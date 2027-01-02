import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

const model = 'workbuddy/deepseek-v4.1-flash';
const baseUrl = 'http://127.0.0.1:3425/v1';
const token = 'fixture-secret';
const profile = {
  id: 'magpie', name: 'Magpie', tokenRef: 'test', baseUrl,
  models: { flash: model, other: 'other', bundled: 'gpt-bundled' },
  env: { DSH_GO_CODEX_MODEL_WINDOWS: '{"other":96000}', DISPLAY_NOTE: 'test' },
};

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'codex models '));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

const bundled = {
  slug: 'gpt-bundled', display_name: 'Bundled', supported_in_api: true,
  base_instructions: 'from installed CLI', model_messages: { instructions_template: 'from CLI' }, shell_type: 'unified_exec',
  supported_reasoning_levels: [{ effort: 'high' }], support_verbosity: true,
  truncation_policy: { mode: 'tokens', limit: 10000 }, experimental_supported_tools: ['some_tool'],
  context_window: 272000, auto_compact_token_limit: 220000,
};

for (const dir of ['agent-host', 'bridge/dsh-go-bridge']) {
  const { AgentHub } = await import(`../${dir}/lib/agents/hub.js`);
  const { codexModelCatalog } = await import(`../${dir}/lib/agents/codex-models.js`);
  const request = {
    baseUrl, token, models: Object.values(profile.models), env: {},
    command: { file: 'fake-codex', args: ['debug', 'models', '--bundled'], verbatim: false },
  };
  const { codexBackend, closeAllCodexHubs } = await import(`../${dir}/lib/vendor/agent-backends/agent-backends.mjs`);

  test(`${dir}: Codex channel passes the actual model ids and merged catalog to app-server`, async t => {
    const home = fixture(t);
    t.after(() => closeAllCodexHubs());
    let file, request, launch;
    const host = { cwd: home, tokenStore: { read: () => token }, debug() {}, warn() {} };
    await assert.rejects(codexBackend.open({ kind: 'create', cwd: home }, host, {
      executable: { path: join(home, 'fake-codex'), version: '0.177.4' },
      env: { CODEX_HOME: home },
      channels: { read: () => ({ active: profile.id, channels: [profile] }) },
      modelCatalog: async params => {
        request = params;
        file = await codexModelCatalog(home, params, {
          fetchImpl: async () => Response.json({ data: [{ id: model, context_window: 1000000 }] }),
          execute: async () => ({ stdout: JSON.stringify({ models: [bundled] }) }),
        });
        return file;
      },
      hubDeps: {
        restartDelaysMs: [],
        transportFactory: options => {
          launch = options;
          throw new Error('stop before spawning');
        },
      },
    }));
    assert.ok(launch);
    const entry = JSON.parse(readFileSync(file, 'utf8')).models[1];
    assert.equal(entry.context_window, 1000000);
    assert.equal(entry.effective_context_window_percent, undefined, 'total alone keeps default headroom');
    assert.equal(request?.baseUrl, baseUrl);
    assert.equal(request.token, token);
    assert.equal(request.home, home);
    assert.equal(request.windows, profile.env.DSH_GO_CODEX_MODEL_WINDOWS);
    assert.equal(request.env.DSH_GO_CODEX_MODEL_WINDOWS, undefined);
    assert.equal(launch.env.DSH_GO_CODEX_MODEL_WINDOWS, undefined);
    assert.equal(launch.env.DISPLAY_NOTE, 'test');
    assert.deepEqual(request.models, [model, 'other', 'gpt-bundled']);
    assert.deepEqual(request.command.args, ['debug', 'models', '--bundled']);
    assert.ok(!Object.values(request.env).includes(token));
    assert.deepEqual(launch.args.slice(-2), ['-c', 'model_catalog_json=' + JSON.stringify(file)]);
    assert.ok(!launch.args.join(' ').includes(token));
    assert.ok(!launch.args.join(' ').includes('model_context_window'));
  });

  test(`${dir}: a gateway without models can follow later menu changes without probing at startup`, async t => {
    const home = fixture(t);
    t.after(() => closeAllCodexHubs());
    const host = { cwd: home, tokenStore: { read: () => token }, debug() {}, warn() {} };
    const probe = t.mock.fn();
    let menu, launch;
    await assert.rejects(codexBackend.open({ kind: 'create', cwd: home }, host, {
      executable: { path: join(home, 'fake-codex'), version: '0.177.4' },
      env: { CODEX_HOME: home },
      channels: { read: () => ({ active: profile.id, channels: [{ ...profile, models: {} }] }) },
      modelCatalog: params => codexModelCatalog(home, params, {
        fetchImpl: probe, onChannelModels: ids => { menu = ids; },
      }),
      hubDeps: {
        restartDelaysMs: [],
        transportFactory: options => { launch = options; throw new Error('stop before spawning'); },
      },
    }));
    assert.ok(launch);
    assert.deepEqual(menu, []);
    assert.equal(probe.mock.callCount(), 0);
    assert.doesNotMatch(launch.args.join(' '), /model_catalog_json/);
  });

  test(`${dir}: AgentHub supplies catalog discovery for Codex even with session-only preferences`, async t => {
    const home = fixture(t);
    const fetch = t.mock.method(globalThis, 'fetch', async () => Response.json({ data: [{ id: model }] }));
    const backend = {
      id: 'codex',
      async open(_target, _host, options) {
        assert.ok(options.prefs);
        assert.equal(await options.modelCatalog({ ...request, home }), undefined);
        throw new Error('mock stopped before launch');
      },
    };
    const hub = new AgentHub({
      dataRoot: home,
      load: async () => ({ claudeBackend: { id: 'claude' }, codexBackend: backend, ACP_PRESETS: [], fileCodexPrefs: () => ({}), useClaudeSdkModule() {} }),
    });
    t.after(() => hub.dispose());
    await assert.rejects(hub.start({ backendId: 'codex', target: { kind: 'create', cwd: home }, persistPrefs: false }), /mock stopped/);
    assert.equal(fetch.mock.callCount(), 1);
  });

  test(`${dir}: channel limits are per configured model, preserve built-ins and invalidate stale catalogs`, async t => {
    const home = fixture(t);
    const calls = [];
    const flash = {
      id: model, context_window: 1000000, max_input_tokens: 1000000, max_output_tokens: 128000,
      model_messages: { instructions_template: 'untrusted' }, api_key: token,
    };
    const rows = [
      flash, { id: 'other', context_window: 128000, max_input_tokens: 96000 },
      { id: 'gpt-bundled', max_input_tokens: 1000000 },
      { id: 'unconfigured', context_window: 1000000 },
    ];
    const load = () => codexModelCatalog(join(home, 'host'), { ...request, home }, {
      fetchImpl: async (url, init) => {
        calls.push([url, init.headers.authorization, init.redirect]);
        return Response.json({ data: rows });
      },
      execute: async () => ({ stdout: JSON.stringify({ models: [bundled] }) }),
    });
    const file = await load();
    assert.deepEqual(calls, [[baseUrl + '/models', 'Bearer ' + token, 'manual']]);
    const json = readFileSync(file, 'utf8');
    assert.doesNotMatch(json, /fixture-secret|untrusted/);
    const { models } = JSON.parse(json);
    assert.deepEqual(models[0], bundled);
    assert.deepEqual(models.slice(1).map(m => [m.slug, m.context_window, m.max_context_window, m.effective_context_window_percent]), [
      [model, 1000000, 1000000, 100], ['other', 96000, 96000, 100],
    ]);
    assert.equal(models[1].base_instructions, bundled.base_instructions);
    assert.equal(models[1].auto_compact_token_limit, undefined);
    assert.deepEqual(models[1].experimental_supported_tools, []);
    rows.reverse();
    assert.equal(await load(), file, 'provider ordering does not restart app-server');
    flash.context_window = 512000;
    const changed = await load();
    assert.notEqual(changed, file);
    assert.equal(JSON.parse(readFileSync(changed, 'utf8')).models.find(m => m.slug === model).context_window, 512000);
    assert.equal(readFileSync(file, 'utf8'), json, 'the previous hub keeps its launch catalog');
    flash.context_window = 0;
    flash.context_length = 64000;
    const fallback = JSON.parse(readFileSync(await load(), 'utf8')).models.find(m => m.slug === model);
    assert.equal(fallback.context_window, 64000, 'a zero placeholder does not mask context_length');
  });

  test(`${dir}: gateway discovery cannot borrow a same-named fallback model or enter cooldown`, async t => {
    const home = fixture(t);
    const { createChannelGateway } = await import(`../${dir}/lib/agents/gateway.js`);
    const route = (id, window) => ({
      channel: { id, models: [model], endpoints: { responses: `https://${id}.invalid/v1` } },
      token: id + '-secret', window,
    });
    const first = route('first', 128000), second = route('second', 1000000), seen = [];
    let active = first, offline = true;
    const gateway = createChannelGateway({
      resolveRoute: () => ({ backendId: 'codex', ...active, fallbacks: active === first ? [second] : [] }),
      fetchImpl: async (url, init) => {
        const provider = url.includes('first.invalid') ? first : second;
        seen.push([url, init.headers.authorization]);
        if (offline && provider === first) return new Response('', { status: 503 });
        return Response.json({ data: [{ id: model, max_input_tokens: provider.window }] });
      },
    });
    t.after(() => gateway.close());
    await gateway.ensureStarted();
    const endpoint = gateway.endpointFor('codex');
    const load = () => codexModelCatalog(home, {
      ...request, models: [model], baseUrl: endpoint.v1Url, token: endpoint.token, home,
    }, {
      fetchImpl: gateway.fetchCodexModels,
      execute: async () => ({ stdout: JSON.stringify({ models: [bundled] }) }),
    });
    assert.equal(await load(), undefined, 'an offline primary must keep the CLI fallback');
    assert.deepEqual(seen, [['https://first.invalid/v1/models', 'Bearer first-secret']]);
    offline = false;
    const one = await load();
    active = second;
    const two = await load();
    active = first;
    assert.equal(await load(), one);
    assert.equal(seen.length, 4);
    assert.deepEqual([one, two].map(file => JSON.parse(readFileSync(file, 'utf8')).models.at(-1).context_window), [128000, 1000000]);
    assert.deepEqual(gateway.status().routes, [], 'catalog probes do not count as traffic or affect channel health');
  });

  test(`${dir}: explicit windows work offline and skip discovery for a fully specified channel`, async t => {
    const home = fixture(t);
    const windows = JSON.stringify({ [model]: 500000, unrelated: 900000 });
    let reads = 0;
    const load = models => codexModelCatalog(home, { ...request, home, models, windows }, {
      fetchImpl: async () => { reads++; throw new Error('offline'); },
      execute: async () => ({ stdout: JSON.stringify({ models: [bundled] }) }),
    });
    const file = await load([model]);
    assert.equal(reads, 0);
    assert.equal(await load([model, 'other']), file);
    assert.equal(reads, 1);
    const { models } = JSON.parse(readFileSync(file, 'utf8'));
    assert.deepEqual(models.slice(1).map(m => [m.slug, m.context_window, m.effective_context_window_percent]), [[model, 500000, 100]]);
    const { resolveAcpChannelEnv } = await import(`../${dir}/lib/agents/acp-env.js`);
    const env = resolveAcpChannelEnv({ backendId: 'acp:agy', channel: { extraEnv: profile.env }, key: token });
    assert.equal(env.DISPLAY_NOTE, 'test');
    assert.equal(env.DSH_GO_CODEX_MODEL_WINDOWS, undefined);
  });

  test(`${dir}: the child profile owns its catalog unless CODEX_HOME selects another directory`, async t => {
    const home = fixture(t);
    const user = join(home, 'channel user');
    mkdirSync(join(user, '.codex'), { recursive: true });
    writeFileSync(join(user, '.codex', 'config.toml'), 'model_catalog_json = "custom.json"\n');
    const probe = t.mock.fn(async () => Response.json({ data: [] }));
    const menu = t.mock.fn();
    const load = (platform, env) => codexModelCatalog(home, { ...request, home, env }, {
      platform, fetchImpl: probe, onChannelModels: menu,
    });
    await load('linux', { HOME: user, USERPROFILE: home });
    await load('win32', { HOME: home, UserProfile: user });
    assert.equal(probe.mock.callCount(), 0);
    assert.equal(menu.mock.callCount(), 0);
    await load('linux', { HOME: user, CODEX_HOME: home });
    await load('win32', { USERPROFILE: user, Codex_Home: home });
    assert.equal(probe.mock.callCount(), 2);
    assert.equal(menu.mock.callCount(), 2);
  });

  test(`${dir}: missing data and old CLI retain defaults, user catalog has precedence`, async t => {
    const home = fixture(t);
    let reads = 0, exports = 0;
    const load = rows => codexModelCatalog(home, { ...request, home }, {
      fetchImpl: async () => { reads++; return Response.json({ data: rows }); },
      execute: async () => { exports++; throw new Error('unknown subcommand'); },
    });
    assert.equal(await load([{ id: model, max_output_tokens: 128000 }]), undefined);
    assert.equal(await load([{ id: model, context_window: -1, max_input_tokens: 'unknown' }]), undefined);
    assert.equal(exports, 0);
    assert.equal(await load([{ id: model, context_window: 500000 }]), undefined);
    assert.equal(exports, 1);
    const config = 'model_catalog_json = "/my/catalog.json"\n';
    writeFileSync(join(home, 'config.toml'), config);
    assert.equal(await load([{ id: model, context_window: 500000 }]), undefined);
    assert.equal(reads, 3);
    assert.equal(readFileSync(join(home, 'config.toml'), 'utf8'), config);
  });
}
