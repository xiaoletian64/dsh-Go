import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';

test('exclude AGENTS.md injection from session search, including an existing index (#2544)', {
  skip: !process.env.DSH_PREFIX && 'requires a prepared DSH_PREFIX',
}, async t => {
  const packages = join(resolve(process.env.DSH_PREFIX), 'node_modules/@deepseek-ai');
  const load = name => import(pathToFileURL(join(packages, name, 'lib/index.js')));
  const [{ Context }, { SessionStore }, { buildSessionHeader }, { SqliteSessionQueryEngine }, jsonl] = await Promise.all(
    ['cordis', 'dsh-session-store', 'dsh-session', 'dsh-session-query-sqlite', 'dsh-session-persistence-jsonl'].map(load));
  const { PersistedSessionDataService } = await load('dsh-session-data-persisted');
  const { SessionProjectionRegistry } = await load('dsh-session-projection');
  const ctx = new Context();
  const root = await mkdtemp(join(tmpdir(), 'dsh-search-instructions-'));
  let query;
  t.after(async () => { await query?.close(); await ctx.fiber.dispose(); await rm(root, { recursive: true, force: true }); });
  new SessionStore(ctx);
  await ctx.plugin(PersistedSessionDataService).await();
  await ctx.plugin(SessionProjectionRegistry).await();
  await jsonl.apply(ctx, { root, compression: 'none' });
  const header = buildSessionHeader('instructions', { delegationDepth: 0 });
  const seed = [
    { text: 'AGENTS.md injectedkeyword', source: { kind: 'agent-instructions', form: 'instructions', baseline: true, changes: [] } },
    { text: 'AGENTS.md userkeyword', source: { kind: 'user' } },
  ].map(({ text, source }, seq) => ({
    seq, time: seq + 1, type: 'user/message', surfaceOp: 'append',
    data: { id: `m-${seq}`, role: 'user', content: [{ type: 'text', text }], source },
  }));
  const append = (type, data, options = {}) => seed.push({ seq: seed.length, time: seed.length + 1, type, data, ...options });
  append('turn/start', { turn: 1 });
  append('step/start', { turn: 1, step: 1 });
  append('assistant/message', {
    turn: 1, step: 1, stream: [], message: {
      id: 'reply', role: 'assistant', content: [{ type: 'text', text: 'reminderkeyword' }],
      source: { kind: 'model', provider: 'test', model: 'fixture' },
    },
  }, { surfaceOp: 'append' });
  append('step/end', { turn: 1, step: 1 });
  append('turn/end', { turn: 1, reason: { kind: 'completed' } });
  const writer = await ctx.sessionPersistence.create(header);
  try { await writer.append(seed); } finally { await writer.close(); }
  const path = join(root, 'search.db');
  await ctx.plugin(SqliteSessionQueryEngine, { path, openAt: 'first-search' }).await();
  query = ctx.sessionQuery;
  const hits = async text => (await query.searchSessions({ query: text, eventFilters: [
    { kind: 'type', values: ['user/message', 'assistant/message'] },
    { kind: 'surface', values: ['current'] },
  ] })).items.map(hit => hit.header.id);
  assert.deepEqual(await hits('injectedkeyword'), []);
  assert.deepEqual(await hits('AGENTS'), [header.id]);
  assert.deepEqual(await hits('userkeyword'), [header.id]);

  // Simulate the old derived index with the unmodified source revision and a
  // stale instruction row. Neither the session log nor its revision changes.
  const [{ revision }] = await ctx.sessionPersistence.list();
  const db = new DatabaseSync(path);
  try {
    db.prepare('UPDATE persisted_sessions SET revision=? WHERE id=?').run(revision, header.id);
    db.prepare('INSERT INTO persisted_docs(text, session_id, seq, type, time, surface, codepoint_length) VALUES(?,?,?,?,?,?,?)')
      .run('injectedkeyword', header.id, 0, 'user/message', 1, 'current', 15);
    assert.deepEqual(await hits('injectedkeyword'), []);
    const generation = () => db.prepare('SELECT generation FROM persisted_sessions WHERE id=?').get(header.id).generation;
    const rebuilt = generation();
    assert.deepEqual(await hits('userkeyword'), [header.id]);
    assert.deepEqual(await hits('reminderkeyword'), [header.id]);
    assert.equal(generation(), rebuilt, 'same revision must not keep rebuilding');
    assert.equal((await ctx.sessionPersistence.list())[0].revision, revision);
    assert.deepEqual((await query.readEvent({ sessionId: header.id, seq: 0 })).target, seed[0]);
  } finally { db.close(); }
});
