// Loopback counterpart of packages/dsh_client/tool/agent_history_live.dart.
// The ACP adapter alone is synthetic. The WebSocket, hub and feed are real.
import { createServer } from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const base = process.argv[2] === 'bridge' ? '../../bridge/dsh-go-bridge' : '../../agent-host';
const { AgentHub } = await import(`${base}/lib/agents/hub.js`);
const { AGENTS_CHANNEL_PATH, createAgentRoutes } = await import(`${base}/lib/agents/routes.js`);
const root = mkdtempSync(join(tmpdir(), 'agent-history-'));
let emit;
const session = {
  ref: { backendId: 'acp:sample', sessionId: 'chat' }, cwd: root, status: 'idle', capabilities: {},
  subscribe(listener) { emit = listener; return () => {}; },
  async history() {
    const events = [{ type: 'session.ready', mode: 'plan' }];
    for (let turn = 1; turn <= 67; turn++) {
      events.push(
        { type: 'turn.start', turn },
        { type: 'user.message', id: String(turn), text: String(turn), turn, seq: turn },
        // Each large turn spans multiple frames and exceeds a unary reply.
        ...(process.argv[3] === 'large' && (turn === 37 || turn === 67)
          ? Array.from({ length: 72 }, (_, part) => ({
            type: 'tool.output', turn, part, callId: 'build-' + turn, text: 'x'.repeat(65536),
          })) : []),
        { type: 'turn.end', turn, cost: { amount: turn, currency: 'USD', source: 'reported' } },
      );
    }
    return events;
  },
  async submit(input) {
    this.status = 'running';
    emit([
      { type: 'turn.start', turn: 68 },
      { type: 'user.message', id: input.clientMessageId, text: input.text, turn: 68, seq: 68 },
    ]);
    return { accepted: true };
  },
  async cancel() {
    this.status = 'idle';
    emit([{ type: 'turn.end', turn: 68 }]);
    return { outcome: 'confirmed', stillQueued: [] };
  },
  async dispose() { this.status = 'disposed'; },
};
const backend = id => ({ id, descriptor: { label: id }, detect: async () => ({ installed: true }), open: async () => session });
const hub = new AgentHub({ dataRoot: root, load: async () => ({
  claudeBackend: backend('claude'), codexBackend: backend('codex'),
  ACP_PRESETS: [{ key: 'sample' }], createAcpBackend: spec => backend(`acp:${spec.key}`),
}) });
const routes = createAgentRoutes({ getHub: () => hub });
const server = createServer();
server.on('upgrade', routes.upgrade);
server.listen(0, '127.0.0.1', () => console.log(`ws://127.0.0.1:${server.address().port}${AGENTS_CHANNEL_PATH}`));
process.stdin.once('end', async () => {
  routes.dispose();
  server.close();
  await hub.dispose();
  rmSync(root, { force: true, recursive: true });
});
process.stdin.resume();
