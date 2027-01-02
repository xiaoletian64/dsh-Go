// Real Cordis registration, tool dispatch and local provider. Synthetic files only.
import assert from 'node:assert/strict';
import { link, mkdir, mkdtemp, rename, rm, symlink, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import * as bridge from '../bridge/dsh-go-bridge/lib/index.js';

const require = createRequire(join(resolve(process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX), 'package.json'));
const [{ Context }, { SystemPrompt }, { ToolRuntime }, { LocalFileSystem }, { LocalCredentialProvider },
  { PersistedSessionDataService }, { SessionProjectionRegistry }, files, registry] = await Promise.all([
  'cordis', 'dsh-system-prompt', 'dsh-tools', 'dsh-fs-local', 'dsh-credentials-local',
  'dsh-session-data-persisted', 'dsh-session-projection', 'dsh-tool-fs', 'dsh-tool-registry-native',
].map(name => import(pathToFileURL(require.resolve('@deepseek-ai/' + name)))));

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'dsh-tool-access-'));
  const workspace = join(root, 'workspace');
  const filename = join(root, 'test-store.yaml');
  const ctx = new Context();
  t.after(async () => {
    await ctx.fiber.dispose();
    await rm(root, { recursive: true, force: true });
  });
  await mkdir(workspace);
  await writeFile(filename, 'version: 1\nrefs: {TEST_REFERENCE: "fixture-value"}\n', { mode: 0o600 });
  await ctx.plugin(PersistedSessionDataService).await();
  await ctx.plugin(SessionProjectionRegistry).await();
  await ctx.plugin(SystemPrompt, {}).await();
  await ctx.plugin(ToolRuntime, {}).await();
  await ctx.plugin(registry).await();
  await ctx.plugin(LocalFileSystem, { cwd: workspace }).await();
  await ctx.plugin(LocalCredentialProvider, { path: filename, watch: false }).await();
  await ctx.plugin({
    inject: ['tools', 'fs', 'systemPrompt'],
    apply(scope) {
      files.apply(scope, { read: true, readLimit: 2000, readMaxLineLength: 2000, readMaxBytes: 50000,
        readStreamMinSize: 50000, write: true, edit: true, applyPatch: true });
    },
  }).await();
  const plugin = ctx.plugin(bridge, { persist: false });
  await plugin.await();
  async function run(name, args) {
    const batch = await ctx.tools.execute({
      calls: [{ id: 'test-call', name, arguments: JSON.stringify(args) }],
      signal: new AbortController().signal,
    });
    return batch.results[0].result;
  }
  return { ctx, root, workspace, filename, run, plugin };
}

test('local tool dispatch denies the configured document and leaves provider authentication intact', async t => {
  const { ctx, filename, workspace, run } = await fixture(t);
  for (const [name, args] of [
    ['read', { file_path: filename }],
    ['write', { file_path: '../test-store.yaml', content: 'not written' }],
    ['edit', { file_path: filename, old_string: 'old', new_string: 'new' }],
    ['apply_patch', { input: '*** Begin Patch\n*** Update File: draft.txt\n*** Move to: ../test-store.yaml\n@@\n-a\n+b\n*** End Patch' }],
  ]) {
    const result = await run(name, args);
    assert.equal(result.isError, true);
    assert.match(result.content[0].text, /Managed credentials/);
    assert.equal(result.error.info.code, 'MANAGED_CREDENTIAL_ACCESS_DENIED');
    assert.equal(JSON.stringify(result).includes('fixture-value'), false);
    assert.equal(result.content[0].text.includes(filename), false);
  }
  assert.equal((await ctx.credentials.resolve('TEST_REFERENCE')).source, 'file');
  await writeFile(join(workspace, 'test-store.yaml'), 'ordinary project data');
  const ordinary = await run('read', { file_path: 'test-store.yaml' });
  assert.notEqual(ordinary.isError, true);
  assert.match(ordinary.content[0].text, /ordinary project data/);
});

test('only explicit targets on this host are subject to the file guard', async t => {
  const { ctx, filename, plugin, root } = await fixture(t);
  const check = (name, args, extra) => ctx.tools.checkGuards({ name, arguments: args, ...extra });
  for (const name of ['str_replace_editor', 'grep', 'glob']) assert.ok(check(name, { path: filename }));
  for (const name of ['document_convert', 'document_render', 'document_recalculate']) {
    assert.ok(check(name, { input: filename }));
  }
  assert.ok(check('present', { files: [{ path: 'example' }, { path: filename }] }));
  assert.ok(check('read_image', { file_path: filename }));
  assert.equal(check('read', { file_path: filename }, { host: { id: 'remote' } }), undefined);
  assert.equal(check('grep', { path: '.' }), undefined);
  assert.equal(check('bash', { command: 'pwd' }), undefined);
  assert.equal(check('read', { file_path: '.env' }), undefined);
  ctx.provide('workingDirectory', { get: () => root });
  const local = { agent: { session: {} } };
  assert.ok(check('read', { file_path: 'test-store.yaml' }, local));
  assert.equal(check('str_replace_editor', { path: 'test-store.yaml' }, local), undefined);
  await plugin.dispose();
  assert.equal(check('read', { file_path: filename }), undefined);
});

test('file identity follows replacements without retaining old metadata', async t => {
  const { ctx, filename, workspace } = await fixture(t);
  if (process.platform === 'openharmony') return t.skip('OHOS disallows creating links');
  const soft = join(workspace, 'soft');
  const hard = join(workspace, 'hard');
  try {
    await symlink(filename, soft);
    await link(filename, hard);
  } catch (error) {
    if (['EPERM', 'ENOTSUP', 'ENOSYS'].includes(error.code)) return t.skip('host does not support links');
    throw error;
  }
  const blocked = file_path => ctx.tools.checkGuards({ name: 'read', arguments: { file_path } });
  assert.ok(blocked(soft));
  assert.ok(blocked(hard));
  const replacement = join(workspace, 'replacement');
  await writeFile(replacement, 'version: 1\nrefs: {}\n', { mode: 0o600 });
  await rename(replacement, filename);
  assert.ok(blocked(soft));
  assert.ok(blocked(filename));
});

test('official agent context separates file permissions from billable API consent', async t => {
  const { ctx, filename } = await fixture(t);
  const prompt = await ctx.systemPrompt.assemble({ agent: {} });
  const note = prompt.contexts.find(item => item.name === 'dsh-go:tool-access');
  assert.match(note.text, /do not authorize spending/);
  assert.match(note.text, /explicit user approval/);
  assert.match(note.text, /unknown price/);
  assert.equal(note.text.includes(filename), false);
  const idle = await ctx.systemPrompt.assemble();
  assert.equal(idle.contexts.find(item => item.name === note.name).text, '');
});
