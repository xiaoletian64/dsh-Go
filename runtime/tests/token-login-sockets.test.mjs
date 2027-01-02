import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { Agent, get } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createHostAuthFixture } from './ohos/host-auth-fixture.mjs';

function read(url, agent, cookie) {
  return new Promise((resolve, reject) => {
    get(url, { agent, headers: cookie ? { cookie } : {} }, res => {
      res.on('error', reject).on('end', () => resolve(res)).resume();
    }).on('error', reject);
  });
}

test('browser logins share a close listener but keep independent Peer and socket lifetimes', async t => {
  const directory = await mkdtemp(join(tmpdir(), 'login-sockets-'));
  const agent = new Agent({ keepAlive: true, maxSockets: 1 });
  const other = new Agent({ keepAlive: true, maxSockets: 1 });
  const peers = [], sockets = [];
  const server = await createHostAuthFixture({
    directory, prefix: process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX,
    registerRoutes(ctx) {
      ctx.webServer.register({ kind: 'exact', path: '/test', handler(req, res, peer) {
        peers.push(peer);
        sockets.push(req.socket);
        res.end();
      } });
    },
  });
  t.after(async () => {
    agent.destroy();
    other.destroy();
    await server.close();
    await rm(directory, { recursive: true, force: true });
  });

  const visit = async (agent, cookie) => {
    const result = await read(server.origin + '/test', agent, cookie);
    assert.equal(result.statusCode, 200);
  };
  let first, held;
  for (let i = 0; i < 13; i++) {
    const login = await read(server.entryUrl, agent);
    assert.equal(login.statusCode, 303);
    const cookie = login.headers['set-cookie'].map(v => v.split(';', 1)[0]).join('; ');
    await visit(agent, cookie);
    first ??= cookie;
    held ??= sockets[0].listenerCount('close');
  }
  assert.equal(new Set(peers).size, 13);
  assert.equal(new Set(sockets).size, 1);
  const socket = sockets[0];
  assert.equal(socket.listenerCount('close'), held);
  await visit(other, first);
  assert.equal(peers.at(-1), peers[0]);
  assert.notEqual(sockets.at(-1), socket);
  await peers[1].dispose();
  assert.equal(socket.listenerCount('close'), held);

  const closed = once(socket, 'close');
  agent.destroy();
  await closed;
  assert.ok(peers.slice(1, 13).every(peer => peer.signal.aborted));
  assert.equal(peers[0].signal.aborted, false);
  const last = sockets.at(-1);
  const before = last.listenerCount('close');
  await peers[0].dispose();
  assert.equal(last.listenerCount('close'), before - 1);
});
