// End-to-end tests for multi-backend model channels, independent OAuth probing,
// non-invasive ACP env/config injection, agy-auth.json cleanup, Pi OAuth safety,
// Claude 6-slot mapping, dataRoot credential isolation, gateway port/token sync,
// hot-switch vs restartLive semantics, channel-test, and gateway-status.
//   node --test runtime/tests/agent-host-all-backends-channels.test.mjs
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { createAgentCommands, runAgentCommand } from '../agent-host/lib/agents/commands.js';
import { piOAuthBackupRef } from '../agent-host/lib/agents/api-keys.js';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { createChannelGateway } from '../agent-host/lib/agents/gateway.js';
import { detectOAuth } from '../agent-host/lib/agents/oauth-detect.js';
import { channelHomeSlug } from '../agent-host/lib/agents/acp-env.js';

const vendor = await import('../agent-host/lib/vendor/agent-backends/agent-backends.mjs');
const KEY_A = 'dsh-test-key-aaaa-0000-1111';
const KEY_B = 'dsh-test-key-bbbb-2222-3333';
const PARENT_GEMINI_KEY = 'dsh-test-parent-gemini-key';

const FAKE_PI_SDK = `
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
export const getAgentDir = () => process.env.PI_CODING_AGENT_DIR;
const file = () => join(getAgentDir(), 'auth.json');
const stored = () => existsSync(file()) ? JSON.parse(readFileSync(file(), 'utf8')) : {};
const store = data => writeFileSync(file(), JSON.stringify(data));
const PROVIDERS = [
  { id: 'anthropic', name: 'Anthropic', auth: { apiKey: { name: 'Anthropic API key',
    async login(interaction) { return { type: 'api_key', key: await interaction.prompt({ type: 'secret', message: 'Enter key' }) }; } } } },
  { id: 'deepseek', name: 'DeepSeek', auth: { apiKey: { name: 'DeepSeek API key',
    async login(interaction) { return { type: 'api_key', key: await interaction.prompt({ type: 'secret', message: 'Enter key' }) }; } } } },
];
export const SettingsManager = { create: () => ({ getGlobalSettings: () => ({}), getHttpIdleTimeoutMs: () => 0, getOrCreateDeviceId: () => 'device' }) };
export const ModelRuntime = { async create() { return {
  getProviders: () => PROVIDERS,
  getProviderAuthStatus: id => ({ configured: Boolean(stored()[id]), source: 'stored' }),
  isUsingOAuth: id => stored()[id]?.type === 'oauth',
  async login(id, type, interaction) { const cred = await PROVIDERS.find(each => each.id === id).auth.apiKey.login(interaction); store({ ...stored(), [id]: cred }); },
  async refresh() {},
  async settleCredentialWrites() {},
  async listCredentials() { return Object.keys(stored()).map(providerId => ({ providerId })); },
  async logout(id) { const data = stored(); delete data[id]; store(data); },
}; } };
`;

function createMockGatewayModule({ port = 43210, token = 'gwloopbacktoken0123456789abcdef', fetchCodexModels } = {}) {
  let running = false;
  let routeResolver;
  const routeChanges = [];
  const probeCalls = [];
  const closed = [];
  const backendSlugFor = channelHomeSlug;
  return {
    routeChanges,
    probeCalls,
    closed,
    resolveRoute: slug => routeResolver?.(slug),
    module: {
      backendSlugFor,
      createChannelGateway({ resolveRoute }) {
        routeResolver = resolveRoute;
        const discovery = createChannelGateway({ resolveRoute, fetchImpl: fetchCodexModels });
        return {
          codexModelsTarget: discovery.codexModelsTarget,
          fetchCodexModels: fetchCodexModels && discovery.fetchCodexModels,
          async ensureStarted() {
            running = true;
            return { host: '127.0.0.1', port, token };
          },
          endpointFor(backendId) {
            if (!running) return null;
            const slug = backendSlugFor(backendId);
            return {
              slug,
              token,
              rootUrl: `http://127.0.0.1:${port}/gw/${slug}`,
              v1Url: `http://127.0.0.1:${port}/gw/${slug}/v1`,
            };
          },
          status() {
            return {
              running,
              host: '127.0.0.1',
              port: running ? port : 0,
              routes: running ? [{ backend: 'claude', channelId: 'gw', channelName: 'GW', upstreamProtocol: 'anthropic', translated: false, requests: 1, failovers: 0, lastError: null, lastLatencyMs: 12 }] : [],
            };
          },
          notifyRouteChange(backendId) {
            routeChanges.push(backendId);
          },
          async close() {
            running = false;
            closed.push(port);
          },
        };
      },
      async probeChannel(options) {
        probeCalls.push(options);
        return {
          ok: true,
          status: 200,
          latencyMs: 25,
          method: options.probe === 'chat' ? 'chat' : 'models',
          protocol: options.protocol,
          modelCount: 2,
          models: ['m1', 'm2'],
          error: null,
          hint: null,
        };
      },
    },
  };
}

function makeFakeSession(backendId, sessionId, cwd) {
  return {
    ref: { backendId, sessionId },
    cwd,
    status: 'idle',
    disposed: false,
    capabilities: {},
    history: async () => [{ type: 'session.ready', sessionId, cwd }],
    subscribe: () => () => {},
    async dispose() { this.disposed = true; this.status = 'disposed'; },
  };
}

function fixture(t, { realAcp = false, gatewayOpts, onOpen, onSessionEvent } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'agent-all-channels-'));
  const home = join(root, 'home');
  const bin = join(root, 'bin');
  const piDir = join(root, 'pi');
  const codexHome = join(root, 'codex');
  const xdgData = join(root, 'xdg-data');
  mkdirSync(home, { recursive: true });
  mkdirSync(bin, { recursive: true });
  mkdirSync(piDir, { recursive: true });
  mkdirSync(codexHome, { recursive: true });
  mkdirSync(xdgData, { recursive: true });

  // Fake pi package on PATH.
  const pkg = join(bin, 'node_modules', '@earendil-works', 'pi-coding-agent');
  mkdirSync(join(pkg, 'dist', 'bundle'), { recursive: true });
  writeFileSync(join(pkg, 'package.json'), JSON.stringify({ name: '@earendil-works/pi-coding-agent', type: 'module', main: './dist/index.js' }));
  writeFileSync(join(pkg, 'dist', 'bundle', 'cli.js'), '', { mode: 0o755 });
  writeFileSync(join(pkg, 'dist', 'index.js'), FAKE_PI_SDK);
  if (process.platform === 'win32') writeFileSync(join(bin, 'pi.cmd'), '@exit /b 95\r\n');
  else symlinkSync(join(pkg, 'dist', 'bundle', 'cli.js'), join(bin, 'pi'));

  const envNames = ['PATH', 'HOME', 'USERPROFILE', 'DSH_HOME', 'CODEX_HOME', 'PI_CODING_AGENT_DIR', 'XDG_DATA_HOME',
    'CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_OAUTH_TOKEN', 'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_GENAI_USE_VERTEXAI',
    'GOOGLE_GEMINI_BASE_URL', 'LOCALAPPDATA'];
  const saved = Object.fromEntries(envNames.map(name => [name, process.env[name]]));
  Object.assign(process.env, {
    PATH: bin,
    HOME: home,
    USERPROFILE: home,
    DSH_HOME: join(root, 'dsh'),
    CODEX_HOME: codexHome,
    PI_CODING_AGENT_DIR: piDir,
    XDG_DATA_HOME: xdgData,
    LOCALAPPDATA: join(root, 'localappdata'),
  });
  for (const name of ['CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_OAUTH_TOKEN', 'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GOOGLE_GENAI_USE_VERTEXAI', 'GOOGLE_GEMINI_BASE_URL']) {
    delete process.env[name];
  }

  // Local fake ACP script that logs argv and selected env vars.
  const records = join(root, 'acp-calls.jsonl');
  const script = join(root, 'fake-acp.cjs');
  writeFileSync(script, [
    "const fs = require('node:fs');",
    "const keys = ['GEMINI_API_KEY','GOOGLE_GEMINI_BASE_URL','GEMINI_CLI_HOME','GEMINI_MODEL','GOOGLE_API_KEY','GOOGLE_GENAI_USE_VERTEXAI','OPENCODE_CONFIG','DSH_GO_OPENCODE_API_KEY','OPENAI_BASE_URL','OPENAI_API_KEY','OPENAI_MODEL','QWEN_MODEL','ANTHROPIC_BASE_URL','ANTHROPIC_AUTH_TOKEN','ANTHROPIC_API_KEY','MY_CUSTOM_FLAG'];",
    "const snapEnv = () => Object.fromEntries(keys.filter(k => Object.hasOwn(process.env, k)).map(k => [k, process.env[k]]));",
    "const record = (method) => fs.appendFileSync(process.argv[2], JSON.stringify({ tag: process.argv[3], method, argv: process.argv.slice(4), env: snapEnv() }) + '\\n');",
    "if (process.argv[4] === '--version') { record('version'); console.log('1.0.0'); process.exit(0); }",
    "const rl = require('node:readline').createInterface({ input: process.stdin });",
    "const send = (id, result) => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, result }) + '\\n');",
    "rl.on('line', line => {",
    "  const msg = JSON.parse(line);",
    "  record(msg.method);",
    "  if (msg.method === 'initialize') send(msg.id, { protocolVersion: 1, agentCapabilities: {}, authMethods: [{ id: 'gemini-api-key', name: 'Gemini API key' }] });",
    "  if (msg.method === 'authenticate') send(msg.id, {});",
    "  if (msg.method === 'session/new') send(msg.id, { sessionId: process.argv[3] + '-' + process.pid });",
    "  if (msg.method === 'session/prompt') send(msg.id, { stopReason: 'end_turn' });",
    "});",
  ].join('\n'));

  const dataRoot = join(root, 'agents');
  const openedNative = [];
  let seq = 0;
  const mockNative = id => ({
    id,
    descriptor: { label: id },
    async detect() { return { installed: true, auth: 'missing' }; },
    async open(target, host, options) {
      const session = makeFakeSession(id, `${id}-${++seq}`, target.cwd ?? root);
      await onOpen?.(session, host, options);
      openedNative.push(session);
      return session;
    },
  });

  const presets = realAcp
    ? ['agy', 'pi', 'gemini', 'opencode', 'qwen'].map(key => ({
      key,
      label: key,
      command: process.execPath,
      args: [script, records, key, ...(key === 'qwen' ? ['--experimental-acp'] : ['acp'])],
      versionArgs: [script, records, key, '--version'],
    }))
    : [
      { key: 'agy', label: 'Antigravity', command: 'agy', args: ['acp'] },
      { key: 'pi', label: 'Pi', command: 'pi-acp', args: [] },
      { key: 'gemini', label: 'Gemini CLI', command: 'gemini', args: ['--experimental-acp'] },
      { key: 'opencode', label: 'OpenCode', command: 'opencode', args: ['acp'] },
      { key: 'qwen', label: 'Qwen Code', command: 'qwen', args: ['--experimental-acp'] },
    ];

  const gw = createMockGatewayModule(gatewayOpts);
  const hubs = [];
  const makeHub = (customDataRoot = dataRoot, customGw = gw) => {
    const hub = new AgentHub({
      dataRoot: customDataRoot,
      onSessionEvent,
      gatewayFactory: async () => customGw.module,
      load: async () => ({
        ...vendor,
        claudeBackend: mockNative('claude'),
        codexBackend: mockNative('codex'),
        ACP_PRESETS: presets,
        ...(realAcp ? {} : { createAcpBackend: spec => mockNative(`acp:${spec.key}`) }),
      }),
    });
    hubs.push(hub);
    return hub;
  };
  const hub = makeHub();
  const commands = createAgentCommands(hub);

  t.after(async () => {
    await Promise.all(hubs.map(h => h.dispose()));
    for (const [name, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
    rmSync(root, { recursive: true, force: true });
  });

  const json = file => (existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : undefined);
  return {
    root, home, piDir, codexHome, xdgData, dataRoot, script, records, hub, gw, openedNative, makeHub,
    calls: () => (existsSync(records) ? readFileSync(records, 'utf8').trim().split('\n').filter(Boolean).map(l => JSON.parse(l)) : []),
    native: (id, dr = dataRoot) => json(join(dr, 'backends', id.replace(':', '-'), id === 'acp:agy' ? 'api-keys.json' : 'channels.json')),
    piAuth: () => json(join(piDir, 'auth.json')) ?? {},
    piModels: () => json(join(piDir, 'models.json'))?.providers ?? {},
    token: ref => vendor.fileChannelTokens().read(ref),
    async run(message, targetHub = hub) {
      const cmds = targetHub === hub ? commands : createAgentCommands(targetHub);
      const reply = await runAgentCommand(cmds, { id: 1, ...message });
      assert.doesNotMatch(JSON.stringify(reply), /dsh-test-key/);
      return reply;
    },
  };
}

test('oauth-detect probes local OAuth independently and is never masked by active third-party channels', async t => {
  const f = fixture(t);

  // Empty home -> missing (except darwin claude / agy / custom -> unknown).
  assert.equal(detectOAuth('codex', { home: f.home, env: process.env }).status, 'missing');
  assert.equal(detectOAuth('acp:pi', { home: f.home, env: process.env }).status, 'missing');
  assert.equal(detectOAuth('acp:gemini', { home: f.home, env: process.env }).status, 'missing');
  assert.equal(detectOAuth('acp:qwen', { home: f.home, env: process.env }).status, 'missing');
  assert.equal(detectOAuth('acp:opencode', { home: f.home, env: process.env }).status, 'missing');
  assert.equal(detectOAuth('acp:agy', { home: f.home, env: process.env }).status, 'unknown');
  assert.equal(detectOAuth('acp:agy', { home: f.home, env: process.env, cachedStatus: 'ok' }).status, 'ok');
  assert.equal(detectOAuth('claude', { home: f.home, env: process.env, platform: 'darwin' }).status, 'unknown');
  assert.equal(detectOAuth('claude', { home: f.home, env: process.env, platform: 'linux' }).status, 'missing');

  // Seed OAuth credentials for all 6 file-backed backends.
  mkdirSync(join(f.home, '.claude'), { recursive: true });
  writeFileSync(join(f.home, '.claude', '.credentials.json'), JSON.stringify({ claudeAiOauth: { accessToken: 'tok' } }));
  writeFileSync(join(f.codexHome, 'auth.json'), JSON.stringify({ tokens: { access_token: 'tok' } }));
  writeFileSync(join(f.piDir, 'auth.json'), JSON.stringify({ anthropic: { type: 'oauth', access: 'tok' } }));
  mkdirSync(join(f.home, '.gemini'), { recursive: true });
  writeFileSync(join(f.home, '.gemini', 'oauth_creds.json'), JSON.stringify({ refresh_token: 'tok' }));
  mkdirSync(join(f.home, '.qwen'), { recursive: true });
  writeFileSync(join(f.home, '.qwen', 'oauth_creds.json'), JSON.stringify({ access_token: 'tok' }));
  mkdirSync(join(f.xdgData, 'opencode'), { recursive: true });
  writeFileSync(join(f.xdgData, 'opencode', 'auth.json'), JSON.stringify({ openai: { type: 'oauth', refresh: 'tok' } }));

  // Activate a gateway channel on Claude, Codex, Gemini, Qwen, OpenCode.
  const saved = await f.run({
    op: 'channel-save',
    name: 'Unified Relay',
    endpoints: { anthropic: 'https://relay.example.com/anthropic', openai: 'https://relay.example.com/v1' },
    models: ['claude-sonnet-4-5'],
    transport: 'gateway',
    key: KEY_A,
  });
  assert.equal(saved.ok, true);
  assert.equal(saved.result.channel.transport, 'gateway');
  assert.deepEqual(saved.result.channel.fits, ['claude', 'codex', 'acp:agy', 'acp:pi', 'acp:gemini', 'acp:opencode', 'acp:qwen']);

  for (const backend of ['claude', 'codex', 'acp:gemini', 'acp:opencode', 'acp:qwen']) {
    const used = await f.run({ op: 'channel-use', channelId: 'unified-relay', backend, on: true });
    assert.equal(used.ok, true, backend);
  }

  const listed = (await f.run({ op: 'channels' })).result;
  const byBackend = Object.fromEntries(listed.targets.map(row => [row.backend, row]));
  for (const id of ['claude', 'codex', 'acp:pi', 'acp:gemini', 'acp:qwen', 'acp:opencode']) {
    assert.equal(byBackend[id].oauth, 'ok', `${id} oauth must stay visible even while channel is active`);
  }
  assert.equal(byBackend.claude.active, 'unified-relay');
  assert.equal(byBackend.claude.gatewayActive, true);
  assert.equal(byBackend.codex.active, 'unified-relay');
  assert.equal(byBackend['acp:gemini'].active, 'unified-relay');

  // hub.list() surfaces activeChannel summary + independent oauth.
  const rows = await f.hub.list();
  const claudeRow = rows.find(r => r.id === 'claude');
  assert.equal(claudeRow.oauth, 'ok');
  assert.deepEqual(claudeRow.activeChannel, {
    id: 'unified-relay',
    name: 'Unified Relay',
    transport: 'gateway',
    protocol: 'anthropic',
    host: 'relay.example.com',
  });
});

test('acp:agy injects custom GOOGLE_GEMINI_BASE_URL, cleans agy-auth.json on unbind, and keeps parent key when inactive', { timeout: 20_000 }, async t => {
  const f = fixture(t, { realAcp: true });
  process.env.GEMINI_API_KEY = PARENT_GEMINI_KEY;

  await f.run({
    op: 'channel-save',
    name: 'Gemini Proxy',
    endpoints: { gemini: 'https://gemini-proxy.example.com/v1beta' },
    models: ['gemini-2.5-pro'],
    key: KEY_A,
  });
  const on = await f.run({ op: 'channel-use', channelId: 'gemini-proxy', backend: 'acp:agy', on: true });
  assert.equal(on.ok, true);

  assert.equal((await f.hub.list()).find(r => r.id === 'acp:agy').activeChannel.fallbackModel, undefined);
  // Open real ACP child -> gets channel key AND custom GOOGLE_GEMINI_BASE_URL.
  const liveKey = await f.hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: f.root } });
  const newCall = f.calls().filter(c => c.tag === 'agy' && c.method === 'session/new').at(-1);
  assert.equal(newCall.env.GEMINI_API_KEY, KEY_A);
  assert.equal(newCall.env.GOOGLE_GEMINI_BASE_URL, 'https://gemini-proxy.example.com/v1beta');
  await f.hub.close(liveKey);

  // Switch acp:agy to a gateway channel (non-Gemini upstream) -> gets loopback token + gateway rootUrl!
  await f.run({
    op: 'channel-save',
    name: 'Agy Gateway',
    endpoints: { openai: 'https://relay.example.com/v1' },
    models: ['gpt-5'],
    transport: 'gateway',
    key: KEY_B,
  });
  assert.equal((await f.run({ op: 'channel-use', channelId: 'agy-gateway', backend: 'acp:agy', on: true })).ok, true);
  assert.equal((await f.hub.list()).find(r => r.id === 'acp:agy').activeChannel.fallbackModel, 'gpt-5');
  const gwKey = await f.hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: f.root } });
  const gwCall = f.calls().filter(c => c.tag === 'agy' && c.method === 'session/new').at(-1);
  assert.equal(gwCall.env.GEMINI_API_KEY, 'gwloopbacktoken0123456789abcdef');
  assert.equal(gwCall.env.GOOGLE_GEMINI_BASE_URL, 'http://127.0.0.1:43210/gw/agy');
  await f.hub.close(gwKey);

  // Simulate vendored agy-auth.json pinning gemini-api-key.
  const agyAuthFile = join(f.dataRoot, 'backends', 'acp-agy', 'agy-auth.json');
  writeFileSync(agyAuthFile, JSON.stringify({ methodId: 'gemini-api-key' }));

  // Switch back to official OAuth via channelId: null -> cleans agy-auth.json!
  const off = await f.run({ op: 'channel-use', channelId: null, backend: 'acp:agy' });
  assert.equal(off.ok, true);
  assert.equal(existsSync(agyAuthFile), false, 'gemini-api-key residue must be removed on unbind');

  // Verify oauth-personal is NOT deleted if present.
  writeFileSync(agyAuthFile, JSON.stringify({ methodId: 'oauth-personal' }));
  await f.run({ op: 'channel-use', channelId: null, backend: 'acp:agy' });
  assert.equal(existsSync(agyAuthFile), true, 'oauth-personal must be preserved');

  // Inactive agy still inherits parent GEMINI_API_KEY (existing contract).
  const key2 = await f.hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: f.root } });
  const afterOff = f.calls().filter(c => c.tag === 'agy' && c.method === 'session/new').at(-1);
  assert.equal(afterOff.env.GEMINI_API_KEY, PARENT_GEMINI_KEY);
  assert.equal(afterOff.env.GOOGLE_GEMINI_BASE_URL, undefined);
  await f.hub.close(key2);
});

test('acp:pi preserves OAuth in gateway mode (loopback token only) and backs up/restores OAuth for piProvider-only channels', async t => {
  const f = fixture(t);
  // Seed existing Pi OAuth and user provider in models.json.
  writeFileSync(join(f.piDir, 'auth.json'), JSON.stringify({ anthropic: { type: 'oauth', access: 'oauth-secret-token' } }));
  writeFileSync(join(f.piDir, 'models.json'), JSON.stringify({
    providers: { ollama: { baseUrl: 'http://localhost:11434/v1', api: 'openai-completions', models: [{ id: 'qwen3' }] } },
  }));

  // 1. Gateway channel writes models.json with loopback token ONLY, never real key or auth.json overwrite.
  await f.run({
    op: 'channel-save',
    name: 'Pi Gateway',
    endpoints: { openai: 'https://relay.example.com/v1' },
    models: ['gpt-5'],
    piProvider: 'anthropic',
    transport: 'gateway',
    key: KEY_A,
  });
  assert.equal((await f.run({ op: 'channel-use', channelId: 'pi-gateway', backend: 'acp:pi', on: true })).ok, true);
  assert.deepEqual(f.piAuth(), { anthropic: { type: 'oauth', access: 'oauth-secret-token' } }, 'auth.json OAuth untouched');
  const models = f.piModels();
  assert.ok(models.ollama, 'existing user provider preserved');
  assert.ok(models['dsh-go-pi-gateway'], 'hub provider added');
  assert.equal(models['dsh-go-pi-gateway'].apiKey, 'gwloopbacktoken0123456789abcdef', 'only loopback token on disk');
  assert.notEqual(models['dsh-go-pi-gateway'].apiKey, KEY_A);
  assert.match(models['dsh-go-pi-gateway'].baseUrl, /^http:\/\/127\.0\.0\.1:43210\/gw\/c-[0-9a-f]{8}\/v1$/);
  // Gateway route resolves real upstream key by per-channel Pi slug.
  const piSlug = channelHomeSlug('acp:pi:pi-gateway');
  const resolved = f.gw.resolveRoute(piSlug);
  assert.equal(resolved.backendId, 'acp:pi');
  assert.equal(resolved.token, KEY_A);
  await f.run({ op: 'channel-use', channelId: 'pi-gateway', backend: 'acp:pi', on: false });

  // 2. Direct channel with piProvider ONLY (no endpoints) when OAuth exists -> backs up OAuth in DSH credential store (no plaintext file) and restores on unbind.
  const piDataDir = join(f.dataRoot, 'backends', 'acp-pi');
  const legacyBackupFile = join(piDataDir, 'oauth-backup.json');
  const backupRef = piOAuthBackupRef(piDataDir, 'anthropic');
  await f.run({
    op: 'channel-save',
    name: 'Pi Anthropic Direct',
    endpoints: {},
    piProvider: 'anthropic',
    key: KEY_B,
  });
  assert.equal((await f.run({ op: 'channel-use', channelId: 'pi-anthropic-direct', backend: 'acp:pi', on: true })).ok, true);
  assert.deepEqual(f.piAuth().anthropic, { type: 'api_key', key: KEY_B });
  assert.equal(existsSync(legacyBackupFile), false, 'OAuth backup must never be written to plaintext oauth-backup.json');
  assert.deepEqual(JSON.parse(f.token(backupRef)), { type: 'oauth', access: 'oauth-secret-token' });
  // Independent OAuth probe still sees backed-up OAuth as ok.
  assert.equal(detectOAuth('acp:pi', { home: f.home, env: process.env, dataDir: piDataDir }).status, 'ok');
  // Unbinding restores exact original OAuth entry and erases the backup ref!
  await f.run({ op: 'channel-use', channelId: 'pi-anthropic-direct', backend: 'acp:pi', on: false });
  assert.deepEqual(f.piAuth().anthropic, { type: 'oauth', access: 'oauth-secret-token' });
  assert.equal(f.token(backupRef), undefined, 'backup credential ref must be erased after restore');
  assert.equal(existsSync(legacyBackupFile), false);

  // 3. Legacy oauth-backup.json migration: restoring reads and deletes the legacy plaintext file.
  mkdirSync(piDataDir, { recursive: true });
  writeFileSync(legacyBackupFile, JSON.stringify({ deepseek: { type: 'oauth', access: 'legacy-ds-oauth' } }));
  await f.run({
    op: 'channel-save',
    name: 'Pi DeepSeek Direct',
    endpoints: {},
    piProvider: 'deepseek',
    key: KEY_B,
  });
  assert.equal((await f.run({ op: 'channel-use', channelId: 'pi-deepseek-direct', backend: 'acp:pi', on: true })).ok, true);
  await f.run({ op: 'channel-use', channelId: 'pi-deepseek-direct', backend: 'acp:pi', on: false });
  assert.deepEqual(f.piAuth().deepseek, { type: 'oauth', access: 'legacy-ds-oauth' });
  assert.equal(existsSync(legacyBackupFile), false, 'legacy oauth-backup.json must be removed once restored');
});

test('#4424 new Gemini sessions deliver prompts with a large device login journal', { timeout: 25_000 }, async t => {
  let end;
  const f = fixture(t, {
    realAcp: true,
    onSessionEvent(_, event) {
      if (event.type === 'turn.end') end.resolve(event.reason);
    },
  });
  await f.run({ op: 'channel-save', name: 'Journal', endpoints: { gemini: 'https://gemini.example.invalid/v1beta' },
    models: ['test-model'], key: KEY_A });
  await f.run({ op: 'channel-use', channelId: 'journal', backend: 'acp:gemini', on: true });

  // Keep the channel refs behind the device mapping, as in the reported 35k-line file.
  const file = join(process.env.DSH_HOME, '.credentials.yaml');
  const devices = Array.from({ length: 7033 }, (_, i) => [
    '        synthetic-device-' + i + ':',
    '          deviceId: 00000000-1111-2222-3333-' + String(i).padStart(12, '0'),
    '          expiresAt: 1912345678900',
    '          directory: desktop-session-' + (i % 3),
    '          revoked: false',
  ].join('\r\n'));
  const journal = ['records:', '  sample:', '    payload:', '      credentials:', ...devices, readFileSync(file, 'utf8')].join('\r\n');
  writeFileSync(file, journal);
  for (let i = 0; i < 2; i++) {
    end = Promise.withResolvers();
    const key = await f.hub.start({ backendId: 'acp:gemini', target: { kind: 'create', cwd: f.root } });
    const result = await f.hub.submit(key, { text: 'hello', clientMessageId: 'journal-' + i });
    assert.equal(result.accepted, true);
    assert.equal((await end.promise).kind, 'completed');
    await f.hub.close(key);
  }
  assert.deepEqual(f.calls().filter(c => c.method === 'session/prompt').map(c => c.env.GEMINI_API_KEY), [KEY_A, KEY_A]);
  assert.ok(readFileSync(file, 'utf8') === journal, 'starting sessions must not rewrite device logins');
});

test('acp:gemini, acp:opencode, acp:qwen, and acp:custom-* inject isolated env/config/args without touching user OAuth', { timeout: 25_000 }, async t => {
  const f = fixture(t, { realAcp: true });
  // Seed user OAuth files & conflicting parent vars.
  mkdirSync(join(f.home, '.gemini'), { recursive: true });
  writeFileSync(join(f.home, '.gemini', 'oauth_creds.json'), JSON.stringify({ refresh_token: 'user-gemini-oauth' }));
  mkdirSync(join(f.home, '.qwen'), { recursive: true });
  writeFileSync(join(f.home, '.qwen', 'settings.json'), JSON.stringify({ security: { auth: { selectedType: 'qwen-oauth' } } }));
  process.env.GOOGLE_API_KEY = 'stale-google-key';
  process.env.GOOGLE_GENAI_USE_VERTEXAI = '1';

  const customRow = await f.hub.addCustomAgent({
    label: 'My Custom ACP',
    command: process.execPath,
    args: [f.script, f.records, 'custom', 'acp'],
  });

  await f.run({
    op: 'channel-save',
    name: 'Multi Relay',
    endpoints: {
      gemini: 'https://gemini.relay.example.com/v1beta',
      openai: 'https://openai.relay.example.com/v1',
      anthropic: 'https://anthropic.relay.example.com',
    },
    models: ['model-primary', 'model-fast'],
    modelSlots: { default: 'model-primary' },
    extraEnv: { MY_CUSTOM_FLAG: 'yes' },
    key: KEY_A,
  });

  // 1. acp:gemini
  await f.run({ op: 'channel-use', channelId: 'multi-relay', backend: 'acp:gemini', on: true });
  const kGemini = await f.hub.start({ backendId: 'acp:gemini', target: { kind: 'create', cwd: f.root } });
  const geminiCall = f.calls().filter(c => c.tag === 'gemini' && c.method === 'session/new').at(-1);
  assert.equal(geminiCall.env.GEMINI_API_KEY, KEY_A);
  assert.equal(geminiCall.env.GOOGLE_GEMINI_BASE_URL, 'https://gemini.relay.example.com/v1beta');
  assert.equal(geminiCall.env.GEMINI_MODEL, 'model-primary');
  assert.equal(Object.hasOwn(geminiCall.env, 'GOOGLE_API_KEY'), false, 'conflicting GOOGLE_API_KEY must be unset');
  assert.equal(Object.hasOwn(geminiCall.env, 'GOOGLE_GENAI_USE_VERTEXAI'), false, 'conflicting VERTEXAI must be unset');
  assert.ok(geminiCall.env.GEMINI_CLI_HOME.includes('channel-homes'));
  const geminiSettings = JSON.parse(readFileSync(join(geminiCall.env.GEMINI_CLI_HOME, '.gemini', 'settings.json'), 'utf8'));
  assert.deepEqual(geminiSettings, { security: { auth: { selectedType: 'gemini-api-key' } } });
  assert.deepEqual(JSON.parse(readFileSync(join(f.home, '.gemini', 'oauth_creds.json'), 'utf8')), { refresh_token: 'user-gemini-oauth' });
  await f.hub.close(kGemini);

  // 2. acp:opencode
  await f.run({ op: 'channel-use', channelId: 'multi-relay', backend: 'acp:opencode', on: true });
  const kOpenCode = await f.hub.start({ backendId: 'acp:opencode', target: { kind: 'create', cwd: f.root } });
  const ocCall = f.calls().filter(c => c.tag === 'opencode' && c.method === 'session/new').at(-1);
  assert.equal(ocCall.env.DSH_GO_OPENCODE_API_KEY, KEY_A);
  assert.ok(ocCall.env.OPENCODE_CONFIG.endsWith('opencode.json'));
  const ocRaw = readFileSync(ocCall.env.OPENCODE_CONFIG, 'utf8');
  assert.doesNotMatch(ocRaw, /dsh-test-key/, 'opencode.json must not contain plaintext API key');
  const ocCfg = JSON.parse(ocRaw);
  assert.equal(ocCfg.provider['dsh-go-multi-relay'].options.apiKey, '{env:DSH_GO_OPENCODE_API_KEY}');
  assert.equal(ocCfg.model, 'dsh-go-multi-relay/model-primary');
  await f.hub.close(kOpenCode);

  // 3. acp:qwen
  await f.run({ op: 'channel-use', channelId: 'multi-relay', backend: 'acp:qwen', on: true });
  const kQwen = await f.hub.start({ backendId: 'acp:qwen', target: { kind: 'create', cwd: f.root } });
  const qwenCall = f.calls().filter(c => c.tag === 'qwen' && c.method === 'session/new').at(-1);
  assert.equal(qwenCall.env.OPENAI_BASE_URL, 'https://openai.relay.example.com/v1');
  assert.equal(qwenCall.env.OPENAI_API_KEY, KEY_A);
  assert.equal(qwenCall.env.OPENAI_MODEL, 'model-primary');
  assert.deepEqual(qwenCall.argv, ['--experimental-acp', '--auth-type', 'openai', '--model', 'model-primary']);
  assert.deepEqual(JSON.parse(readFileSync(join(f.home, '.qwen', 'settings.json'), 'utf8')), { security: { auth: { selectedType: 'qwen-oauth' } } });
  await f.hub.close(kQwen);

  // Unbind qwen -> args revert to baseline without --auth-type.
  await f.run({ op: 'channel-use', channelId: null, backend: 'acp:qwen' });
  const kQwen2 = await f.hub.start({ backendId: 'acp:qwen', target: { kind: 'create', cwd: f.root } });
  const qwenAfter = f.calls().filter(c => c.tag === 'qwen' && c.method === 'session/new').at(-1);
  assert.deepEqual(qwenAfter.argv, ['--experimental-acp']);
  assert.equal(qwenAfter.env.OPENAI_API_KEY, undefined);
  await f.hub.close(kQwen2);

  // 4. acp:custom-*
  await f.run({ op: 'channel-use', channelId: 'multi-relay', backend: customRow.id, on: true });
  const kCustom = await f.hub.start({ backendId: customRow.id, target: { kind: 'create', cwd: f.root } });
  const customCall = f.calls().filter(c => c.tag === 'custom' && c.method === 'session/new').at(-1);
  assert.equal(customCall.env.OPENAI_BASE_URL, 'https://openai.relay.example.com/v1');
  assert.equal(customCall.env.OPENAI_API_KEY, KEY_A);
  assert.equal(customCall.env.ANTHROPIC_BASE_URL, 'https://anthropic.relay.example.com');
  assert.equal(customCall.env.ANTHROPIC_AUTH_TOKEN, KEY_A);
  assert.equal(customCall.env.GEMINI_API_KEY, KEY_A);
  assert.equal(customCall.env.GOOGLE_GEMINI_BASE_URL, 'https://gemini.relay.example.com/v1beta');
  assert.equal(customCall.env.MY_CUSTOM_FLAG, 'yes');
  await f.hub.close(kCustom);
});

test('Claude 6-slot model mapping, custom headers, stale row/token cleanup, dataRoot isolation, and gateway port/token refresh', async t => {
  const f = fixture(t);

  // 1. Direct Claude 6-slot model mapping + custom headers + extraEnv.
  await f.run({
    op: 'channel-save',
    name: 'Claude Slots',
    endpoints: { anthropic: 'https://claude.relay.example.com' },
    models: ['m-def', 'm-opus'],
    modelSlots: { default: 'm-def', opus: 'm-opus', sonnet: 'm-sonnet', haiku: 'm-haiku', fast: 'm-fast', subagent: 'm-sub' },
    headers: { 'X-Org': 'acme', 'X-Trace': '1' },
    extraEnv: { CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1', DSH_GO_CODEX_MODEL_WINDOWS: '{"m-def":500000}' },
    note: 'primary relay',
    key: KEY_A,
  });
  await f.run({ op: 'channel-use', channelId: 'claude-slots', backend: 'claude', on: true });
  const rowA = f.native('claude').channels[0];
  assert.equal(rowA.env.ANTHROPIC_MODEL, 'm-def');
  assert.equal(rowA.env.ANTHROPIC_DEFAULT_OPUS_MODEL, 'm-opus');
  assert.equal(rowA.env.ANTHROPIC_DEFAULT_SONNET_MODEL, 'm-sonnet');
  assert.equal(rowA.env.ANTHROPIC_DEFAULT_HAIKU_MODEL, 'm-haiku');
  assert.equal(rowA.env.ANTHROPIC_DEFAULT_FABLE_MODEL, 'm-fast');
  assert.equal(rowA.env.CLAUDE_CODE_SUBAGENT_MODEL, 'm-sub');
  assert.equal(rowA.env.ANTHROPIC_CUSTOM_HEADERS, 'X-Org: acme\nX-Trace: 1');
  assert.equal(rowA.env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC, '1');
  assert.equal(rowA.env.DSH_GO_CODEX_MODEL_WINDOWS, undefined);
  const tokenRefA = rowA.tokenRef;

  // 2. Switching to channel B removes A's stale row and orphan tokenRef from claude/channels.json.
  await f.run({
    op: 'channel-save',
    name: 'LAN Gateway',
    endpoints: { openai: 'http://192.168.1.50:11434/v1' },
    models: ['qwen3-coder'],
    transport: 'gateway',
    fallbackIds: ['claude-slots'],
    key: KEY_B,
  });
  await f.run({ op: 'channel-use', channelId: 'lan-gateway', backend: 'claude', on: true });
  const claudeRows = f.native('claude');
  assert.equal(claudeRows.channels.length, 1, 'stale previous channel row must be cleaned');
  assert.equal(claudeRows.active, 'lan-gateway');
  assert.equal(claudeRows.channels[0].baseUrl, 'http://127.0.0.1:43210/gw/claude');
  assert.equal(f.token(claudeRows.channels[0].tokenRef), 'gwloopbacktoken0123456789abcdef');
  assert.equal(f.token(tokenRefA), undefined, 'orphan backend tokenRef for previous channel must be erased');

  // Gateway route resolves primary + fallback with REAL upstream API keys.
  const route = f.gw.resolveRoute('claude');
  assert.equal(route.backendId, 'claude');
  assert.equal(route.token, KEY_B);
  assert.equal(route.fallbacks.length, 1);
  assert.equal(route.fallbacks[0].channel.id, 'claude-slots');
  assert.equal(route.fallbacks[0].token, KEY_A);

  // Public HTTP is still rejected even in gateway mode.
  const badUrl = await f.run({
    op: 'channel-save',
    name: 'Public HTTP',
    endpoints: { openai: 'http://relay.example.com/v1' },
    transport: 'gateway',
    key: KEY_A,
  });
  assert.equal(badUrl.error.code, 'api-key-url-invalid');

  // 3. Simulated host restart with a NEW gateway port and loopback token refreshes claude/channels.json before open().
  const gw2 = createMockGatewayModule({ port: 54321, token: 'newloopbacktoken9876543210fedcba' });
  const hub2 = f.makeHub(f.dataRoot, gw2);
  await hub2.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });
  const refreshed = f.native('claude').channels[0];
  assert.equal(refreshed.baseUrl, 'http://127.0.0.1:54321/gw/claude');
  assert.equal(f.token(refreshed.tokenRef), 'newloopbacktoken9876543210fedcba');

  // 4. Two hubs with different dataRoots sharing DSH_HOME/.credentials.yaml do not collide.
  const otherRoot = join(f.root, 'other-agents');
  const otherHub = f.makeHub(otherRoot);
  await f.run({ op: 'channel-save', name: 'Claude Slots', endpoints: { anthropic: 'https://other.example.com' }, key: KEY_B }, otherHub);
  await f.run({ op: 'channel-remove', channelId: 'claude-slots' }, otherHub);
  // Original hub's 'claude-slots' still has its key intact!
  const originalList = (await f.run({ op: 'channels' })).result.channels;
  assert.equal(originalList.find(c => c.id === 'claude-slots').keyTail, KEY_A.slice(-4));
});

test('hot-switch vs restartRequired vs restartLive, channel-use(null), channel-models(channelId), channel-test, and gateway-status', async t => {
  const f = fixture(t);

  // Gateway status before starting.
  assert.deepEqual((await f.run({ op: 'gateway-status' })).result, { running: false, host: '127.0.0.1', port: 0, routes: [] });

  await f.run({ op: 'channel-save', name: 'GW One', endpoints: { anthropic: 'https://one.example.com' }, models: ['m1'], transport: 'gateway', key: KEY_A });
  await f.run({ op: 'channel-save', name: 'GW Two', endpoints: { openai: 'https://two.example.com/v1' }, models: ['m2'], transport: 'gateway', key: KEY_B });

  // Bind GW One -> gateway starts.
  await f.run({ op: 'channel-use', channelId: 'gw-one', backend: 'claude', on: true });
  assert.equal((await f.run({ op: 'gateway-status' })).result.running, true);
  assert.equal((await f.run({ op: 'gateway-status' })).result.port, 43210);

  // Open a live Claude session via Gateway.
  const liveKey = await f.hub.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });
  assert.equal(f.hub.liveSessions().length, 1);

  // Switch Gateway A -> Gateway B while live: TRUE hot switch!
  const hot = await f.run({ op: 'channel-use', channelId: 'gw-two', backend: 'claude', on: true });
  assert.equal(hot.ok, true);
  assert.equal(hot.result.hotSwitched, true);
  assert.equal(hot.result.restartRequired, false);
  assert.equal(hot.result.closedLive, 0);
  assert.equal(f.hub.liveSessions().length, 1, 'live session survives hot switch');
  assert.ok(f.gw.routeChanges.includes('claude'));

  // Switch Gateway -> Official OAuth (channelId: null) without restartLive -> restartRequired: true.
  const toOAuth = await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: false });
  assert.equal(toOAuth.ok, true);
  assert.equal(toOAuth.result.hotSwitched, false);
  assert.equal(toOAuth.result.restartRequired, true);
  assert.equal(toOAuth.result.closedLive, 0);
  assert.equal(f.hub.liveSessions().length, 1);

  // Switch again with restartLive: true -> closes live session!
  const restarted = await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: true });
  assert.equal(restarted.ok, true);
  assert.equal(restarted.result.closedLive, 1);
  assert.equal(restarted.result.restartRequired, false);
  assert.equal(restarted.result.targets.find(row => row.backend === 'claude').liveCount, 0);
  assert.equal(f.hub.liveSessions().length, 0);

  // channel-test invokes probeChannel for both saved channelId and unsaved fields without leaking key.
  const testSaved = await f.run({ op: 'channel-test', channelId: 'gw-one', probe: 'auto' });
  assert.equal(testSaved.ok, true);
  assert.equal(testSaved.result.ok, true);
  assert.equal(testSaved.result.latencyMs, 25);
  assert.equal(f.gw.probeCalls.at(-1).apiKey, KEY_A);
  assert.equal(f.gw.probeCalls.at(-1).baseUrl, 'https://one.example.com');

  const testUnsaved = await f.run({
    op: 'channel-test',
    protocol: 'openai',
    baseUrl: 'https://custom.example.com/v1',
    key: KEY_B,
    model: 'gpt-5',
    authHeader: 'x-api-key',
    headers: { 'X-App': 'dsh' },
    probe: 'chat',
  });
  assert.equal(testUnsaved.ok, true);
  assert.equal(f.gw.probeCalls.at(-1).method, undefined);
  assert.equal(f.gw.probeCalls.at(-1).probe, 'chat');
  assert.equal(f.gw.probeCalls.at(-1).authHeader, 'x-api-key');
  assert.deepEqual(f.gw.probeCalls.at(-1).headers, { 'X-App': 'dsh' });

  // channel-models with ONLY channelId (omitting endpoints & key) sends saved authHeader and custom headers.
  const seenHeaders = [];
  const server = createServer((req, res) => {
    seenHeaders.push(req.headers);
    res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ data: [{ id: 'custom-m1' }] }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;
  await f.run({
    op: 'channel-save',
    name: 'Headered',
    endpoints: { openai: `${base}/v1` },
    authHeader: 'x-api-key',
    headers: { 'X-Custom-Header': 'hello' },
    key: KEY_A,
  });
  const modelsRes = await f.run({ op: 'channel-models', channelId: 'headered' });
  assert.deepEqual(modelsRes.result, { models: ['custom-m1'] });
  assert.equal(seenHeaders[0]['x-api-key'], KEY_A);
  assert.equal(seenHeaders[0]['x-custom-header'], 'hello');
  // P2-7: passing empty endpoints `{}` with channelId falls back to saved channel endpoints.
  const emptyEpRes = await f.run({ op: 'channel-models', channelId: 'headered', endpoints: {} });
  assert.deepEqual(emptyEpRes.result, { models: ['custom-m1'] });
  assert.equal(liveKey, 'claude/claude-1');
});

test('P1-1 regression: after hub restart, list({refresh:true}) never leaks real upstream key or rewrites opencode.json to direct, and sessions() syncs gateway', { timeout: 25_000 }, async t => {
  const f = fixture(t, { realAcp: true });
  // Bind an Anthropic-only gateway channel to agy, gemini, opencode, and qwen.
  await f.run({
    op: 'channel-save',
    name: 'Anthropic GW',
    endpoints: { anthropic: 'https://anthropic.upstream.example.com' },
    models: ['claude-sonnet-4-5'],
    transport: 'gateway',
    key: KEY_A,
  });
  for (const backend of ['acp:agy', 'acp:gemini', 'acp:opencode', 'acp:qwen']) {
    assert.equal((await f.run({ op: 'channel-use', channelId: 'anthropic-gw', backend, on: true })).ok, true, backend);
  }
  const opencodeFile = join(f.dataRoot, 'channel-homes', 'opencode', 'opencode.json');
  const opencodeBefore = JSON.parse(readFileSync(opencodeFile, 'utf8'));
  assert.equal(opencodeBefore.provider['dsh-go-anthropic-gw'].npm, '@ai-sdk/openai-compatible');
  assert.equal(opencodeBefore.provider['dsh-go-anthropic-gw'].options.baseURL, 'http://127.0.0.1:43210/gw/opencode/v1');

  // Restart with a fresh hub whose gateway has NOT started yet.
  const gw2 = createMockGatewayModule({ port: 55111, token: 'freshgwtoken11223344556677889900' });
  const hub2 = f.makeHub(f.dataRoot, gw2);
  const callsBefore = f.calls().length;

  await hub2.list({ refresh: true });
  const detectCalls = f.calls().slice(callsBefore);
  assert.ok(detectCalls.length >= 4, 'all ACP backends ran version detection');
  for (const call of detectCalls) {
    assert.doesNotMatch(JSON.stringify(call.env), /dsh-test-key/, `${call.tag} detect must never leak real upstream key`);
    assert.doesNotMatch(JSON.stringify(call.env), /gwloopbacktoken/, `${call.tag} detect must not inject dead loopback token`);
    assert.equal(call.env.OPENAI_BASE_URL, undefined, `${call.tag} detect must not fall back to direct OpenAI URL`);
    assert.equal(call.env.OPENCODE_CONFIG, undefined, `${call.tag} detect must not inject direct OpenCode config`);
  }
  // opencode.json must remain gateway config, never overwritten with @ai-sdk/anthropic.
  const opencodeAfterList = JSON.parse(readFileSync(opencodeFile, 'utf8'));
  assert.equal(opencodeAfterList.provider['dsh-go-anthropic-gw'].npm, '@ai-sdk/openai-compatible');
  assert.equal(hub2.gatewayStatus().running, false, 'list() alone does not start gateway');

  // Calling sessions() on an ACP backend with a gateway channel starts and syncs the gateway before catalog spawn.
  await hub2.sessions('acp:opencode');
  assert.equal(hub2.gatewayStatus().running, true);
  assert.equal(hub2.gatewayStatus().port, 55111);
  const opencodeSynced = JSON.parse(readFileSync(opencodeFile, 'utf8'));
  assert.equal(opencodeSynced.provider['dsh-go-anthropic-gw'].options.baseURL, 'http://127.0.0.1:55111/gw/opencode/v1');
});

test('P1-2 regression: acp:pi with both direct and gateway channels still starts gateway and refreshes models.json after restart', async t => {
  const f = fixture(t);
  await f.run({
    op: 'channel-save',
    name: 'AAA Direct',
    endpoints: { openai: 'https://direct.example.com/v1' },
    models: ['direct-m1'],
    key: KEY_A,
  });
  await f.run({
    op: 'channel-save',
    name: 'ZZZ Gateway',
    endpoints: { anthropic: 'https://gateway.example.com' },
    models: ['gw-m1'],
    transport: 'gateway',
    key: KEY_B,
  });
  assert.equal((await f.run({ op: 'channel-use', channelId: 'aaa-direct', backend: 'acp:pi', on: true })).ok, true);
  assert.equal((await f.run({ op: 'channel-use', channelId: 'zzz-gateway', backend: 'acp:pi', on: true })).ok, true);
  assert.match(f.piModels()['dsh-go-zzz-gateway'].baseUrl, /:43210\/gw\//);

  const saved = f.piModels();
  const model = { id: 'gw-m1', name: 'Reasoner', reasoning: true, input: ['text', 'image'],
    contextWindow: 256000, maxTokens: 16384, thinkingLevelMap: { high: 'high' } };
  saved['dsh-go-zzz-gateway'].models = [model];
  writeFileSync(join(f.piDir, 'models.json'), JSON.stringify({ providers: saved }));

  // Restart with new gateway port & token -> hub2.start('acp:pi') must start gateway and refresh zzz-gateway while keeping aaa-direct.
  const gw2 = createMockGatewayModule({ port: 56222, token: 'newpitoken00112233445566778899aa' });
  const hub2 = f.makeHub(f.dataRoot, gw2);
  await hub2.start({ backendId: 'acp:pi', target: { kind: 'create', cwd: f.root } });
  assert.equal(hub2.gatewayStatus().running, true);
  assert.equal(hub2.gatewayStatus().port, 56222);
  const models = f.piModels();
  assert.equal(models['dsh-go-aaa-direct'].baseUrl, 'https://direct.example.com/v1');
  assert.match(models['dsh-go-zzz-gateway'].baseUrl, /:56222\/gw\//);
  assert.equal(models['dsh-go-zzz-gateway'].apiKey, 'newpitoken00112233445566778899aa');
  assert.deepEqual(models['dsh-go-zzz-gateway'].models, [model]);
});

for (const transport of ['direct', 'gateway']) {
  test(`Pi channels reuse native metadata for the same protocol and upstream (${transport})`, async t => {
    const f = fixture(t);
    const url = 'https://step.example.com/v1';
    const model = { id: 'step-flash', reasoning: true, contextWindow: 128000, thinkingLevelMap: { medium: 'medium' } };
    const native = {
      elsewhere: { baseUrl: 'https://other.example.com/v1', api: 'openai-completions', models: [{ id: 'other', reasoning: true }] },
      responses: { baseUrl: url, api: 'openai-responses', models: [{ id: 'other', reasoning: true }] },
      step: {
        baseUrl: url + '/', api: 'openai-completions',
        models: [{ ...model, headers: { 'X-Private': 'local' }, baseUrl: 'https://ignored.example.com' }],
      },
    };
    writeFileSync(join(f.piDir, 'models.json'), JSON.stringify({ providers: native }));
    const draft = { op: 'channel-save', name: 'Custom', transport, endpoints: { openai: url }, models: [model.id, 'other'] };
    assert.equal((await f.run({ ...draft, key: 'test-channel' })).ok, true);
    assert.equal((await f.run({ op: 'channel-use', channelId: 'custom', backend: 'acp:pi', on: true })).ok, true);
    const saved = f.piModels();
    assert.deepEqual(saved['dsh-go-custom'].models, [model, { id: 'other' }]);
    assert.deepEqual(saved.step, native.step);

    // A per-channel edit stays in force when that route is saved again.
    saved['dsh-go-custom'].models[0].reasoning = false;
    writeFileSync(join(f.piDir, 'models.json'), JSON.stringify({ providers: saved }));
    assert.equal((await f.run({ ...draft, channelId: 'custom' })).ok, true);
    assert.deepEqual(f.piModels()['dsh-go-custom'].models[0], { ...model, reasoning: false });
  });
}

test('Pi channel edits retain the selected models’ capabilities only on the same upstream', async t => {
  const f = fixture(t);
  const draft = { op: 'channel-save', name: 'StepFun', transport: 'gateway',
    endpoints: { openai: 'https://step.example.com/v1' }, models: ['step-5', 'step-3.7-flash'] };
  assert.equal((await f.run({ ...draft, key: KEY_A })).ok, true);
  const channelId = 'stepfun';
  assert.equal((await f.run({ op: 'channel-use', channelId, backend: 'acp:pi', on: true })).ok, true);
  const saved = f.piModels();
  const model = { id: 'step-3.7-flash', reasoning: true, thinkingLevelMap: { medium: 'medium' } };
  const native = { models: [{ id: model.id, contextWindow: 128000 }] };
  saved.stepfun = native;
  saved['dsh-go-stepfun'].models[1] = { ...model, headers: { 'X-Old-Key': 'stale' } };
  writeFileSync(join(f.piDir, 'models.json'), JSON.stringify({ providers: saved }));
  const edit = { ...draft, channelId, models: [model.id, 'new-model'] };
  assert.equal((await f.run(edit)).ok, true);
  assert.deepEqual(f.piModels()['dsh-go-stepfun'].models, [model, { id: 'new-model' }]);
  assert.deepEqual(f.piModels().stepfun, native);

  assert.equal((await f.run({ ...edit, endpoints: { openai: 'https://other.example.com/v1' } })).ok, true);
  assert.deepEqual(f.piModels()['dsh-go-stepfun'].models, [{ id: model.id }, { id: 'new-model' }]);
});

test('P2-6 & P2-7 regressions: missing-key channel refuses activation cleanly, and Gemini root URL auto-appends /v1beta in channel-models', async t => {
  const f = fixture(t);
  await f.run({
    op: 'channel-save',
    name: 'Lost Key',
    endpoints: { anthropic: 'https://lost.example.com', openai: 'https://lost.example.com/v1' },
    models: ['m1'],
    key: KEY_A,
  });
  // Wipe all tokens in .credentials.yaml to simulate missing credential (hasKey: false).
  writeFileSync(join(process.env.DSH_HOME, '.credentials.yaml'), 'refs: {}\n');
  const listed = (await f.run({ op: 'channels' })).result.channels.find(c => c.id === 'lost-key');
  assert.equal(listed.hasKey, false);

  for (const backend of ['claude', 'acp:pi', 'acp:qwen']) {
    const res = await f.run({ op: 'channel-use', channelId: 'lost-key', backend, on: true });
    assert.equal(res.ok, false, `${backend} must reject missing-key activation`);
    assert.equal(res.error.code, 'missing-key', `${backend} error code`);
  }
  assert.equal(f.native('claude'), undefined, 'claude must not activate a keyless channel');
  assert.deepEqual(f.piModels(), {}, 'pi must not write a keyless provider');

  // Removing a keyless channel still succeeds cleanly.
  assert.equal((await f.run({ op: 'channel-remove', channelId: 'lost-key' })).ok, true);

  // P2-7: Gemini root URL without /v1beta resolves /v1beta/models?pageSize=1000 automatically.
  const seenUrls = [];
  const server = createServer((req, res) => {
    seenUrls.push(req.url);
    if (req.url === '/v1beta/models?pageSize=1000') {
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({
        models: [{ name: 'models/gemini-2.5-flash', supportedGenerationMethods: ['generateContent'] }],
      }));
      return;
    }
    res.writeHead(404).end('{}');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;
  const geminiModels = await f.run({ op: 'channel-models', endpoints: { gemini: base }, key: KEY_A });
  assert.deepEqual(geminiModels.result, { models: ['gemini-2.5-flash'] });
  assert.deepEqual(seenUrls, ['/v1beta/models?pageSize=1000']);
});

test('pinned gateway route stays alive during Gateway -> OAuth and Gateway -> Direct switches with restartLive:false and clears once live gateway sessions end', async t => {
  const f = fixture(t);

  await f.run({ op: 'channel-save', name: 'GW One', endpoints: { anthropic: 'https://gw-one.example.com' }, models: ['m-gw-1'], transport: 'gateway', key: KEY_A });
  await f.run({ op: 'channel-save', name: 'GW Two', endpoints: { openai: 'https://gw-two.example.com/v1' }, models: ['m-gw-2'], transport: 'gateway', key: KEY_B });
  await f.run({ op: 'channel-save', name: 'Direct Anth', endpoints: { anthropic: 'https://direct.example.com' }, models: ['m-direct'], transport: 'direct', key: KEY_B });

  // 1) Gateway -> OAuth (restartLive: false): running gateway session keeps its pinned route until closed.
  assert.equal((await f.run({ op: 'channel-use', channelId: 'gw-one', backend: 'claude', on: true })).ok, true);
  const k1 = await f.hub.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });
  assert.equal(f.gw.resolveRoute('claude')?.channel.id, 'gw-one');

  const toOAuth = await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: false });
  assert.equal(toOAuth.ok, true);
  assert.equal(toOAuth.result.restartRequired, true);
  assert.equal(toOAuth.result.closedLive, 0);
  const pinnedOAuth = f.gw.resolveRoute('claude');
  assert.equal(pinnedOAuth?.channel.id, 'gw-one', 'live gateway session must keep pinned route after switching to OAuth');
  assert.equal(pinnedOAuth?.token, KEY_A);

  await f.hub.close(k1);
  assert.equal(f.gw.resolveRoute('claude'), null, 'pinned route must clear when last live gateway session closes');

  // 2) Gateway -> Direct (restartLive: false): old gateway session keeps pinned gateway route and is never misrouted to direct channel.
  assert.equal((await f.run({ op: 'channel-use', channelId: 'gw-one', backend: 'claude', on: true })).ok, true);
  const k2 = await f.hub.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });

  const toDirect = await f.run({ op: 'channel-use', channelId: 'direct-anth', backend: 'claude', on: true, restartLive: false });
  assert.equal(toDirect.ok, true);
  assert.equal(toDirect.result.restartRequired, true);
  assert.equal(toDirect.result.closedLive, 0);
  const pinnedDirect = f.gw.resolveRoute('claude');
  assert.equal(pinnedDirect?.channel.id, 'gw-one', 'old gateway session must stay on pinned gateway channel instead of misrouting to direct channel');
  assert.equal(pinnedDirect?.token, KEY_A);

  // Opening a new direct session while old gateway session is still live keeps pinned route until the gateway session closes.
  const k3 = await f.hub.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });
  assert.equal(f.gw.resolveRoute('claude')?.channel.id, 'gw-one');
  await f.hub.close(k2);
  assert.equal(f.gw.resolveRoute('claude'), null, 'pinned route clears as soon as the live gateway session closes even if a direct session remains');
  await f.hub.close(k3);

  // 3) Pinned route clears when switching to a new gateway channel, removing the pinned channel, or restarting live sessions.
  assert.equal((await f.run({ op: 'channel-use', channelId: 'gw-one', backend: 'claude', on: true })).ok, true);
  const k4 = await f.hub.start({ backendId: 'claude', target: { kind: 'create', cwd: f.root } });
  await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: false });
  assert.equal(f.gw.resolveRoute('claude')?.channel.id, 'gw-one');

  // Switching to a new gateway channel replaces the pinned route cleanly.
  const hotToGw2 = await f.run({ op: 'channel-use', channelId: 'gw-two', backend: 'claude', on: true, restartLive: false });
  assert.equal(hotToGw2.result.hotSwitched, true);
  assert.equal(f.gw.resolveRoute('claude')?.channel.id, 'gw-two');

  // Removing a pinned channel immediately revokes its pinned route.
  await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: false });
  assert.equal(f.gw.resolveRoute('claude')?.channel.id, 'gw-two');
  await f.run({ op: 'channel-remove', channelId: 'gw-two' });
  assert.equal(f.gw.resolveRoute('claude'), null, 'removing pinned channel must immediately clear pinned route');

  // Switching with restartLive:true closes live sessions and leaves no pinned route.
  await f.run({ op: 'channel-use', channelId: 'gw-one', backend: 'claude', on: true });
  const restarted = await f.run({ op: 'channel-use', channelId: null, backend: 'claude', restartLive: true });
  assert.equal(restarted.result.closedLive, 1);
  assert.equal(f.gw.resolveRoute('claude'), null);
  assert.equal(k4, 'claude/claude-4');
});

for (const transport of ['direct', 'gateway']) {
  test(`#4495 Codex ${transport} keeps a valid pick only while the route and default stay the same`, async t => {
    const f = fixture(t);
    const route = {
      name: 'One', models: ['first', 'second'], endpoints: { responses: 'https://one.invalid/v1' }, transport,
    };
    await f.hub.saveChannel({ ...route, key: KEY_A });
    await f.hub.useChannel('one', 'codex', true);
    const dir = join(f.dataRoot, 'backends', 'codex');
    const prefs = vendor.fileCodexPrefs(dir);
    prefs.write({ model: 'second', effort: 'high' });
    await f.hub.useChannel('one', 'codex', true);
    assert.equal(prefs.read().model, 'second', 'reapplying the active channel');
    await f.hub.useApiKey('codex', vendor.fileCodexChannels(dir).read().active);
    assert.equal(prefs.read().model, 'second', 'reselecting the active profile');
    const edit = { ...route, channelId: 'one', models: ['first', 'second', 'added'] };
    await f.hub.saveChannel(edit);
    assert.equal(prefs.read().model, 'second', 'adding another model');
    assert.equal(prefs.read().effort, 'high');
    await f.hub.saveChannel({ ...edit, modelSlots: { default: 'added' } });
    assert.equal(prefs.read().model, 'added', 'explicitly changing the default');
    prefs.write({ model: 'second' });
    await f.hub.saveChannel({ ...edit, modelSlots: { default: 'added' }, models: ['first', 'added'] });
    assert.equal(prefs.read().model, 'added', 'removing the current selection');
    await f.hub.saveChannel({ ...route, name: 'Other', models: ['third', 'added'], key: KEY_B });
    await f.hub.useChannel('other', 'codex', true);
    assert.equal(prefs.read().model, 'third', 'a different channel with a shared model');
  });

  test(`#4495 Codex ${transport} distinguishes pruning the first model from choosing a new default`, async t => {
    const f = fixture(t);
    const route = { name: 'One', endpoints: { responses: 'https://one.invalid/v1' }, transport };
    await f.hub.saveChannel({ ...route, models: ['retired', 'fallback', '42', 'chosen', 'spare'], key: KEY_A });
    await f.hub.useChannel('one', 'codex', true);
    const dir = join(f.dataRoot, 'backends', 'codex');
    const prefs = vendor.fileCodexPrefs(dir);
    assert.equal(prefs.read().model, 'retired', 'a numeric ID is not first in the channel list');
    prefs.write({ model: 'chosen' });
    const edit = { ...route, channelId: 'one' };
    await f.hub.saveChannel({ ...edit, models: ['fallback', '42', 'chosen', 'spare'] });
    assert.equal(prefs.read().model, 'chosen', 'only the first model disappeared');
    await f.hub.saveChannel({ ...edit, models: ['42', 'fallback', 'chosen', 'spare'] });
    assert.equal(prefs.read().model, '42', 'selecting a different first chip');
    prefs.write({ model: 'chosen' });
    await f.hub.saveChannel({ ...edit, models: ['fallback', 'chosen', 'spare'], modelSlots: { default: 'fallback' } });
    assert.equal(prefs.read().model, 'fallback', 'an explicit default wins even during removal');
    prefs.write({ model: 'chosen' });
    await f.hub.saveChannel({ ...edit, models: ['spare', 'chosen'] });
    assert.equal(prefs.read().model, 'spare', 'changing the first chip while removing the old default');
    await f.hub.saveChannel({ ...edit, models: ['chosen'] });
    assert.equal(prefs.read().model, 'chosen', 'the current selection was also removed');
  });

  test(`Codex ${transport} honors the default model over numeric IDs in the channel map`, async t => {
    const f = fixture(t);
    await f.hub.saveChannel({
      name: 'one', models: ['other', '42', 'preferred'], modelSlots: { default: 'preferred' },
      endpoints: { responses: 'https://one.invalid/v1' }, transport, key: KEY_A,
    });
    await f.hub.useChannel('one', 'codex', true);
    const prefs = vendor.fileCodexPrefs(join(f.dataRoot, 'backends', 'codex'));
    assert.equal(prefs.read().model, 'preferred');
    const store = vendor.fileCodexChannels(join(f.dataRoot, 'backends', 'codex'));
    const channel = store.read();
    await f.hub.useApiKey('codex', null);
    await f.hub.useApiKey('codex', channel.active);
    assert.equal(prefs.read().model, 'preferred', 'reselecting a saved route must not use integer key order');
    await f.hub.useApiKey('codex', null);
    store.save({ ...channel.channels.find(row => row.id === channel.active), models: { replacement: 'replacement' } });
    await f.hub.useApiKey('codex', channel.active);
    assert.equal(prefs.read().model, 'replacement', 'a removed default must not be reactivated');
  });
}

test('#4495 a saved Codex menu cannot resurrect removed models from a live direct session', async t => {
  const f = fixture(t, {
    async onOpen(session, host, options) {
      const store = vendor.fileCodexChannels(host.dataDir).read();
      const profile = store.channels.find(c => c.id === store.active);
      const models = Object.values(profile.models);
      await options.modelCatalog({ baseUrl: profile.baseUrl, models, home: process.env.CODEX_HOME });
      session.capabilities.models = { list: async () => [], current: () => ({ model: models[0] }) };
    },
  });
  t.mock.method(globalThis, 'fetch', async () => Response.json({ data: [] }));
  const route = { name: 'One', endpoints: { responses: 'https://one.invalid/v1' } };
  const start = () => f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  const menu = async () => (await f.hub.modelMenu('codex')).models?.options.map(row => row.id) ?? [];
  await f.hub.saveChannel({ ...route, key: KEY_A, models: ['old'] });
  await f.hub.useChannel('one', 'codex', true);
  const old = await start();
  await f.hub.capabilities(old);
  assert.deepEqual(await menu(), ['old']);
  await f.hub.saveChannel({ ...route, channelId: 'one', models: ['next'] });
  assert.deepEqual(await menu(), []);
  await f.hub.capabilities(await start());
  assert.deepEqual((await f.hub.capabilities(old)).models.options.map(row => row.id), ['old']);
  assert.deepEqual(await menu(), ['next']);
});

test('refreshing an active Codex gateway keeps the model chosen after the initial channel switch', async t => {
  const f = fixture(t);
  const create = async (name, models) => {
    const saved = await f.run({
      op: 'channel-save', name, models, endpoints: { responses: 'https://relay.example.com/v1' },
      key: KEY_A, transport: 'gateway',
    });
    assert.equal(saved.ok, true);
    await f.hub.useChannel(saved.result.channel.id, 'codex', true);
  };
  await create('Gateway A', ['first', 'second']);
  const prefs = vendor.fileCodexPrefs(join(f.dataRoot, 'backends', 'codex'));
  assert.equal(prefs.read().model, 'first');
  prefs.write({ model: 'second', effort: 'high' });
  await f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  assert.equal(prefs.read().model, 'second');
  assert.equal(prefs.read().effort, 'high');
  await f.hub.saveChannel({
    channelId: 'gateway-a', name: 'Gateway A', note: 'new note', models: ['first', 'second'],
    endpoints: { responses: 'https://relay.example.com/v1' }, transport: 'gateway',
  });
  assert.equal(prefs.read().model, 'second', 'editing a note keeps the selection');
  await create('Gateway B', ['third']);
  assert.equal(prefs.read().model, 'third');
});

test('Codex menu follows the live gateway channel while native and user catalogs remain available', async t => {
  const builtin = { id: 'builtin', label: 'Bundled' };
  const first = { id: 'first', label: 'First', description: 'provider model' };
  const probe = t.mock.fn(async () => Response.json({ data: [] }));
  const f = fixture(t, {
    gatewayOpts: { fetchCodexModels: probe },
    async onOpen(session, host, options) {
      const store = vendor.fileCodexChannels(host.dataDir).read();
      const profile = store.channels.find(c => c.id === store.active);
      if (profile) await options.modelCatalog({
        baseUrl: profile.baseUrl, models: Object.values(profile.models ?? {}), home: process.env.CODEX_HOME,
      });
      session.capabilities.models = { list: async () => [builtin, first], current: () => ({ model: 'first' }) };
    },
  });
  const fetch = t.mock.method(globalThis, 'fetch', async () => Response.json({ data: [] }));
  const start = () => f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  const menu = async key => (await f.hub.capabilities(key)).models.options;
  const native = await start();
  assert.deepEqual(await menu(native), [builtin, first]);
  await f.hub.close(native);
  for (const [name, models] of [['Empty', []], ['One', ['first', 'second']], ['Two', ['third']]]) {
    await f.hub.saveChannel({ name, models, endpoints: { responses: 'https://relay.example.com/v1' }, key: KEY_A, transport: 'gateway' });
  }
  await f.hub.useChannel('empty', 'codex', true);
  const empty = await start();
  assert.deepEqual(await menu(empty), [builtin, first]);
  const fromEmpty = await f.hub.useChannel('one', 'codex', true);
  assert.equal(fromEmpty.catalogRestartRequired, true);
  assert.deepEqual(await menu(empty), [first, { id: 'second', label: 'second' }]);
  assert.equal(probe.mock.callCount(), 0);
  await f.hub.close(empty);
  const key = await start();
  assert.deepEqual(await menu(key), [first, { id: 'second', label: 'second' }]);
  // Even if A gave no model limits, B might. Don't promise a catalog
  // reload and don't make a network request just to switch the gateway.
  const change = await f.hub.useChannel('two', 'codex', true);
  assert.equal(change.catalogRestartRequired, true);
  assert.equal(change.restartRequired, true);
  assert.equal(change.hotSwitched, false);
  assert.deepEqual(await menu(key), [{ id: 'third', label: 'third' }]);
  await f.hub.saveChannel({
    channelId: 'two', name: 'Two', endpoints: { responses: 'https://relay.example.com/v1' },
    models: ['fourth'], transport: 'gateway',
  });
  assert.deepEqual(await menu(key), [{ id: 'fourth', label: 'fourth' }]);
  assert.equal(probe.mock.callCount(), 1);
  assert.equal(fetch.mock.callCount(), 0);
  writeFileSync(join(f.codexHome, 'config.toml'), 'model_catalog_json = "/fixture/user-catalog.json"\n');
  assert.deepEqual(await menu(await start()), [builtin, first]);
  assert.equal(probe.mock.callCount(), 1);
  assert.equal(fetch.mock.callCount(), 0);
});

test('switching gateways while Codex is opening includes the in-flight launch in the restart notice', async t => {
  const entered = Promise.withResolvers(), finish = Promise.withResolvers();
  const f = fixture(t, {
    gatewayOpts: { fetchCodexModels: async () => {
      entered.resolve();
      await finish.promise;
      return Response.json({ data: [] });
    } },
    async onOpen(session, host, options) {
      const store = vendor.fileCodexChannels(host.dataDir).read();
      const profile = store.channels.find(c => c.id === store.active);
      await options.modelCatalog({
        baseUrl: profile.baseUrl, models: Object.values(profile.models), home: process.env.CODEX_HOME,
      });
      session.capabilities.models = { list: async () => [], current: () => ({ model: 'one-model' }) };
    },
  });
  for (const name of ['one', 'two']) {
    await f.hub.saveChannel({
      name, models: [name + '-model'], endpoints: { responses: 'https://' + name + '.invalid/v1' },
      key: KEY_A, transport: 'gateway',
    });
  }
  await f.hub.useChannel('one', 'codex', true);
  const opening = f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  await entered.promise;
  const switchRoute = f.hub.useChannel('two', 'codex', true);
  finish.resolve();
  const [key, result] = await Promise.all([opening, switchRoute]);
  assert.equal(result.catalogRestartRequired, true);
  assert.equal(result.closedLive, 0);
  assert.equal(f.gw.resolveRoute('codex').channel.id, 'two');
  assert.deepEqual((await f.hub.capabilities(key)).models.options.map(m => m.id), ['two-model']);
});

async function codexCatalogFixture(t, limits, { beforeProfile, beforeProbe } = {}) {
  const models = ['shared-id'], opened = [];
  const probe = t.mock.fn(async () => Response.json({ data: [{ id: models[0], max_input_tokens: limits.shift() }] }));
  const f = fixture(t, {
    gatewayOpts: { fetchCodexModels: probe },
    async onOpen(session, host, options) {
      await beforeProfile?.();
      const store = vendor.fileCodexChannels(host.dataDir).read();
      const profile = store.channels.find(c => c.id === store.active);
      session.capabilities.models = { list: async () => [], current: () => ({ model: models[0] }) };
      await beforeProbe?.();
      const bundled = { models: [{ slug: 'built-in', supported_in_api: true, model_messages: {} }] };
      const file = await options.modelCatalog({
        baseUrl: profile.baseUrl, models: Object.values(profile.models), home: process.env.CODEX_HOME,
        windows: profile.env?.DSH_GO_CODEX_MODEL_WINDOWS,
        command: { file: process.execPath, args: ['-e', 'console.log(JSON.stringify(' + JSON.stringify(bundled) + '))'] },
      });
      opened.push(JSON.parse(readFileSync(file)).models.at(-1).context_window);
    },
  });
  const start = () => f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  const save = (name, edit) => f.hub.saveChannel({
    name, models, endpoints: { responses: 'https://' + name + '.invalid/v1' }, transport: 'gateway',
    ...(edit ? { channelId: name, extraEnv: edit } : { key: KEY_A }),
  });
  await save('one');
  await save('two');
  return { f, start, save, probe, opened };
}

test('switching a live generated Codex catalog offers to reopen without claiming a hot reload', async t => {
  const { f, start, probe, opened } = await codexCatalogFixture(t, [128000, 1000000]);
  await f.hub.useChannel('one', 'codex', true);
  const first = await start();
  const change = await f.hub.useChannel('two', 'codex', true);
  assert.equal(change.hotSwitched, false);
  assert.equal(change.restartRequired, true);
  assert.equal(change.catalogRestartRequired, true);
  assert.equal(change.closedLive, 0);
  assert.equal(probe.mock.callCount(), 1);
  await f.hub.close(first);
  await start();
  assert.deepEqual(opened, [128000, 1000000]);
  const back = await f.hub.useChannel('one', 'codex', true, { restartLive: true });
  assert.equal(back.closedLive, 1);
  assert.equal(back.catalogRestartRequired, undefined);
  assert.equal(probe.mock.callCount(), 2);
});

test('returning to the same Codex channel recognizes a cleared window override', async t => {
  const { f, start, save, probe, opened } = await codexCatalogFixture(t, [1000000]);
  await save('one', { DSH_GO_CODEX_MODEL_WINDOWS: '{"shared-id":128000}' });
  await f.hub.useChannel('one', 'codex', true);
  const first = await start();
  await f.hub.useChannel('two', 'codex', true);
  await save('one', { NOTE: 'test', DSH_GO_CODEX_MODEL_WINDOWS: '{"unused":512, "shared-id":128000}' });
  const same = await f.hub.useChannel('one', 'codex', true);
  assert.equal(same.hotSwitched, true);
  assert.equal(same.restartRequired, false);
  await f.hub.useChannel('two', 'codex', true);
  await save('one', {});
  const changed = await f.hub.useChannel('one', 'codex', true);
  assert.equal(changed.catalogRestartRequired, true);
  assert.deepEqual(Object.keys(changed.restartInstances), [first]);
  await start();
  assert.deepEqual(opened, [128000, 1000000]);
  assert.equal(probe.mock.callCount(), 1);
});

test('returning to an edited Codex gateway reopens only catalogs built from the old model source', async t => {
  const { f, start, probe, opened } = await codexCatalogFixture(t, [128000, 1000000]);
  const edit = endpoints => f.hub.saveChannel({
    channelId: 'one', name: 'one', models: ['shared-id'], endpoints, transport: 'gateway',
  });
  await f.hub.useChannel('one', 'codex', true);
  const first = await start();
  await f.hub.useChannel('two', 'codex', true);
  // An unused alternate endpoint and a different spelling of the same
  // /models URL do not make a new catalog.
  await edit({ responses: 'https://one.invalid/v1/responses', openai: 'https://unused.invalid/v1' });
  const same = await f.hub.useChannel('one', 'codex', true);
  assert.equal(same.hotSwitched, true);
  assert.equal(same.restartRequired, false);

  await f.hub.useChannel('two', 'codex', true);
  await edit({ responses: 'https://replacement.invalid/v1', openai: 'https://unused.invalid/v1' });
  const changed = await f.hub.useChannel('one', 'codex', true);
  assert.equal(changed.catalogRestartRequired, true);
  assert.equal(changed.hotSwitched, false);
  assert.deepEqual(Object.keys(changed.restartInstances), [first]);
  assert.equal(probe.mock.callCount(), 1);
  await start();
  assert.deepEqual(opened, [128000, 1000000]);
  const again = await f.hub.useChannel('one', 'codex', true);
  assert.deepEqual(Object.keys(again.restartInstances), [first]);
  assert.equal(probe.mock.callCount(), 2);
});

test('a Codex gateway compares the effective discovery headers, including account and tenant', async t => {
  const { f, start, probe, opened } = await codexCatalogFixture(t, [128000, 1000000]);
  const edit = (headers, key, authHeader, name = 'renamed') => f.hub.saveChannel({
    channelId: 'one', name, models: ['shared-id'], endpoints: { responses: 'https://one.invalid/v1' },
    transport: 'gateway', headers, key, authHeader,
  });
  const activate = () => f.hub.useChannel('one', 'codex', true);
  await edit({ 'X-Team': 'first', 'X-Version': 'v1' }, KEY_A, 'auto', 'one');
  await activate();
  const first = await start();
  await edit({ 'x-version': 'v1', 'x-team': 'first', Connection: 'close' }, undefined, 'bearer');
  assert.equal((await activate()).hotSwitched, true);
  await edit({ 'x-version': 'v1', 'x-team': 'FIRST' });
  assert.deepEqual(Object.keys((await activate()).restartInstances), [first]);
  await edit({ 'x-version': 'v1', 'x-team': 'first' }, KEY_B);
  const changed = await activate();
  assert.equal(changed.catalogRestartRequired, true);
  assert.deepEqual(Object.keys(changed.restartInstances), [first]);
  assert.equal(JSON.stringify(changed).includes(KEY_B), false);
  assert.equal(probe.mock.callCount(), 1);
  const second = await start();
  assert.deepEqual(opened, [128000, 1000000]);
  assert.deepEqual(Object.keys((await activate()).restartInstances), [first]);
  await edit({ 'x-version': 'v1', 'x-team': 'first' }, KEY_B, 'x-api-key');
  assert.deepEqual(Object.keys((await activate()).restartInstances).sort(), [first, second].sort());
  assert.equal(probe.mock.callCount(), 2);
});

test('#4495 a gateway edit during Codex startup updates its menu without replacing the catalog origin', async t => {
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const { f, start } = await codexCatalogFixture(t, [128000], {
    beforeProbe: () => { entered.resolve(); return release.promise; },
  });
  await f.hub.useChannel('one', 'codex', true);
  const pending = start();
  await entered.promise;
  await f.hub.saveChannel({
    channelId: 'one', name: 'one', models: ['replacement'], transport: 'gateway',
    endpoints: { responses: 'https://one.invalid/v1' },
  });
  release.resolve();
  const key = await pending;
  assert.deepEqual((await f.hub.capabilities(key)).models.options.map(model => model.id), ['replacement']);
  assert.deepEqual(Object.keys((await f.hub.useChannel('one', 'codex', true)).restartInstances), [key]);
});

test('a Codex endpoint edited during launch is identified by the actual probe', async t => {
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const { f, start, save, probe, opened } = await codexCatalogFixture(t, [1000000, 128000], {
    beforeProbe: () => { entered.resolve(); return release.promise; },
  });
  await f.hub.useChannel('one', 'codex', true);
  const pending = start();
  await entered.promise;
  await f.hub.saveChannel({
    channelId: 'one', name: 'one', models: ['shared-id'], transport: 'gateway',
    endpoints: { responses: 'https://edited.invalid/v1' },
  });
  release.resolve();
  const first = await pending;
  assert.equal(probe.mock.calls[0].arguments[0], 'https://edited.invalid/v1/models');
  const same = await f.hub.useChannel('one', 'codex', true);
  assert.equal(same.restartRequired, false);
  await save('one', {});
  const back = await f.hub.useChannel('one', 'codex', true);
  assert.deepEqual(Object.keys(back.restartInstances), [first]);
  await start();
  assert.deepEqual(opened, [1000000, 128000]);
  assert.equal(probe.mock.callCount(), 2);
});

test('a Codex override edited before the profile is read follows the launched profile', async t => {
  const entered = Promise.withResolvers(), release = Promise.withResolvers();
  const { f, start, save, opened, probe } = await codexCatalogFixture(t, [], {
    beforeProfile: () => { entered.resolve(); return release.promise; },
  });
  const old = { DSH_GO_CODEX_MODEL_WINDOWS: '{"shared-id":128000}' };
  await save('one', old);
  await f.hub.useChannel('one', 'codex', true);
  const pending = start();
  await entered.promise;
  await save('one', { DSH_GO_CODEX_MODEL_WINDOWS: '{"shared-id":1000000}' });
  release.resolve();
  const first = await pending;
  assert.deepEqual(opened, [1000000]);
  const same = await f.hub.useChannel('one', 'codex', true);
  assert.equal(same.restartRequired, false);
  await save('one', old);
  const back = await f.hub.useChannel('one', 'codex', true);
  assert.deepEqual(Object.keys(back.restartInstances), [first]);
  assert.equal(probe.mock.callCount(), 0);
});

test('a fully specified Codex catalog does not depend on gateway discovery', async t => {
  const { f, start, save, probe, opened } = await codexCatalogFixture(t, []);
  const extraEnv = { DSH_GO_CODEX_MODEL_WINDOWS: '{"shared-id":128000}' };
  await save('one', extraEnv);
  await f.hub.useChannel('one', 'codex', true);
  await start();
  await f.hub.useChannel('two', 'codex', true);
  await f.hub.saveChannel({
    channelId: 'one', name: 'one', models: ['shared-id'], extraEnv, key: KEY_B, headers: { 'X-Team': 'two' },
    endpoints: { responses: 'https://replacement.invalid/v1' }, transport: 'gateway',
  });
  const back = await f.hub.useChannel('one', 'codex', true);
  assert.equal(back.hotSwitched, true);
  assert.equal(back.restartRequired, false);
  assert.deepEqual(opened, [128000]);
  assert.equal(probe.mock.callCount(), 0);
});

test('confirming a Codex route change only closes sessions with an old catalog', async t => {
  const f = fixture(t, {
    gatewayOpts: { fetchCodexModels: async () => Response.json({ data: [] }) },
    async onOpen(session, host, options) {
      const store = vendor.fileCodexChannels(host.dataDir).read();
      const profile = store.channels.find(c => c.id === store.active);
      await options.modelCatalog({
        baseUrl: profile.baseUrl, models: Object.values(profile.models ?? {}), home: process.env.CODEX_HOME,
      });
    },
  });
  const start = () => f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  for (const name of ['one', 'empty']) {
    await f.hub.saveChannel({
      name, models: name === 'one' ? ['first'] : [], endpoints: { responses: 'https://' + name + '.invalid/v1' },
      key: KEY_A, transport: 'gateway',
    });
  }
  await f.hub.useChannel('one', 'codex', true);
  const first = await start();
  const firstInstance = f.hub.liveSessions()[0].instanceId;
  const change = await f.hub.useChannel('empty', 'codex', true);
  assert.equal(change.catalogRestartRequired, true);
  assert.deepEqual(change.restartInstances, { [first]: firstInstance });
  const second = await start(); // A new chat opened while the dialog was visible.
  const secondInstance = f.hub.liveSessions().find(row => row.key === second).instanceId;
  const back = await f.hub.useChannel('one', 'codex', true);
  assert.deepEqual(back.restartInstances, { [second]: secondInstance });
  const again = await f.hub.useChannel('empty', 'codex', true);
  assert.deepEqual(again.restartInstances, { [first]: firstInstance });
  // Another client may have reopened the same key since the user saw the dialog.
  assert.equal((await f.run({ op: 'close', key: first, instanceId: 'older-instance' })).ok, true);
  assert.ok(!f.openedNative[0].disposed);
  const confirm = async () => {
    const reply = await f.run({ op: 'channel-use', channelId: 'empty', backend: 'codex', on: true, restartLive: true });
    assert.equal(reply.ok, true);
    return reply.result;
  };
  const restart = await confirm();
  assert.equal(restart.closedLive, 1);
  assert.equal(restart.hotSwitched, false);
  assert.equal(restart.restartRequired, false);
  assert.equal(f.openedNative[0].disposed, true);
  assert.ok(!f.openedNative[1].disposed);
  assert.equal((await confirm()).closedLive, 0);
  assert.ok(!f.openedNative[1].disposed);
});

test('#4547 model discovery keeps only declared fields and saved details follow the selected IDs', async t => {
  const f = fixture(t);
  const endpoints = { openai: 'https://catalog.invalid/v1' };
  const row = {
    id: 'example', name: 'Example Chat', context_length: 65536, max_output_tokens: 32768,
    architecture: { input_modalities: ['text', 'image'], output_modalities: ['text'] },
    capabilities: { tools: false }, reasoning: { supported_efforts: ['none', 'high'], default_effort: 'high' },
    extra: 'not-for-the-app',
  };
  t.mock.method(globalThis, 'fetch', async () => Response.json({ data: [
    row, 'bare', { id: 'other', context_window: 4096, supported_reasoning_levels: [null, { effort: 'high' }] }, { id: 'skip', supportedGenerationMethods: ['embedding'] },
  ] }));
  const result = await f.run({ op: 'channel-models', endpoints, key: KEY_A });
  const detail = {
    name: 'Example Chat', contextWindow: 65536, maxTokens: 32768, inputModalities: ['text', 'image'],
    outputModalities: ['text'], tools: false, efforts: ['none', 'high'], defaultEffort: 'high',
  };
  assert.deepEqual(result.result, {
    models: ['bare', 'example', 'other'], modelDetails: { example: detail, other: { contextWindow: 4096, efforts: ['high'] } },
  });
  const save = { op: 'channel-save', name: 'Details', endpoints, models: ['example', 'bare'] };
  const { modelDetails } = result.result;
  modelDetails.example.unrelated = 'not-for-the-app';
  const added = await f.run({ ...save, key: KEY_A, modelDetails });
  const channelId = added.result.channel.id;
  assert.deepEqual(added.result.channel.modelDetails, { example: detail });
  const lookup = async () => (await f.run({ op: 'channels' })).result.channels.find(c => c.id === channelId);
  assert.deepEqual((await lookup()).modelDetails, { example: detail });
  await f.run({ ...save, channelId, note: 'edited by legacy client' });
  assert.deepEqual((await lookup()).modelDetails, { example: detail });
  await f.run({ ...save, channelId, models: ['bare'] });
  assert.equal((await lookup()).modelDetails, undefined);
});

test('#4626 offline Codex previews clean request failures without changing the saved conversation', async t => {
  const f = fixture(t);
  const hub = new AgentHub({ dataRoot: join(f.root, 'preview'), load: async () => vendor });
  t.after(() => hub.dispose());
  const message = 'Denied at https://example.invalid/private?key=hidden Bearer fixture-only';
  const entries = [
    { type: 'session_meta', payload: { id: 'saved', cwd: f.root } },
    { type: 'event_msg', payload: { type: 'turn_started', turn_id: 'one' } },
    { type: 'event_msg', payload: { type: 'user_message', message } },
    { type: 'event_msg', payload: { type: 'turn_complete', turn_id: 'one', error: { message } } },
  ];
  mkdirSync(join(f.codexHome, 'sessions'));
  writeFileSync(join(f.codexHome, 'sessions', 'rollout-test.jsonl'), entries.map(row => JSON.stringify(row)).join('\n'));
  const { events } = await hub.preview('codex', 'saved');
  assert.equal(events.find(event => event.type === 'user.message').text, message);
  assert.equal(events.find(event => event.type === 'turn.end').reason.message, 'Denied at https://example.invalid Bearer [redacted]');
});

test('#4626 Codex failure details keep the upstream reason without forwarding private request data', async t => {
  const failure = {
    type: 'turn.end', turn: 1,
    reason: { kind: 'error', category: 'unauthorized', message: 'Denied at https://example.invalid/private?key=hidden Bearer fixture-only' },
  };
  const retry = { type: 'notice', level: 'warning', key: 'retry:1', text: failure.reason.message };
  let send;
  const f = fixture(t, {
    onOpen(session) {
      session.history = async () => [retry, failure];
      session.subscribe = listener => { send = listener; return () => {}; };
    },
  });
  const key = await f.hub.start({ backendId: 'codex', target: { kind: 'create', cwd: f.root } });
  const live = [];
  const snapshot = f.hub.attach(key, batch => live.push(...batch.events));
  send([retry, failure]);
  snapshot.detach();
  for (const events of [snapshot.events, live]) {
    const reason = events.find(event => event.type === 'turn.end').reason;
    assert.equal(reason.category, 'unauthorized');
    assert.match(reason.message, /Denied at https:\/\/example.invalid/);
    assert.doesNotMatch(reason.message, /fixture-only|hidden|private/);
    assert.equal(events.find(event => event.key === 'retry:1').text, reason.message);
  }
});
