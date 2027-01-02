// Keys configured from DSH Go live in the DSH credential store. Claude Code
// and Codex use dsh-TUI relay channels; agy keeps its own key metadata and
// receives GEMINI_API_KEY at spawn. Existing processes keep their route.
// With no active key, the CLI keeps its own environment and sign-in.
// A key never leaves the host: views carry its last four characters.
//
// Token refs are DSH Go's own (CHANNEL_DSH_GO_<BACKEND>_<ID>_TOKEN): dsh-TUI
// keeps its channels elsewhere but shares the credential store, and removing
// a key here must not erase a token one of its channels still uses.
//
// pi keeps compatible endpoints in its own models.json, key included; DSH Go's
// live there under provider ids it owns (`dsh-go-<id>`), the rest of the file
// is the user's. pi picks a model per session, so none is active.
import { createHash, randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { AgentError } from './errors.js';

export const API_KEY_BACKENDS = new Set(['claude', 'codex', 'acp:agy']);
// Claude Code picks its model from these; a channel's modelSlots maps each tier
// individually, falling back to modelSlots.default or the channel's first model.
const CLAUDE_SLOT_ENV = [
  ['default', 'ANTHROPIC_MODEL'],
  ['opus', 'ANTHROPIC_DEFAULT_OPUS_MODEL'],
  ['sonnet', 'ANTHROPIC_DEFAULT_SONNET_MODEL'],
  ['haiku', 'ANTHROPIC_DEFAULT_HAIKU_MODEL'],
  ['fast', 'ANTHROPIC_DEFAULT_FABLE_MODEL'],
  ['subagent', 'CLAUDE_CODE_SUBAGENT_MODEL'],
];
const CODEX_CREDENTIAL_ENV = /(?:API[_-]?KEY|TOKEN|SECRET|PASSWORD|AUTHORIZATION)/iu;
const VALID_ENV_KEY = /^[A-Za-z_][A-Za-z0-9_]*$/u;

// The protocols models-configuration.md names for a compatible endpoint.
export const PI_APIS = new Set(['openai-completions', 'openai-responses', 'anthropic-messages', 'google-generative-ai']);
const PI_OWNED = 'dsh-go-';

const text = (value, max) => (typeof value === 'string' && value.trim() && value.length <= max ? value.trim() : undefined);
export const storeFailed = () => new AgentError('api-key-store-failed', 'the API key could not be read or saved on this host');

/** Replaces `file` whole, readable only by this user. */
export function writeJson(file, data) {
  const temporary = `${file}.${randomUUID()}.tmp`;
  try {
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    writeFileSync(temporary, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600, flag: 'wx' });
    renameSync(temporary, file);
  } catch {
    try { rmSync(temporary, { force: true }); } catch {}
    throw storeFailed();
  }
}

// agy takes an official Gemini key, not a Claude/Codex relay URL or model.
function agyMetadata(dir) {
  const file = join(dir, 'api-keys.json');
  const read = () => {
    try { return JSON.parse(readFileSync(file, 'utf8')); }
    catch (error) {
      if (error.code === 'ENOENT') return { active: null, keys: [] };
      throw storeFailed();
    }
  };
  const update = change => {
    const data = read();
    change(data);
    writeJson(file, data);
  };
  return {
    read() { const data = read(); return { active: data.active, channels: data.keys }; },
    save(row) {
      update(data => {
        const index = data.keys.findIndex(key => key.id === row.id);
        if (index < 0) data.keys.push(row);
        else data.keys[index] = row;
      });
    },
    setActive(id) { update(data => { data.active = id; }); },
    remove(id) {
      update(data => {
        data.keys = data.keys.filter(key => key.id !== id);
        if (data.active === id) data.active = null;
      });
    },
  };
}

/** Deterministic short prefix scoping credential refs to a hub's `dataRoot`. */
export function credentialScopeOf(dataRoot) {
  return createHash('sha256').update(resolve(dataRoot)).digest('hex').slice(0, 8);
}

/** Backend metadata shares only the credential store, not relay semantics. */
function storesOf(module, backend, dir, debug, scope) {
  if (!API_KEY_BACKENDS.has(backend)) throw new AgentError('unsupported', `${backend} takes no API key here`);
  const claude = backend === 'claude';
  const agy = backend === 'acp:agy';
  const legacyRef = id => module.channelTokenRef(`dsh-go-${backend}-${id}`);
  const derivedScope = scope ?? credentialScopeOf(dirname(dirname(dir)));
  const scopedRef = id => module.channelTokenRef(`dsh-go-${derivedScope}-${backend}-${id}`);
  return {
    backend, dir,
    channels: agy ? agyMetadata(dir) : claude ? module.fileClaudeChannels(dir, debug) : module.fileCodexChannels(dir, debug),
    prefs: agy ? undefined : claude ? module.fileClaudePrefs(dir, debug) : module.fileCodexPrefs(dir, debug),
    tokens: module.fileChannelTokens(undefined, debug),
    legacyRef,
    scopedRef,
    ref: id => (scope ? scopedRef(id) : legacyRef(id)),
  };
}

function modelOf(backend, channel) {
  if (backend === 'claude') return channel.env?.ANTHROPIC_MODEL;
  if (backend !== 'codex') return undefined;
  const models = Object.keys(channel.models ?? {});
  return models.includes(channel.defaultModel) ? channel.defaultModel : models[0];
}

/** Rows with their keys: for channels.js, never for a reply. */
function rowsOf(stores) {
  const data = stores.channels.read();
  return {
    active: data.active ?? null,
    keys: data.channels.map(channel => {
      const model = modelOf(stores.backend, channel);
      return {
        id: channel.id, name: channel.name,
        ...(channel.baseUrl === undefined ? {} : { baseUrl: channel.baseUrl }),
        ...(model === undefined ? {} : { model }),
        key: channel.tokenRef === undefined ? undefined : stores.tokens.read(channel.tokenRef),
      };
    }),
  };
}

/** A view carries a key's last four characters, never the key. */
const tailed = ({ key, ...row }) => ({ ...row, ...(key === undefined ? {} : { keyTail: key.slice(-4) }) });

function view(stores) {
  const { active, keys } = rowsOf(stores);
  return { backend: stores.backend, active, keys: keys.map(tailed) };
}

/**
 * The new route's own default model for the next session: the model a
 * previous route remembered may not exist on this one. Claude Code takes a
 * key's model from the channel env, Codex only from the remembered pick.
 */
function resetModel(stores, model) {
  if (stores.backend === 'acp:agy') return;
  stores.prefs.write({ model: stores.backend === 'codex' ? model ?? null : null });
}

function activate(stores, id, previous, prunedDefault = false) {
  stores.channels.setActive(id);
  const data = stores.channels.read();
  if (data.active !== id) throw storeFailed();
  const channel = data.channels.find(row => row.id === id);
  const primary = modelOf(stores.backend, channel);
  if (stores.backend === 'codex' && previous.active === id) {
    // Preserve a valid pick on catalog maintenance. A new default chosen
    // explicitly (by slot or reordering) still takes effect.
    const before = previous.channels.find(row => row.id === id);
    const current = stores.prefs.read().model;
    if (current && Object.hasOwn(channel.models ?? {}, current) && (prunedDefault || modelOf('codex', before) === primary)) return;
  }
  resetModel(stores, primary);
}

/**
 * Removes vendored agy-auth.json when it pinned `gemini-api-key`, so falling back
 * to official OAuth does not trip `agy-key-missing` on the next session open.
 */
export function clearAgyAuthResidue(dir) {
  const file = join(dir, 'agy-auth.json');
  try {
    const data = JSON.parse(readFileSync(file, 'utf8'));
    if (data?.methodId === 'gemini-api-key') rmSync(file, { force: true });
  } catch { /* absent or unreadable */ }
}

/** Drop the managed override while retaining the saved key. */
function deactivate(stores) {
  if (stores.backend === 'acp:agy') {
    stores.channels.setActive(null);
    clearAgyAuthResidue(stores.dir);
    return;
  }
  const file = join(stores.dir, 'channels.json');
  let data;
  try {
    data = JSON.parse(readFileSync(file, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') return;
    throw storeFailed();
  }
  if (data?.active === undefined) return;
  delete data.active;
  writeJson(file, data);
  resetModel(stores);
}

/** Clears active managed override for a one-route backend (returning to OAuth). */
export function deactivateApiKey(module, backend, dir, debug) {
  deactivate(storesOf(module, backend, dir, debug));
}

/** The active key as the backend list names it; listing never opens the credential store. */
export function activeApiKey(dir, backend) {
  const agy = backend === 'acp:agy';
  let data;
  try {
    data = JSON.parse(readFileSync(join(dir, agy ? 'api-keys.json' : 'channels.json'), 'utf8'));
  } catch {
    return undefined;
  }
  const rows = agy ? data?.keys : data?.channels;
  const channel = typeof data?.active === 'string' && Array.isArray(rows)
    ? rows.find(row => row?.id === data.active) : undefined;
  return channel === undefined ? undefined : { id: channel.id, name: channel.name || channel.id };
}

/** Check only the selected key. A restored channel file need not have its matching token. */
export function hasActiveApiKey(module, backend, dir, debug) {
  const stores = storesOf(module, backend, dir, debug);
  const { active, channels } = stores.channels.read();
  const ref = channels.find(channel => channel.id === active)?.tokenRef;
  return Boolean(ref && stores.tokens.read(ref));
}

/** A missing selected credential is an error, never an account/key fallback. */
export function agyApiKeyEnv(module, dir, debug) {
  const stores = storesOf(module, 'acp:agy', dir, debug);
  const data = stores.channels.read();
  if (data.active === null) return {};
  const channel = data.channels.find(row => row.id === data.active);
  const key = channel && stores.tokens.read(channel.tokenRef);
  if (!key) throw storeFailed();
  return { GEMINI_API_KEY: key };
}

export function listApiKeys(module, backend, dir, debug) {
  if (backend === 'acp:pi') return piView();
  return view(storesOf(module, backend, dir, debug));
}

/** A key as it may go into a request header. */
export function checkedKey(key) {
  if (!/^[\x21-\x7e]+$/.test(key)) throw new AgentError('api-key-invalid', 'an API key is printable ASCII without spaces');
  return key;
}

function isPrivateLanHost(hostname) {
  const host = hostname.toLowerCase();
  if (host === 'localhost' || host === '127.0.0.1' || host === '::1' || host === '[::1]' || host.endsWith('.local')) return true;
  if (/^10\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host) || /^192\.168\.\d{1,3}\.\d{1,3}$/.test(host)) return true;
  return /^172\.(?:1[6-9]|2\d|3[0-1])\.\d{1,3}\.\d{1,3}$/.test(host);
}

/** A base URL as the adapters accept it; Gateway mode also allows private LAN HTTP. */
export function checkedUrl(module, url, { allowLanHttp = false } = {}) {
  try {
    return module.validateCodexBaseUrl(url);
  } catch {
    if (allowLanHttp && typeof url === 'string') {
      const input = url.trim();
      if (input && !/[\s\\]/u.test(input) && !input.includes('?') && !input.includes('#')) {
        try {
          const parsed = new URL(input);
          if (parsed.protocol === 'http:' && !parsed.username && !parsed.password && isPrivateLanHost(parsed.hostname)) {
            // Reuse vendor path-segment validation on an equivalent https URL.
            const hostPart = parsed.hostname.includes(':') && !parsed.hostname.startsWith('[') ? `[${parsed.hostname}]` : parsed.hostname;
            const portPart = parsed.port ? `:${parsed.port}` : '';
            module.validateCodexBaseUrl(`https://${hostPart}${portPart}${parsed.pathname}`);
            return parsed.href;
          }
        } catch { /* reported below */ }
      }
    }
    throw new AgentError('api-key-url-invalid', 'the base URL must be https (http only for localhost), without credentials, query or fragment');
  }
}

/** A key's name, the key and, when the backend takes one, its validated base URL. */
function keyFields(module, raw, withUrl) {
  const name = text(raw?.name, 128);
  const key = text(raw?.key, 8192);
  const baseUrl = text(raw?.baseUrl, 2048);
  if (!name || !key || (withUrl && !baseUrl)) throw new AgentError('bad-request', withUrl
    ? 'an API key needs a name, a base URL and the key' : 'an API key needs a name and the key');
  checkedKey(key);
  return withUrl ? { name, key, url: checkedUrl(module, baseUrl) } : { name, key };
}

/** A file in pi's agent directory: PI_CODING_AGENT_DIR, else ~/.pi/agent, as pi resolves it. */
export function piFile(name) {
  const dir = process.env.PI_CODING_AGENT_DIR;
  const agentDir = dir === '~' ? homedir() : dir?.startsWith('~/') ? join(homedir(), dir.slice(2)) : dir;
  return join(agentDir || join(homedir(), '.pi', 'agent'), name);
}
const piModelsFile = () => piFile('models.json');

const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);

/** A file as pi reads it: a BOM, `//` comments and trailing commas allowed. */
export function readPiJson(file) {
  let source;
  try {
    source = readFileSync(file, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return {};
    throw storeFailed();
  }
  const json = source.replace(/^\uFEFF/, '')
    .replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*/g, match => (match[0] === '"' ? match : ''))
    .replace(/"(?:\\.|[^"\\])*"|,(\s*[}\]])/g, (match, tail) => tail ?? match);
  let data;
  try { data = JSON.parse(json); } catch { /* Reported below. */ }
  if (!isObject(data) || !(data.providers === undefined || isObject(data.providers))) {
    throw new AgentError('api-key-store-failed', `pi's ${basename(file)} is not valid; fix it on this host first`);
  }
  return data;
}

// `$` and `!` start pi's environment and command references; `$$` and `$!` are themselves.
export const piKey = key => key.replace(/[$!]/g, '$$$&');

export const piHasOAuth = (auth, provider) => {
  const entry = auth?.[provider];
  return entry === 'oauth' || (isObject(entry) && entry.type === 'oauth');
};

export function piOAuthBackupRef(dir, provider, scope) {
  const sanitized = String(provider ?? '').toUpperCase().replace(/[^A-Z0-9]+/g, '_').replace(/^_+|_+$/g, '') || 'PROVIDER';
  const derivedScope = (scope ?? credentialScopeOf(dirname(dirname(dir)))).toUpperCase();
  return `CHANNEL_DSH_GO_${derivedScope}_PI_OAUTH_BACKUP_${sanitized}_TOKEN`;
}

function readLegacyPiOAuthBackups(dir) {
  const file = join(dir, 'oauth-backup.json');
  try {
    const parsed = JSON.parse(readFileSync(file, 'utf8'));
    return isObject(parsed) ? { file, backups: parsed } : { file, backups: null };
  } catch (error) {
    if (error.code === 'ENOENT') return { file, backups: null };
    throw storeFailed();
  }
}

function dropLegacyPiOAuthBackup(file, backups, provider) {
  if (!backups || !Object.hasOwn(backups, provider)) return;
  delete backups[provider];
  if (Object.keys(backups).length === 0) {
    try { rmSync(file, { force: true }); } catch {}
  } else {
    writeJson(file, backups);
  }
}

/** Saves a pi provider's OAuth entry in the DSH credential store before a key login replaces it. */
export function backupPiOAuth(dir, provider, entry, { tokens, module, debug, scope } = {}) {
  const tokenStore = tokens ?? module?.fileChannelTokens?.(undefined, debug);
  if (!tokenStore) throw storeFailed();
  const ref = piOAuthBackupRef(dir, provider, scope);
  // Never overwrite an already-saved OAuth backup with a non-OAuth value.
  if (tokenStore.read(ref) !== undefined) return;
  const legacy = readLegacyPiOAuthBackups(dir);
  const toStore = legacy.backups && Object.hasOwn(legacy.backups, provider) ? legacy.backups[provider] : entry;
  const serialized = JSON.stringify(toStore);
  tokenStore.write(ref, serialized);
  if (tokenStore.read(ref) !== serialized) throw storeFailed();
  if (legacy.backups && Object.hasOwn(legacy.backups, provider)) {
    dropLegacyPiOAuthBackup(legacy.file, legacy.backups, provider);
  }
}

/** Restores a previously backed-up pi OAuth entry into pi's auth.json and clears the backup. */
export function restorePiOAuth(dir, provider, { tokens, module, debug, scope } = {}) {
  const tokenStore = tokens ?? module?.fileChannelTokens?.(undefined, debug);
  const ref = piOAuthBackupRef(dir, provider, scope);
  let saved;
  let fromTokens = false;
  const raw = tokenStore?.read(ref);
  if (typeof raw === 'string') {
    try {
      saved = JSON.parse(raw);
      fromTokens = true;
    } catch {
      tokenStore.erase(ref);
    }
  }
  let legacy = { file: join(dir, 'oauth-backup.json'), backups: null };
  try {
    legacy = readLegacyPiOAuthBackups(dir);
  } catch { /* ignore unreadable legacy file if tokenStore holds the backup */ }
  if (!fromTokens) {
    if (!legacy.backups || !Object.hasOwn(legacy.backups, provider)) return false;
    saved = legacy.backups[provider];
  }
  const authFile = piFile('auth.json');
  const auth = readPiJson(authFile);
  auth[provider] = saved;
  writeJson(authFile, auth);
  if (fromTokens) tokenStore.erase(ref);
  if (legacy.backups && Object.hasOwn(legacy.backups, provider)) {
    dropLegacyPiOAuthBackup(legacy.file, legacy.backups, provider);
  }
  return true;
}

function piRows() {
  const providers = readPiJson(piModelsFile()).providers ?? {};
  return Object.entries(providers).filter(([id, row]) => id.startsWith(PI_OWNED) && isObject(row)).map(([id, row]) => ({
    id: id.slice(PI_OWNED.length), name: row.name ?? id, baseUrl: row.baseUrl, api: row.api,
    models: (Array.isArray(row.models) ? row.models : []).map(model => model?.id),
    key: String(row.apiKey ?? '').replace(/\$([$!])/g, '$1'),
  }));
}

function piView() {
  return { backend: 'acp:pi', active: null, keys: piRows().map(({ models, ...row }) => tailed({ ...row, model: models.join(', ') })) };
}

// The loopback gateway can change ports on restart without changing the channel.
const piRouteUrl = url => String(url).replace(/^http:\/\/127\.0\.0\.1:\d+(?=\/gw\/c-[0-9a-f]{8}(?:\/|$))/, 'gateway:');

/** Adds or replaces the hub-owned provider `dsh-go-<id>`. */
export function putPiEndpoint({ id, name, key, url, api, models, upstreamUrl = url }) {
  if (typeof key !== 'string' || !key) throw new AgentError('missing-key', 'the channel API key is missing on this host');
  const file = piModelsFile();
  const data = readPiJson(file);
  const baseUrl = url.replace(/\/$/, '');
  const old = data.providers?.[PI_OWNED + id];
  // Pi users can enrich model ids locally. Carry only model metadata, not
  // credentials, request headers or routing overrides from the previous row.
  const previous = new Map();
  // A gateway exposes a local URL. Match the configured upstream, not that
  // URL or a model name shared by unrelated providers.
  const upstream = upstreamUrl.replace(/\/$/, '');
  for (const [provider, config] of Object.entries(data.providers ?? {})) {
    if (provider.startsWith(PI_OWNED) || !Array.isArray(config?.models)) continue;
    if (typeof config.baseUrl !== 'string' || config.baseUrl.replace(/\/$/, '') !== upstream) continue;
    for (const row of config.models) {
      if (row?.id && (row.api ?? config.api) === api) previous.set(row.id, row);
    }
  }
  if (old?.api === api && piRouteUrl(old.baseUrl) === piRouteUrl(baseUrl) && Array.isArray(old.models)) {
    for (const row of old.models) if (row?.id) previous.set(row.id, { ...previous.get(row.id), ...row });
  }
  const entries = models.map(id => {
    const { name, reasoning, input, contextWindow, maxTokens, cost, thinkingLevelMap } = previous.get(id) ?? {};
    return { id, name, reasoning, input, contextWindow, maxTokens, cost, thinkingLevelMap };
  });
  data.providers = { ...data.providers, [PI_OWNED + id]: { name, baseUrl, api, apiKey: piKey(key), models: entries } };
  writeJson(file, data);
  return piView();
}

function savePiEndpoint(module, raw) {
  const { name, key, url } = keyFields(module, raw, true);
  const models = text(raw?.model, 4096)?.split(',').map(model => model.trim()).filter(Boolean);
  if (!models?.length) throw new AgentError('bad-request', 'a pi endpoint needs at least one model id');
  const api = raw?.api ?? 'openai-completions';
  if (!PI_APIS.has(api)) throw new AgentError('bad-request', `api must be one of ${[...PI_APIS].join(', ')}`);
  return putPiEndpoint({ id: module.channelProfileSlug(name), name, key, url, api, models });
}

function removePiEndpoint(id) {
  const file = piModelsFile();
  const data = readPiJson(file);
  if (!Object.hasOwn(data.providers ?? {}, PI_OWNED + id)) throw new AgentError('unknown-api-key', 'no such API key on this host');
  delete data.providers[PI_OWNED + id];
  // What this hub added leaves nothing behind.
  if (Object.keys(data.providers).length === 0) delete data.providers;
  if (Object.keys(data).length === 0) {
    try { rmSync(file); } catch { throw storeFailed(); }
  } else writeJson(file, data);
  return piView();
}

/** The backend's keys with the keys themselves: for channels.js, never for a reply. */
export function apiKeyRows(module, backend, dir, debug, { scope } = {}) {
  return backend === 'acp:pi' ? { active: null, keys: piRows() } : rowsOf(storesOf(module, backend, dir, debug, scope));
}

/** Saves a key under its name; Claude/Codex also require baseUrl and accept model, pi requires both. */
export function saveApiKey(module, backend, dir, raw, debug) {
  if (backend === 'acp:pi') return savePiEndpoint(module, raw);
  const { name, key, url } = keyFields(module, raw, backend !== 'acp:agy');
  return putApiKey(module, backend, dir, { id: module.channelProfileSlug(name), name, key, url, model: text(raw?.model, 256) }, debug);
}

function claudeEnvOf({ model, modelSlots, headers, extraEnv, gateway }) {
  const env = {};
  if (isObject(extraEnv)) {
    for (const [k, v] of Object.entries(extraEnv)) {
      if (k !== 'DSH_GO_CODEX_MODEL_WINDOWS' && VALID_ENV_KEY.test(k) && typeof v === 'string') env[k] = v;
    }
  }
  const fallback = modelSlots?.default || model;
  for (const [slot, envKey] of CLAUDE_SLOT_ENV) {
    const value = modelSlots?.[slot] || fallback;
    if (value) env[envKey] = value;
  }
  if (!gateway && isObject(headers) && Object.keys(headers).length > 0) {
    env.ANTHROPIC_CUSTOM_HEADERS = Object.entries(headers).map(([k, v]) => `${k}: ${v}`).join('\n');
  }
  return Object.keys(env).length > 0 ? env : undefined;
}

function codexEnvOf(extraEnv) {
  if (!isObject(extraEnv)) return undefined;
  const env = {};
  for (const [k, v] of Object.entries(extraEnv)) {
    if (VALID_ENV_KEY.test(k) && !CODEX_CREDENTIAL_ENV.test(k) && typeof v === 'string' && v.trim()) env[k] = v.trim();
  }
  return Object.keys(env).length > 0 ? env : undefined;
}

function codexModelsOf({ model, models, modelSlots }) {
  const ordered = [];
  const primary = modelSlots?.default || model;
  if (primary) ordered.push(primary);
  for (const each of models ?? []) if (each && !ordered.includes(each)) ordered.push(each);
  return ordered.length > 0 ? Object.fromEntries(ordered.map(each => [each, each])) : undefined;
}

/** Stores a checked key under `id` and makes it the backend's active one. */
export function putApiKey(module, backend, dir, { id, name, key, url, model, models, modelSlots, headers, extraEnv, gateway = false }, debug, { scope, refreshOnly = false, prunedDefault } = {}) {
  if (typeof key !== 'string' || !key) throw new AgentError('missing-key', 'the channel API key is missing on this host');
  const stores = storesOf(module, backend, dir, debug, scope);
  const tokenRef = stores.ref(id);
  stores.tokens.write(tokenRef, key);
  if (stores.tokens.read(tokenRef) !== key) throw storeFailed();
  let row;
  if (backend === 'acp:agy') {
    row = { id, name, tokenRef };
  } else if (backend === 'claude') {
    const env = claudeEnvOf({ model, modelSlots, headers, extraEnv, gateway });
    // The vendors document their base URLs without the trailing slash URL parsing adds to a bare host.
    row = { id, name, baseUrl: url.replace(/\/$/, ''), tokenRef, ...(env ? { env } : {}) };
  } else {
    const codexModels = codexModelsOf({ model, models, modelSlots });
    const env = codexEnvOf(extraEnv);
    // A mapped model joins the session's model list.
    // Numeric object keys enumerate first. The model chosen for this
    // channel must also survive deactivation and selection via the API-key UI.
    const defaultModel = modelSlots?.default || model || models?.[0];
    row = { id, name, baseUrl: url, tokenRef, ...(codexModels ? { models: codexModels, defaultModel } : {}), ...(env ? { env } : {}) };
  }
  const previous = backend === 'codex' && !refreshOnly ? stores.channels.read() : undefined;
  stores.channels.save(row);
  // Refreshing the gateway or editing unrelated fields keeps the active
  // profile and the model the user selected after switching routes.
  if (!refreshOnly) activate(stores, id, previous, prunedDefault);
  return view(stores);
}

/** `id` null leaves the CLI's own environment and sign-in in charge. */
export function useApiKey(module, backend, dir, id, debug) {
  const stores = storesOf(module, backend, dir, debug);
  if (id === null) deactivate(stores);
  else {
    const previous = stores.channels.read();
    if (!previous.channels.some(channel => channel.id === id)) throw new AgentError('unknown-api-key', 'no such API key on this host');
    activate(stores, id, previous);
  }
  return view(stores);
}

export function removeApiKey(module, backend, dir, id, debug, { scope } = {}) {
  if (backend === 'acp:pi') return removePiEndpoint(id);
  const stores = storesOf(module, backend, dir, debug, scope);
  const before = stores.channels.read();
  const channel = before.channels.find(row => row.id === id);
  if (channel === undefined) throw new AgentError('unknown-api-key', 'no such API key on this host');
  stores.channels.remove(id);
  if (stores.channels.read().channels.some(row => row.id === id)) throw storeFailed();
  // A ref this host did not make (a hand edit) may belong to someone else.
  if (channel.tokenRef === stores.ref(id) || channel.tokenRef === stores.legacyRef(id) || channel.tokenRef === stores.scopedRef(id)) {
    stores.tokens.erase(channel.tokenRef);
  }
  if (before.active === id) {
    if (backend === 'acp:agy') clearAgyAuthResidue(stores.dir);
    else resetModel(stores);
  }
  return view(stores);
}
