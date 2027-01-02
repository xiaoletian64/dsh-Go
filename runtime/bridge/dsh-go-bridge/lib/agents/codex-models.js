// Codex caps unknown models at its fallback max_context_window, even with
// -c model_context_window. A catalog supplies per-model limits, but replaces
// the whole built-in list, so start with this executable's bundled catalog.
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { writeJson } from './api-keys.js';

const run = promisify(execFile);
const positive = n => Number.isSafeInteger(n) && n > 0;

function manualWindows(raw) {
  if (raw) {
    try { return JSON.parse(raw); } catch { /* A typo still allows discovery. */ }
  }
}

export const codexModelIds = channel => [...new Set([channel.modelSlots?.default, ...channel.models].filter(Boolean))];

function channelHome(env = {}, platform = process.platform) {
  const vars = platform === 'win32'
    ? Object.fromEntries(Object.entries(env).map(([key, value]) => [key.toUpperCase(), value]))
    : env;
  const profile = platform === 'win32' ? vars.USERPROFILE : vars.HOME;
  return vars.CODEX_HOME || (profile ? join(profile, '.codex') : undefined);
}

// A route can be edited while another is selected. Compare launch settings,
// ignoring display order, unlisted models and unrelated environment variables.
export function codexCatalogOrigin(channel, getTarget, profile) {
  const ids = profile ? [...profile.models].sort() : codexModelIds(channel).sort();
  if (!ids.length) return null;
  const env = channel.extraEnv ?? {};
  const manual = manualWindows(profile ? profile.windows : env.DSH_GO_CODEX_MODEL_WINDOWS);
  const limits = ids.map(id => [id, positive(manual?.[id]) ? manual[id] : null]);
  const source = limits.some(([, limit]) => limit === null) ? getTarget() : null;
  return createHash('sha256').update(JSON.stringify([channel.id, channelHome(env), limits, source])).digest('hex');
}

async function modelWindows({ baseUrl, token, models, windows: raw }, fetchImpl) {
  const manual = manualWindows(raw);
  let body;
  if (models.some(id => !positive(manual?.[id]))) {
    try {
      const response = await fetchImpl(baseUrl.replace(/\/+$/, '') + '/models', {
        headers: token ? { authorization: 'Bearer ' + token } : {},
        redirect: 'manual', signal: AbortSignal.timeout(1500),
      });
      if (response?.ok) body = await response.json();
    } catch { /* Offline channels can still use their explicitly configured limits. */ }
  }
  const rows = [body, body?.data, body?.models].find(Array.isArray) ?? [];
  const byId = new Map(rows.map(row => [row?.id ?? row?.name, row]));
  const windows = new Map();
  // Provider listing order can change between two opens of the same channel.
  for (const id of models) {
    const row = positive(manual?.[id]) ? { max_input_tokens: manual[id] } : byId.get(id);
    if (!row) continue;
    const limits = [positive(row.context_window) ? row.context_window : row.context_length, row.max_input_tokens].filter(positive);
    if (!limits.length) continue;
    const limit = Math.min(...limits);
    // Keep Codex's default headroom when the provider only declares a total.
    const percent = row.effective_context_window_percent;
    const entry = { context_window: limit, max_context_window: limit };
    if (positive(percent) && percent <= 100) entry.effective_context_window_percent = percent;
    else if (positive(row.max_input_tokens)) entry.effective_context_window_percent = 100;
    windows.set(id, entry);
  }
  return windows;
}

export async function codexModelCatalog(dataDir, request, {
  fetchImpl = fetch, execute = run, debug, onChannelModels, platform = process.platform,
} = {}) {
  try {
    const { command, env } = request;
    if (new URL(request.baseUrl).hostname === 'api.openai.com') return;
    // The backend's fallback home belongs to the host process. A channel
    // can launch Codex under a different profile with a catalog of its own.
    const home = channelHome(env, platform) ?? request.home;
    const config = await readFile(join(home, 'config.toml'), 'utf8').catch(error => {
      if (error.code !== 'ENOENT') throw error;
      return '';
    });
    if (/^\s*["']?model_catalog_json["']?\s*=/m.test(config)) return;
    onChannelModels?.(request.models);
    const windows = await modelWindows(request, fetchImpl);
    if (!windows.size) return;
    const { stdout } = await execute(command.file, command.args, {
      env, timeout: 5000, maxBuffer: 16 * 1024 * 1024,
      windowsHide: true, windowsVerbatimArguments: command.verbatim,
    });
    const catalog = JSON.parse(stdout);
    for (const entry of catalog.models) windows.delete(entry.slug);
    if (!windows.size) return;
    // Use only the installed CLI's instructions. Never inherit a flagship
    // model's tools, reasoning levels or compaction threshold on a custom id.
    const template = catalog.models.find(entry => entry.supported_in_api && entry.model_messages);
    if (!template) return;
    for (const [slug, limits] of windows) {
      catalog.models.push({
        slug, display_name: slug, visibility: 'list', supported_in_api: true, priority: 99,
        shell_type: template.shell_type, base_instructions: template.base_instructions, model_messages: template.model_messages,
        truncation_policy: template.truncation_policy, include_apps_usage_instructions: false,
        support_verbosity: false, supported_reasoning_levels: [], experimental_supported_tools: [],
        ...limits,
      });
    }
    const digest = createHash('sha256').update(JSON.stringify(catalog)).digest('hex');
    const file = resolve(dataDir, 'model-catalog', digest + '.json');
    writeJson(file, catalog);
    return file;
  } catch {
    debug?.('codex: channel model metadata unavailable, keeping CLI defaults');
  }
}
