// DSH_PREFIX points to a patched prefix. Only the registered tool runs, with
// an in-memory manager. No host, profile, or package operation is started.
import assert from 'node:assert/strict';
import { getEventListeners } from 'node:events';
import { resolve } from 'node:path';
import { test } from 'node:test';
import { setImmediate as tick } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

const prefix = process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX;
const options = { skip: !prefix && '请设置 DSH_PREFIX 指向已准备的引擎' };

async function fixture(pluginManager) {
  const { apply } = await import(pathToFileURL(resolve(prefix, 'node_modules/@deepseek-ai/dsh-plugin-manager/lib/types/tools.js')));
  let tool;
  apply({
    tools: { register(value) { tool = value; } },
    sandboxPolicy: { resolve: () => ({ mode: 'danger-full-access' }) },
    get: () => undefined,
    pluginManager,
  });
  return tool;
}

for (const [action, method] of [['list_plugins', 'listPlugins'], ['list_bundles', 'listBundles']]) {
  test(action + ' releases PTC on abort, including when inventory rejects later', options, async () => {
    const inventory = Promise.withResolvers();
    const controller = new AbortController();
    const { signal } = controller;
    let started = false;
    const tool = await fixture({ [method]() { started = true; return inventory.promise; } });
    const result = tool.execute({ action }, { signal });
    await tick();
    assert.equal(started, true);
    const reason = new Error('run_code settled');
    controller.abort(reason);
    const cancelled = await Promise.race([result.catch(error => error), tick()]);
    inventory.reject(new Error('late inventory failure'));
    await tick();
    assert.equal(cancelled, reason);
    assert.equal(getEventListeners(signal, 'abort').length, 0);
  });

  test(action + ' preserves normal results and failures without leaking listeners', options, async () => {
    const { signal } = new AbortController();
    const failure = new Error('inventory unavailable');
    const tool = await fixture({ [method]: async () => [{ id: 1 }, { id: 2 }] });
    const page = await tool.execute({ action, limit: 1 }, { signal });
    assert.deepEqual(JSON.parse(page), { entries: [{ id: 1 }], total: 2, nextOffset: 1 });
    assert.equal(getEventListeners(signal, 'abort').length, 0);
    const broken = await fixture({ [method]: async () => { throw failure; } });
    await assert.rejects(broken.execute({ action }, { signal }), error => error === failure);
    assert.equal(getEventListeners(signal, 'abort').length, 0);
  });
}

test('an already dispatched write still waits for the manager', options, async () => {
  const write = Promise.withResolvers();
  const controller = new AbortController();
  let started = false;
  const tool = await fixture({ removeBundle() { started = true; return write.promise; } });
  const result = tool.execute({ action: 'remove_bundle', target: 'fixture' }, { signal: controller.signal });
  await tick();
  assert.equal(started, true);
  controller.abort();
  assert.equal(await Promise.race([result, tick()]), undefined);
  write.resolve({ application: 'applied' });
  assert.deepEqual(JSON.parse(await result), { application: 'applied' });
});
