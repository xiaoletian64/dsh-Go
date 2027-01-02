// SPDX-License-Identifier: MIT

// Real pinned DSH authorization and pi-ai device flow. All HTTP replies are
// fixtures and the credential store is in memory. No account or browser needed.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { setTimeout as delay } from 'node:timers/promises'
import { loadLlmPackage, mountPiAi } from '../../../runtime/tools/llm-protocol-fixture.mjs'
import { AuthBridge } from '../../assets/engine/auth/bridge.mjs'

test('#607 #461 the pinned xAI device flow commits a grant, declares a route and signs out', async t => {
  const { Context } = await loadLlmPackage('@deepseek-ai/cordis')
  const { AuthorizationService } = await loadLlmPackage('@deepseek-ai/dsh-authorization')
  const { CredentialProvider } = await loadLlmPackage('@deepseek-ai/dsh-credentials')
  const records = new Map()
  class MemoryCredentials extends CredentialProvider {
    async readRecord(key) { return records.get(key) }
    async describeRecord(key) { return { configured: records.has(key) } }
    async modifyRecord(key, write) {
      records.set(key, await write(records.get(key)))
      this.notifyRecordUpdated(key)
      return records.get(key)
    }
    async deleteRecord(key) { records.delete(key) }
  }
  const ctx = new Context()
  t.after(() => ctx.fiber.dispose())
  await ctx.plugin(MemoryCredentials)
  await ctx.plugin(AuthorizationService)
  await mountPiAi(ctx)
  const profiles = { providers: {} }
  const settings = {
    describe: () => [{ ns: 'llm-pi-ai', value: profiles, user: profiles }],
    async mutate(_ns, [op]) {
      const [, id] = op.path
      if (op.op === 'set') profiles.providers[id] = op.value
      else delete profiles.providers[id]
    },
  }
  const calls = []
  const release = Promise.withResolvers()
  t.mock.method(globalThis, 'fetch', async url => {
    calls.push(new URL(url).pathname)
    if (calls.length === 1) return Response.json({
      verification_uri: 'https://example.invalid/verify',
      verification_uri_complete: 'https://example.invalid/verify?code=private-fixture',
      device_code: 'private-device', user_code: 'private-display', interval: 0.01, expires_in: 60,
    })
    await release.promise
    return Response.json({ access_token: 'private-access', refresh_token: 'private-refresh', expires_in: 3600 })
  })
  const logs = []
  const bridge = new AuthBridge({ get: name => name === 'settings' ? settings : ctx.get(name), log: line => logs.push(line) })
  t.after(() => bridge.dispose())
  const status = async () => (await bridge.list()).providers.find(p => p.id === 'xai')
  assert.deepEqual(await status(), { id: 'xai', displayName: 'Grok', signedIn: false })
  const { attemptId } = await bridge.begin('xai')
  async function waitFor(phase) {
    for (let i = 0; i < 250; i++) {
      const step = bridge.poll(attemptId)
      if (step.phase === phase) return step
      assert.notEqual(step.phase, 'failed', step.error)
      await delay(10)
    }
    assert.fail('Expected phase ' + phase)
  }
  const step = await waitFor('device')
  assert.equal(step.userCode, 'private-display')
  assert.equal(step.url, 'https://example.invalid/verify?code=private-fixture')
  release.resolve()
  await waitFor('done')
  assert.equal((await status()).signedIn, true)
  assert.deepEqual(profiles.providers.xai, { displayName: 'Grok' })
  assert.equal(records.get('llm-pi-ai/xai').kind, 'grant')
  assert.equal((await bridge.usage('xai')).status, 'unsupported')
  assert.deepEqual(calls, ['/oauth2/device/code', '/oauth2/token'])
  await bridge.signOut('xai')
  assert.equal((await status()).signedIn, false)
  assert.equal(records.size, 0)
  assert.equal(profiles.providers.xai, undefined)
  assert.doesNotMatch(logs.join(' '), /private-/)
})
