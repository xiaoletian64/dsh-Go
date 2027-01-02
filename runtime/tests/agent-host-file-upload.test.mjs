// Files the App hands a live session land under its folder's .dsh-go/uploads,
// in one piece or in chunks, and nowhere else.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { createAgentCommands as hostCommands, runAgentCommand as hostRun } from '../agent-host/lib/agents/commands.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';
import { createAgentCommands as bridgeCommands, runAgentCommand as bridgeRun } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

const b64 = text => Buffer.from(text).toString('base64');
const ok = reply => { assert.equal(reply.ok, true, JSON.stringify(reply.error)); return reply.result; };
const fails = (reply, code) => { assert.equal(reply.ok, false); assert.equal(reply.error.code, code); };

async function fixture(t, Hub, commands, run) {
  const root = mkdtempSync(join(tmpdir(), 'agent-upload-')), cwd = join(root, 'project');
  mkdirSync(cwd);
  const backend = { id: 'codex', descriptor: { label: 'Fixture' }, async open(target) {
    return { ref: { backendId: 'codex', sessionId: target.sessionId }, cwd, status: 'idle', capabilities: {},
      history: async () => [], subscribe: () => () => {}, async dispose() {} };
  } };
  const hub = new Hub({ dataRoot: join(root, 'host'),
    load: async () => ({ codexBackend: backend, claudeBackend: { id: 'claude' }, ACP_PRESETS: [] }) });
  const ops = commands(hub);
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  await hub.start({ backendId: 'codex', target: { kind: 'resume', sessionId: 'same', cwd } });
  const uploads = join(cwd, '.dsh-go', 'uploads');
  return { cwd, uploads, hub, put: (message = {}) => run(ops, { op: 'put-file', key: 'codex/same', ...message }) };
}

for (const [name, Hub, commands, run] of [['host', HostHub, hostCommands, hostRun], ['bridge', BridgeHub, bridgeCommands, bridgeRun]]) {
  test(`${name}: read-only agent files are scoped to the selected live instance and its workspace`, async t => {
    const { cwd, hub } = await fixture(t, Hub, commands, run);
    const key = 'codex/same', view = await hub.view(key);
    assert.equal(view.workspaceFiles, true);
    const ops = commands(hub);
    const request = (method, path, extra) => run(ops, { op: 'workspace-file', key, instanceId: view.instanceId, method, path, ...extra });
    mkdirSync(join(cwd, 'docs'));
    writeFileSync(join(cwd, 'docs', 'report.pdf'), 'abcdef');
    writeFileSync(join(cwd, 'readme.md'), 'one\ntwo\nthree');
    writeFileSync(join(cwd, '.env'), 'private');
    writeFileSync(join(cwd, 'secret.pem'), 'private');
    writeFileSync(join(cwd, '..', 'other.pdf'), 'private');
    symlinkSync(join(cwd, '..'), join(cwd, 'escape'), 'junction');
    const listed = ok(await request('list', '.')).entries;
    assert.deepEqual(listed.map(e => e.name).sort(), ['docs', 'readme.md']);
    const note = listed.find(e => e.name === 'readme.md');
    assert.equal(note.size, 13);
    assert.ok(Number.isInteger(note.mtimeMs));
    assert.deepEqual(ok(await request('search', '', { query: 'report' })), [{ path: 'docs/report.pdf', kind: 'file' }]);
    const meta = ok(await request('stat', join(cwd, 'docs', 'report.pdf')));
    assert.equal(meta.bytes, 6);
    assert.equal(meta.version.split(':').length, 5);
    const chunk = ok(await request('readBytes', 'docs/report.pdf', { range: { offset: 2, length: 2 } }));
    assert.equal(chunk.version, meta.version);
    assert.equal(chunk.data, b64('cd'));
    assert.equal(chunk.eof, false);
    assert.equal(ok(await request('read', 'readme.md', { range: { offset: 2, limit: 1 } })).text, 'two');
    for (const path of ['../other.pdf', 'escape/other.pdf', '.env', 'secret.pem', 'https://example.org/doc.pdf']) {
      fails(await request('stat', path), 'workspace-file/outside-workspace');
    }
    fails(await request('stat', 'readme.md', { instanceId: 'previous' }), 'not-live');
    fails(await request('stat', 'readme.md', { key: 'other/same' }), 'not-live');
    fails(await request('write', 'readme.md'), 'bad-request');
    fails(await request('readBytes', 'readme.md', { range: { offset: -1, length: 2 } }), 'bad-request');
  });

  test(`${name}: workspace folders and timestamped files stay on their live host`, async t => {
    const { cwd, hub } = await fixture(t, Hub, commands, run);
    const view = await hub.view('codex/same'), ops = commands(hub);
    const request = (method, path) => run(ops, {
      op: 'workspace-file', key: 'codex/same', instanceId: view.instanceId, method, path, range: { offset: 1, limit: 1 },
    });
    mkdirSync(join(cwd, 'out'));
    fails(await request('read', 'out'), 'workspace-file/is-directory');
    fails(await request('read', 'file:///out'), 'workspace-file/outside-workspace');
    fails(await request('read', 'https://example.org/out'), 'workspace-file/outside-workspace');
    if (process.platform === 'win32') {
      fails(await request('stat', 'out/report.txt:stream'), 'workspace-file/outside-workspace');
    } else {
      const name = 'report-16:30.txt', full = join(cwd, 'out', name);
      writeFileSync(full, 'timestamp');
      assert.deepEqual(ok(await request('list', 'out')).entries.map(e => e.name), [name]);
      assert.equal(ok(await request('stat', full)).bytes, 9);
      assert.equal(ok(await request('read', 'out/' + name)).text, 'timestamp');
      fails(await request('read', 'out/../.env:16'), 'workspace-file/outside-workspace');
    }
  });

  test(`${name}: a file lands in the session folder's uploads, kept out of git; a second of its name is numbered`, async t => {
    const f = await fixture(t, Hub, commands, run);
    const first = ok(await f.put({ name: 'notes.txt', data: b64('one') }));
    assert.equal(first.path, join(f.uploads, 'notes.txt'));
    assert.equal(readFileSync(first.path, 'utf8'), 'one');
    assert.equal(readFileSync(join(f.cwd, '.dsh-go', '.gitignore'), 'utf8'), '*\n');
    assert.equal(ok(await f.put({ name: 'notes.txt', data: b64('two') })).path, join(f.uploads, 'notes-2.txt'));
    assert.equal(readFileSync(first.path, 'utf8'), 'one');
  });

  test(`${name}: a sent file can be read again, and nothing else under .dsh-go`, async t => {
    const f = await fixture(t, Hub, commands, run);
    const view = await f.hub.view('codex/same'), ops = commands(f.hub);
    const request = (method, path) => run(ops, {
      op: 'workspace-file', key: 'codex/same', instanceId: view.instanceId, method, path, range: { offset: 1, limit: 9 },
    });
    const { path } = ok(await f.put({ name: 'notes.txt', data: b64('one') }));
    assert.equal(ok(await request('read', path)).text, 'one');
    const key = ok(await f.put({ name: 'secret.pem', data: b64('x') })).path;
    mkdirSync(join(f.uploads, 'deep'));
    writeFileSync(join(f.uploads, 'deep', 'a.txt'), 'x');
    for (const other of [key, f.uploads, join(f.cwd, '.dsh-go', '.gitignore'), join(f.uploads, 'deep', 'a.txt')]) {
      fails(await request('stat', other), 'workspace-file/outside-workspace');
    }
    assert.deepEqual(ok(await request('list', '.')).entries, []);
  });

  test(`${name}: a name is never a path`, async t => {
    const f = await fixture(t, Hub, commands, run);
    assert.equal(ok(await f.put({ name: '../../escape/../evil.sh', data: b64('x') })).path, join(f.uploads, 'evil.sh'));
    assert.equal(ok(await f.put({ name: 'C:\\Users\\me\\report.pdf', data: b64('x') })).path, join(f.uploads, 'report.pdf'));
    for (const name of ['..', '/', 'a/..', '', 42]) fails(await f.put({ name, data: b64('x') }), 'bad-request');
    fails(await f.put({ name: 'a.txt' }), 'bad-request');
    assert.deepEqual(readdirSync(f.uploads).sort(), ['evil.sh', 'report.pdf']);
    assert.deepEqual(readdirSync(f.cwd), ['.dsh-go']);
  });

  test(`${name}: chunks join in order and only the last one publishes the file`, async t => {
    const f = await fixture(t, Hub, commands, run);
    const { upload } = ok(await f.put({ name: 'big.bin', data: b64('abc'), more: true }));
    assert.equal(existsSync(join(f.uploads, 'big.bin')), false);
    assert.deepEqual(ok(await f.put({ name: 'big.bin', data: b64('def'), upload, more: true })), { upload });
    assert.equal(ok(await f.put({ name: 'big.bin', data: b64('g'), upload })).path, join(f.uploads, 'big.bin'));
    assert.equal(readFileSync(join(f.uploads, 'big.bin'), 'utf8'), 'abcdefg');
    fails(await f.put({ name: 'big.bin', data: b64('h'), upload }), 'not-found');
    assert.deepEqual(readdirSync(f.uploads), ['big.bin']);
  });

  test(`${name}: closing the session drops an upload that never finished`, async t => {
    const f = await fixture(t, Hub, commands, run);
    ok(await f.put({ name: 'half.bin', data: b64('x'), more: true }));
    assert.equal(readdirSync(f.uploads).length, 1);
    await f.hub.dispose();
    assert.deepEqual(readdirSync(f.uploads), []);
    fails(await f.put({ name: 'late.txt', data: b64('x') }), 'not-live');
  });

  test(`${name}: failed file publication stays cleanup-owned without accepting another chunk`, {
    // This real I/O fixture relies on Linux's UTF-8 file-name byte limit.
    skip: process.platform !== 'linux',
  }, async t => {
    const f = await fixture(t, Hub, commands, run);
    const fileName = `${'文'.repeat(86)}.txt`; // 90 characters pass the API; 262 bytes cannot be renamed here.
    const { upload } = ok(await f.put({ name: fileName, data: b64('first'), more: true }));
    const final = await f.put({ name: fileName, data: b64('last'), upload });
    fails(final, 'failed');
    assert.match(final.error.message, /ENAMETOOLONG/);
    const part = () => readdirSync(f.uploads).filter(file => file.endsWith('.part')).map(file => readFileSync(join(f.uploads, file), 'utf8'));
    assert.deepEqual(part(), ['firstlast']);
    fails(await f.put({ name: fileName, data: b64('again'), upload, more: true }), 'not-found');
    assert.deepEqual(part(), ['firstlast'], 'a finished upload cannot append the final data twice');
    await f.hub.dispose();
    assert.deepEqual(readdirSync(f.uploads), []);
  });
}
