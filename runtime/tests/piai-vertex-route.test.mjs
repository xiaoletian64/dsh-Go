// Custom Vertex Express route through the actual DSH adapter. The only
// endpoint is a loopback stand-in, including the second, signed tool turn.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:http';
import test from 'node:test';

const prefix = process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX;
test('Vertex Express carries the project URL, API key and original tool signature on replay', {
  skip: !prefix && 'prepared DSH prefix required',
}, async t => {
  const { mountPiAi, loadLlmPackage } = await import('../tools/llm-protocol-fixture.mjs');
  const { Context } = await loadLlmPackage('@deepseek-ai/cordis');
  const { createUserMessage, createAssistantMessage, createToolResultMessage } = await loadLlmPackage('@deepseek-ai/dsh-llm');
  const provider = 'custom-vertex', model = 'gemini-3-pro-preview';
  const signature = 'Zml4dHVyZQ==';
  const calls = [];
  const server = createServer(async (req, res) => {
    const body = JSON.parse(Buffer.concat(await Array.fromAsync(req)).toString());
    calls.push({ url: req.url, headers: req.headers, body });
    const parts = calls.length === 1
      ? [{ functionCall: { name: 'lookup', args: {} }, thoughtSignature: signature }]
      : [{ text: 'complete' }];
    const frame = { candidates: [{ index: 0, content: { role: 'model', parts }, finishReason: 'STOP' }],
      usageMetadata: { promptTokenCount: 20, candidatesTokenCount: 4, totalTokenCount: 24 } };
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    res.end('data: ' + JSON.stringify(frame) + '\n\n');
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(async () => { server.closeAllConnections(); await new Promise(done => server.close(done)); });
  const key = 'DSH_TEST_VERTEX_EXPRESS_KEY';
  const previous = process.env[key];
  process.env[key] = 'synthetic';
  t.after(() => { if (previous === undefined) delete process.env[key]; else process.env[key] = previous; });
  const ctx = new Context();
  t.after(() => ctx.fiber.dispose());
  const base = '/v1beta1/projects/example/locations/global';
  await mountPiAi(ctx, { [provider]: {
    api: 'google-vertex', baseURL: 'http://127.0.0.1:' + server.address().port + base, apiKeyEnv: key,
    models: [{ id: model, contextWindow: 65536, maxTokens: 1024 }],
  } });
  const tools = [{ name: 'lookup', description: 'Look up an item', parameters: { type: 'object', properties: {} } }];
  const messages = [createUserMessage({ source: { kind: 'user' }, content: [{ type: 'text', text: 'Look it up.' }] })];
  const invoke = () => Array.fromAsync(ctx.llm.stream({ provider, model, tools, messages }));
  const first = await invoke();
  const finish = first.at(-1);
  assert.equal(finish.reason.kind, 'tool-calls');
  const call = first.find(chunk => chunk.type === 'block-end' && chunk.block.type === 'tool-call').block;
  messages.push(
    createAssistantMessage({ source: { provider, model, replayState: finish.replayState }, content: [call] }),
    createToolResultMessage({ callId: call.id, isError: false, content: [{ type: 'text', text: 'found' }] }),
  );
  const second = await invoke();
  assert.equal(second.at(-1).reason.kind, 'stop');
  assert.equal(calls.length, 2);
  for (const req of calls) {
    assert.equal(req.url, base + '/publishers/google/models/' + model + ':streamGenerateContent?alt=sse');
    assert.equal(req.headers['x-goog-api-key'], 'synthetic');
    assert.equal(req.headers.authorization, undefined);
  }
  const parts = calls[1].body.contents.flatMap(turn => turn.parts);
  assert.equal(parts.find(part => part.functionCall).thoughtSignature, signature);
  assert.equal(parts.find(part => part.functionResponse).functionResponse.name, 'lookup');
});
