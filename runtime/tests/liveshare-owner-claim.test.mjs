// Exercise the published owner's atomic claim/release path with synthetic PID visibility.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { registerHooks, syncBuiltinESMExports } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';

const file = pathToFileURL(join(process.env.DSH_PREFIX,
  'node_modules/@deepseek-ai/dsh-experimental-liveshare/lib/index.js'));
const hooks = registerHooks({ load(url, context, next) {
  const loaded = next(url, context);
  return url === file.href
    ? { ...loaded, source: Buffer.from(loaded.source).toString() + '\nexport { claimOwnerHost };' }
    : loaded;
}});
const { claimOwnerHost } = await import(file).finally(() => hooks.deregister());

for (const [guest, kill, stat, reclaim] of [
  [true, 'EPERM', 'ENOENT', true],
  [true, 'EPERM', 'ESRCH', true],
  [true, 'EPERM', 'EACCES', false],
  [true, 'EPERM', 'present', false],
  [true, 'ESRCH', 'unused', true],
  [true, 'alive', 'unused', false],
  [false, 'EPERM', 'unused', false],
]) test(`LiveShare owner under ${guest ? 'PRoot' : 'host'}: kill ${kill}, proc ${stat}`, t => {
  const root = fs.mkdtempSync(join(tmpdir(), 'owner-claim-'));
  const path = join(root, 'owner-host.json');
  const pid = process.pid + 1, previous = JSON.stringify({ hostId: 'earlier', pid });
  fs.writeFileSync(path, previous);
  const marker = process.env.DSH_GO_RUNTIME_ROOT;
  if (guest) process.env.DSH_GO_RUNTIME_ROOT = '/synthetic/rootfs';
  else delete process.env.DSH_GO_RUNTIME_ROOT;
  const fail = code => { throw Object.assign(Error(code), { code }); };
  const read = fs.readFileSync;
  let probed = false;
  t.mock.method(process, 'kill', (target, signal) => {
    assert.equal(target, pid);
    assert.equal(signal, 0);
    return kill === 'alive' || fail(kill);
  });
  const proc = t.mock.method(fs, 'readFileSync', (path, ...args) => {
    if (path !== `/proc/${pid}/stat`) return read(path, ...args);
    probed = true;
    return stat === 'present' ? 'running' : fail(stat);
  });
  syncBuiltinESMExports();
  try {
    if (reclaim) {
      const owner = claimOwnerHost(root);
      assert.equal(owner.holds(), true);
      owner.release();
      assert.equal(fs.existsSync(path), false);
    } else {
      assert.throws(() => claimOwnerHost(root), { name: 'OwnerHostClaimHeldError', holderPid: pid });
      assert.equal(fs.readFileSync(path, 'utf8'), previous);
    }
    assert.equal(probed, stat !== 'unused');
  } finally {
    proc.mock.restore();
    syncBuiltinESMExports();
    if (marker === undefined) delete process.env.DSH_GO_RUNTIME_ROOT;
    else process.env.DSH_GO_RUNTIME_ROOT = marker;
    fs.rmSync(root, { recursive: true, force: true });
  }
});
