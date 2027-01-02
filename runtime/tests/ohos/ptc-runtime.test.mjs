// The iOS launcher and HarmonyOS both run the OHOS prefix without WebAssembly.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';

const prefix = resolve(process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX);
const require = createRequire(join(prefix, 'package.json'));
const load = name => import(pathToFileURL(require.resolve('@deepseek-ai/' + name)));
const { Context } = await load('cordis');
const { ToolStep } = await load('dsh-tools/pipeline');

async function fixture(t, { platform = 'openharmony', custom = false, wasm = false } = {}) {
  const ctx = new Context();
  t.after(() => ctx.fiber.dispose());
  for (const name of ['dsh-session-data-persisted', 'dsh-session-store', 'dsh-session-projection',
    'dsh-agent', 'dsh-llm', 'dsh-tools', 'dsh-system-prompt']) await ctx.plugin((await load(name)).default);
  await ctx.plugin(await load('dsh-tool-registry-native'));
  await ctx.plugin((await load('dsh-user-approval')).default, { policy: 'never' });
  await ctx.plugin((await load('dsh-agent-loop')).AgentLoop);
  if (custom) {
    ctx.provide('ptcRuntime', { language: 'typescript' });
  } else {
    for (const [name, config] of [
      ['dsh-fs-local', { cwd: process.cwd() }], ['dsh-subprocess-local'], ['dsh-sandbox-local'],
      ['dsh-working-directory', { defaultDirectory: process.cwd() }],
      ['dsh-sandbox-policy', { mode: 'workspace-write', workspaceRoot: process.cwd() }],
      ['dsh-ptc-runtime-node'],
    ]) await ctx.plugin((await load(name)).default, config);
  }
  const called = [];
  for (const name of ['read_item', 'hidden_item', 'change_item']) ctx.tools.register({
    name, description: name, parameters: {},
    output: { schema: { type: 'object', properties: { text: { type: 'string' } } },
      render: (_args, result) => [{ type: 'text', text: result.text }] },
    async execute(_args, exec) {
      if (name === 'change_item') {
        const outcome = await ctx.approval.request({ agent: exec.agent, callId: exec.callId, toolName: name, signal: exec.signal });
        if (outcome !== 'allowed-once') return { text: outcome };
      }
      called.push(name);
      return { text: name };
    },
  });
  const { agent } = await ctx.agents.create({ sessionId: 'preset-ptc' });
  agent.ctx.tools.restrict({ deny: ['hidden_item'] });
  const original = Object.getOwnPropertyDescriptor(process, 'platform');
  const webAssembly = Object.getOwnPropertyDescriptor(globalThis, 'WebAssembly');
  try {
    Object.defineProperty(process, 'platform', { value: platform });
    if (!wasm) Reflect.deleteProperty(globalThis, 'WebAssembly');
    await agent.ctx.plugin(await load('dsh-tool-registry-ptc'));
  } finally {
    Object.defineProperty(process, 'platform', original);
    if (webAssembly) Object.defineProperty(globalThis, 'WebAssembly', webAssembly);
  }
  return { ctx, agent, called, tools: ctx.tools.getAll(agent).map(entry => entry.name) };
}

test('mobile Node without WebAssembly keeps only the allowed tools and still enforces approval', async t => {
  const { ctx, agent, called, tools } = await fixture(t);
  assert.deepEqual(tools, ['read_item', 'change_item']);
  assert.deepEqual(ctx.tools.getAll().map(entry => entry.name), ['read_item', 'hidden_item', 'change_item']);
  agent.session.append('turn/start', { turn: 1 });
  const toolStep = ToolStep.capture(ctx.tools, agent);
  const run = async name => (await ctx.tools.execute({
    agent, toolStep, signal: new AbortController().signal, calls: [{ id: name, name, arguments: '{}' }],
  })).results[0].result;
  assert.equal((await run('read_item')).content[0].text, 'read_item');
  assert.equal((await run('hidden_item')).error.info.code, 'UNKNOWN_TOOL');
  assert.equal((await run('change_item')).content[0].text, 'rejected');
  assert.deepEqual(called, ['read_item']);
});

for (const [label, options] of [
  ['a custom PTC provider', { custom: true }],
  ['a desktop host', { platform: 'linux' }],
  ...typeof WebAssembly !== 'undefined' ? [['a platform with WebAssembly', { wasm: true }]] : [],
]) {
  test(label + ' keeps the program registry', async t => {
    assert.deepEqual((await fixture(t, options)).tools, ['run_code']);
  });
}
