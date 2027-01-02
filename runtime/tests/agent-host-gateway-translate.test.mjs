// Unit tests for four-protocol request, response, and SSE stream translation.
//   node --test runtime/tests/agent-host-gateway-translate.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  TranslateError,
  createLruCache,
  createSseParser,
  createStreamTranslator,
  estimateAnthropicInputTokens,
  sanitizeGeminiSchema,
  translateRequest,
  translateResponse,
} from '../agent-host/lib/agents/gateway-translate.js';

function parseSseFrames(raw) {
  const frames = [];
  const parser = createSseParser(f => frames.push(f));
  parser.push(raw);
  parser.flush();
  return frames;
}

function runFragmentedStream(fromProtocol, toProtocol, rawSse, opts = {}, chunkSize = 7) {
  const translator = createStreamTranslator(fromProtocol, toProtocol, opts);
  const out = [];
  for (let i = 0; i < rawSse.length; i += chunkSize) {
    out.push(...translator.push(rawSse.slice(i, i + chunkSize)).frames);
  }
  out.push(...translator.finish().frames);
  return parseSseFrames(out.join(''));
}

test('Responses -> OpenAI Chat / Anthropic / Gemini request mapping covers tools, images, reasoning, and stripping', () => {
  const responsesReq = {
    model: 'gpt-5.4',
    instructions: 'You are concise.',
    store: false,
    include: ['reasoning.encrypted_content'],
    prompt_cache_key: 'cache-1',
    truncation: 'auto',
    max_output_tokens: 1024,
    temperature: 0.4,
    reasoning: { effort: 'high' },
    parallel_tool_calls: false,
    input: [
      { type: 'message', role: 'developer', content: 'Follow strict JSON.' },
      {
        type: 'message',
        role: 'user',
        content: [
          { type: 'input_text', text: 'Inspect this image and call tools.' },
          { type: 'input_image', image_url: 'data:image/png;base64,AAAA' },
        ],
      },
      { type: 'reasoning', summary: [{ type: 'summary_text', text: 'secret thought' }], encrypted_content: 'enc_blob_xyz' },
      { type: 'function_call', call_id: 'call_1', name: 'read_file', arguments: '{"path":"a.txt"}' },
      { type: 'function_call', call_id: 'call_2', name: 'list_dir', arguments: '{"dir":"."}' },
      { type: 'function_call_output', call_id: 'call_1', output: 'hello world' },
      { type: 'function_call_output', call_id: 'call_2', output: 'a.txt\nb.txt' },
    ],
    tools: [
      {
        type: 'function',
        name: 'read_file',
        description: 'Read a file',
        parameters: {
          $schema: 'https://json-schema.org/draft/2020-12/schema',
          type: 'object',
          additionalProperties: false,
          properties: {
            path: { type: ['string', 'null'], default: 'README.md' },
            mode: { const: 'utf8' },
          },
          required: ['path', 'missing_field'],
        },
      },
      { type: 'web_search', search_context_size: 'medium' },
      { type: 'custom', name: 'internal_patch' },
    ],
    tool_choice: { type: 'function', name: 'read_file' },
    stream: true,
  };

  // 1) To OpenAI Chat Completions
  const chat = translateRequest('responses', 'openai', responsesReq, { model: 'deepseek-chat' }).body;
  assert.equal(chat.model, 'deepseek-chat');
  assert.equal(chat.store, undefined);
  assert.equal(chat.include, undefined);
  assert.equal(chat.prompt_cache_key, undefined);
  assert.equal(chat.truncation, undefined);
  assert.equal(chat.reasoning_effort, undefined); // only forwarded with passReasoningEffort
  assert.deepEqual(chat.stream_options, { include_usage: true });
  assert.equal(chat.max_completion_tokens, 1024);
  assert.equal(chat.parallel_tool_calls, false);
  assert.deepEqual(chat.tools.map(t => t.function.name), ['read_file', 'internal_patch']);
  assert.equal(chat.tools[0].function.name, 'read_file');
  assert.deepEqual(chat.tool_choice, { type: 'function', function: { name: 'read_file' } });
  assert.equal(chat.messages[0].role, 'system');
  assert.match(chat.messages[0].content, /You are concise\./);
  assert.match(chat.messages[0].content, /Follow strict JSON\./);
  assert.equal(chat.messages[2].role, 'assistant');
  assert.equal(chat.messages[2].tool_calls.length, 2);
  assert.equal(chat.messages[3].role, 'tool');
  assert.equal(chat.messages[3].tool_call_id, 'call_1');
  assert.equal(chat.messages[4].role, 'tool');
  assert.equal(chat.messages[4].tool_call_id, 'call_2');
  assert.equal(JSON.stringify(chat).includes('enc_blob_xyz'), false);

  const chatWithReasoning = translateRequest('responses', 'openai', responsesReq, {
    model: 'o3',
    passReasoningEffort: true,
    omitStreamOptions: true,
    legacyMaxTokens: true,
  }).body;
  assert.equal(chatWithReasoning.reasoning_effort, 'high');
  assert.equal(chatWithReasoning.stream_options, undefined);
  assert.equal(chatWithReasoning.max_tokens, 1024);

  // 2) To Anthropic Messages
  const anth = translateRequest('responses', 'anthropic', responsesReq, { model: 'claude-sonnet-4-6' }).body;
  assert.equal(anth.model, 'claude-sonnet-4-6');
  assert.match(anth.system, /You are concise\./);
  assert.match(anth.system, /Follow strict JSON\./);
  assert.deepEqual(anth.thinking, { type: 'enabled', budget_tokens: 16384 });
  assert.ok(anth.max_tokens > 16384, 'Anthropic max_tokens must exceed thinking budget_tokens');
  assert.equal(anth.temperature, undefined, 'temperature must be stripped when thinking is enabled');
  assert.deepEqual(anth.tool_choice, { type: 'tool', name: 'read_file', disable_parallel_tool_use: true });
  assert.deepEqual(anth.tools.map(t => t.name), ['read_file', 'internal_patch']);
  assert.equal(anth.messages[0].content[1].source.type, 'base64');
  assert.equal(anth.messages[1].role, 'assistant');
  assert.equal(anth.messages[1].content.length, 2);
  assert.deepEqual(anth.messages[1].content[0].input, { path: 'a.txt' });
  // Consecutive tool results merged into a single user message.
  assert.equal(anth.messages[2].role, 'user');
  assert.equal(anth.messages[2].content.length, 2);
  assert.equal(anth.messages[2].content[0].type, 'tool_result');
  assert.equal(anth.messages[2].content[1].tool_use_id, 'call_2');

  // 3) To Gemini
  const gem = translateRequest('responses', 'gemini', responsesReq, { model: 'gemini-2.5-pro' }).body;
  assert.match(gem.systemInstruction.parts[0].text, /Follow strict JSON\./);
  assert.deepEqual(gem.generationConfig.thinkingConfig, { thinkingBudget: 16384, includeThoughts: true });
  assert.deepEqual(gem.toolConfig, { functionCallingConfig: { mode: 'ANY', allowedFunctionNames: ['read_file'] } });
  const decl = gem.tools[0].functionDeclarations[0];
  assert.equal(decl.parameters.$schema, undefined);
  assert.equal(decl.parameters.additionalProperties, undefined);
  assert.equal(decl.parameters.properties.path.type, 'string');
  assert.equal(decl.parameters.properties.path.nullable, true);
  assert.equal(decl.parameters.properties.path.default, undefined);
  assert.deepEqual(decl.parameters.properties.mode.enum, ['utf8']);
  assert.deepEqual(decl.parameters.required, ['path']);
  // functionResponse must reverse-lookup call_id -> function name and wrap response as JSON object.
  const frParts = gem.contents[2].parts;
  assert.equal(frParts[0].functionResponse.name, 'read_file');
  assert.deepEqual(frParts[0].functionResponse.response, { result: 'hello world' });
  assert.equal(frParts[1].functionResponse.name, 'list_dir');
});

test('Responses previous_response_id expands from LRU cache and throws 400 on cache miss', () => {
  const responseStore = createLruCache(10);
  responseStore.set('resp_turn1', {
    instructions: 'Be brief.',
    items: [
      { type: 'message', role: 'user', content: 'What is 2+2?' },
      { type: 'function_call', call_id: 'call_calc', name: 'calc', arguments: '{"expr":"2+2"}' },
    ],
  });

  const { body: gem } = translateRequest('responses', 'gemini', {
    model: 'gpt-5',
    previous_response_id: 'resp_turn1',
    input: [{ type: 'function_call_output', call_id: 'call_calc', output: '4' }],
  }, { model: 'gemini-2.5-pro', responseStore });

  assert.equal(gem.systemInstruction.parts[0].text, 'Be brief.');
  assert.equal(gem.contents.length, 3);
  assert.equal(gem.contents[2].parts[0].functionResponse.name, 'calc');
  assert.deepEqual(gem.contents[2].parts[0].functionResponse.response, { result: '4' });

  assert.throws(
    () => translateRequest('responses', 'openai', {
      model: 'gpt-5',
      previous_response_id: 'resp_missing',
      input: 'hello',
    }, { responseStore }),
    err => err instanceof TranslateError && err.status === 400 && err.code === 'previous_response_not_found',
  );
});

test('Anthropic -> OpenAI Chat / Responses / Gemini strips cache_control, thinking signatures, and splits mixed tool_result', () => {
  const anthReq = {
    model: 'claude-sonnet-4-6',
    max_tokens: 4096,
    system: [
      { type: 'text', text: 'System prompt.', cache_control: { type: 'ephemeral' } },
    ],
    messages: [
      { role: 'user', content: [{ type: 'text', text: 'Run bash', cache_control: { type: 'ephemeral' } }] },
      {
        role: 'assistant',
        content: [
          { type: 'thinking', thinking: 'hmm', signature: 'anth_sig_secret' },
          { type: 'redacted_thinking', data: 'opaque' },
          { type: 'tool_use', id: 'toolu_1', name: 'bash', input: { cmd: 'ls' } },
        ],
      },
      {
        role: 'user',
        content: [
          { type: 'tool_result', tool_use_id: 'toolu_1', content: 'permission denied', is_error: true },
          { type: 'text', text: 'Try another command' },
        ],
      },
    ],
    tools: [
      { name: 'bash', description: 'Run command', input_schema: { type: 'object', properties: { cmd: { type: 'string' } } } },
      { type: 'web_search_20250305', name: 'web_search' }, // server tool without input_schema
    ],
    tool_choice: { type: 'any', disable_parallel_tool_use: true },
    stream: true,
  };

  const chat = translateRequest('anthropic', 'openai', anthReq, { model: 'gpt-4o' }).body;
  assert.equal(JSON.stringify(chat).includes('cache_control'), false);
  assert.equal(JSON.stringify(chat).includes('anth_sig_secret'), false);
  assert.equal(chat.tools.length, 1);
  assert.equal(chat.tool_choice, 'required');
  assert.equal(chat.parallel_tool_calls, false);
  // Mixed user turn splits into role:tool ([Error] prefix) + role:user
  assert.equal(chat.messages[3].role, 'tool');
  assert.equal(chat.messages[3].tool_call_id, 'toolu_1');
  assert.equal(chat.messages[3].content, '[Error] permission denied');
  assert.equal(chat.messages[4].role, 'user');
  assert.equal(chat.messages[4].content, 'Try another command');

  const gem = translateRequest('anthropic', 'gemini', anthReq, { model: 'gemini-2.5-pro' }).body;
  assert.equal(gem.contents[2].parts[0].functionResponse.name, 'bash');
  assert.deepEqual(gem.contents[2].parts[0].functionResponse.response, { error: 'permission denied' });
  assert.equal(gem.contents[2].parts[1].text, 'Try another command');

  const resp = translateRequest('anthropic', 'responses', anthReq, { model: 'gpt-5.4' }).body;
  assert.equal(resp.instructions, 'System prompt.');
  assert.equal(resp.tool_choice, 'required');
  assert.equal(resp.input.some(i => i.type === 'function_call' && i.call_id === 'toolu_1'), true);
  assert.equal(resp.input.some(i => i.type === 'function_call_output' && i.output === '[Error] permission denied'), true);
});

test('Gemini thinking levels reach Responses and opted-in Chat routes only as supported efforts', () => {
  const request = thinkingConfig => ({
    contents: [{ role: 'user', parts: [{ text: 'Explain' }] }],
    generationConfig: { thinkingConfig },
  });
  for (const effort of ['minimal', 'low', 'medium', 'high']) {
    const body = request({ thinkingLevel: effort.toUpperCase() });
    assert.deepEqual(translateRequest('gemini', 'responses', body).body.reasoning, { effort });
    assert.equal(translateRequest('gemini', 'openai', body, { passReasoningEffort: true }).body.reasoning_effort, effort);
    assert.equal(translateRequest('gemini', 'openai', body).body.reasoning_effort, undefined);
  }
  const snake = { generation_config: { thinking_config: { thinking_level: 'medium' } } };
  assert.deepEqual(translateRequest('gemini', 'responses', snake).body.reasoning, { effort: 'medium' });
  assert.equal(translateRequest('gemini', 'responses', request({ thinkingLevel: 'AUTO' })).body.reasoning, undefined);
  const budget = request({ thinkingBudget: 2048, thinkingLevel: 'HIGH' });
  assert.deepEqual(translateRequest('gemini', 'responses', budget).body.reasoning, { effort: 'low' });
});

test('Gemini functionResponse from either model or user reaches each tool result encoder', () => {
  for (const role of ['model', 'user']) {
    const input = { contents: [
      { role: 'user', parts: [{ text: 'Read once' }] },
      { role: 'model', parts: [{ functionCall: { id: 'c1', name: 'read_file', args: {} } }] },
      { role, parts: [{ functionResponse: { id: 'c1', name: 'read_file', response: { output: 'MARKER_OK' } } }] },
    ] };
    const chat = translateRequest('gemini', 'openai', input).body;
    assert.deepEqual(chat.messages.map(m => m.role), ['user', 'assistant', 'tool']);
    assert.deepEqual(chat.messages[2], { role: 'tool', tool_call_id: 'c1', content: '{"output":"MARKER_OK"}' });
    const messages = translateRequest('gemini', 'anthropic', input).body.messages;
    assert.equal(messages.at(-1).role, 'user');
    assert.equal(messages.at(-1).content[0].tool_use_id, 'c1');
    const responses = translateRequest('gemini', 'responses', input).body;
    assert.deepEqual(responses.input.at(-1), { type: 'function_call_output', call_id: 'c1', output: '{"output":"MARKER_OK"}' });
  }
});

test('Gemini mixed model parts keep the call, paired results and following assistant text in order', () => {
  const input = { contents: [{ role: 'model', parts: [
    { functionCall: { id: 'one', name: 'read', args: {} } },
    { functionCall: { id: 'two', name: 'read', args: {} } },
    { functionResponse: { id: 'one', name: 'read', response: { result: 'ok' } } },
    { functionResponse: { name: 'read', response: { error: 'missing' } } },
    { text: 'One file found' },
  ] }] };
  const { messages } = translateRequest('gemini', 'openai', input).body;
  assert.deepEqual(messages.map(m => m.role), ['assistant', 'tool', 'tool', 'assistant']);
  assert.deepEqual(messages.slice(1), [
    { role: 'tool', tool_call_id: 'one', content: 'ok' },
    { role: 'tool', tool_call_id: 'two', content: '[Error] missing' },
    { role: 'assistant', content: 'One file found' },
  ]);
});

test('a repeated unsigned Gemini call drops a stale signature and unrelated Chat routes never use it', () => {
  const store = createLruCache(8);
  const opts = { thoughtSignatureStore: store };
  const input = { messages: [{ role: 'assistant', content: [{ type: 'tool_use', id: 'one', name: 'read', input: {} }] }] };
  store.set('one', 'original');
  const chat = translateRequest('anthropic', 'openai', input, opts).body;
  assert.equal(chat.messages[0].tool_calls[0].extra_content, undefined);
  chat.messages[0].tool_calls[0].extra_content = { google: { thought_signature: 'foreign' } };
  translateResponse('openai', 'anthropic', { choices: [{ message: chat.messages[0] }] }, opts);
  assert.equal(store.get('one'), 'original');
  const parts = [{ functionCall: { id: 'one', name: 'read', args: {} } }];
  translateResponse('gemini', 'anthropic', { candidates: [{ content: { parts } }] }, opts);
  const replay = translateRequest('anthropic', 'gemini', input, opts).body;
  assert.equal(replay.contents[0].parts[0].thoughtSignature, undefined);
});

test('Gemini thoughtSignature LRU preserves opaque signature across tool-call turns for Anthropic/OpenAI clients', () => {
  const sigStore = createLruCache(32);

  // Turn 1: Gemini returns a functionCall without an id, carrying thoughtSignature
  const geminiResp = {
    candidates: [{
      content: {
        role: 'model',
        parts: [{
          functionCall: { name: 'get_weather', args: { city: 'Tokyo' } },
          thoughtSignature: 'opaque_gemini_sig_987',
        }],
      },
      finishReason: 'STOP',
    }],
    usageMetadata: { promptTokenCount: 12, candidatesTokenCount: 8, totalTokenCount: 20 },
  };

  const anthResp = translateResponse('gemini', 'anthropic', geminiResp, {
    model: 'claude-sonnet-4-6',
    thoughtSignatureStore: sigStore,
  });
  assert.equal(anthResp.stop_reason, 'tool_use');
  const toolBlock = anthResp.content.find(b => b.type === 'tool_use');
  assert.ok(toolBlock.id.startsWith('call_'));
  assert.equal(sigStore.get(toolBlock.id), 'opaque_gemini_sig_987');

  // Turn 2: Claude Code sends tool_use + tool_result back without knowing about thoughtSignature
  const turn2Gemini = translateRequest('anthropic', 'gemini', {
    model: 'claude-sonnet-4-6',
    messages: [
      { role: 'user', content: 'Weather in Tokyo?' },
      { role: 'assistant', content: [{ type: 'tool_use', id: toolBlock.id, name: 'get_weather', input: { city: 'Tokyo' } }] },
      { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolBlock.id, content: '22C Sunny' }] },
    ],
  }, { model: 'gemini-2.5-pro', thoughtSignatureStore: sigStore }).body;

  assert.equal(turn2Gemini.contents[1].parts[0].thoughtSignature, 'opaque_gemini_sig_987');
  assert.equal(turn2Gemini.contents[2].parts[0].functionResponse.name, 'get_weather');
});

test('OpenAI Chat cached input survives JSON and late SSE usage without double counting (#4198)', () => {
  for (const counts of [{ prompt_tokens_details: { cached_tokens: 3000 } }, { prompt_cache_hit_tokens: 3000 }]) {
    const usage = { prompt_tokens: 4000, completion_tokens: 200, ...counts };
    const chat = { choices: [{ message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }], usage };
    const wire = 'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n' +
      `data: ${JSON.stringify({ choices: [], usage })}\n\ndata: [DONE]\n\n`;
    const expected = { promptTokenCount: 4000, candidatesTokenCount: 200, totalTokenCount: 4200, cachedContentTokenCount: 3000 };
    assert.deepEqual(translateResponse('openai', 'gemini', chat).usageMetadata, expected);
    const final = to => JSON.parse(runFragmentedStream('openai', to, wire).at(-1).data);
    assert.deepEqual(final('gemini').usageMetadata, expected);
    assert.equal(translateResponse('openai', 'responses', chat).usage.input_tokens_details.cached_tokens, 3000);
    assert.equal(final('responses').response.usage.input_tokens_details.cached_tokens, 3000);
  }
});

test('a sparse Chat usage tail keeps earlier cache reads unless a later count explicitly replaces them', () => {
  for (const cached of [undefined, 0, 10]) {
    const wire = [
      { id: 'a', choices: [], usage: { prompt_tokens: 100, prompt_cache_hit_tokens: 70 } },
      { choices: [{ delta: { content: 'ok' }, finish_reason: 'stop' }] },
      { id: 'a', choices: [], usage: { completion_tokens: 3, prompt_tokens_details: { cached_tokens: cached } } },
    ].map(frame => `data: ${JSON.stringify(frame)}\n\n`).join('') + 'data: [DONE]\n\n';
    const final = JSON.parse(runFragmentedStream('openai', 'responses', wire).at(-1).data);
    assert.equal(final.response.usage.input_tokens_details.cached_tokens, cached ?? 70);
    assert.equal(final.response.usage.total_tokens, 103);
  }
});

test('cache counts never carry over to a new Chat or Gemini response', () => {
  const frames = (...chunks) => chunks.map(c => `data: ${JSON.stringify(c)}\n\n`).join('');
  const first = { id: 'a', choices: [], usage: { prompt_tokens: 100,
    prompt_tokens_details: { cached_tokens: 70, cache_write_tokens: 5 } } };
  for (const id of ['b', undefined]) {
    const tail = { id, choices: [], usage: { prompt_tokens: 15, completion_tokens: 4 } };
    const wire = frames(first, tail) + 'data: [DONE]\n\n';
    const usage = JSON.parse(runFragmentedStream('openai', 'responses', wire).at(-1).data).response.usage;
    assert.equal(usage.total_tokens, 19);
    assert.deepEqual(usage.input_tokens_details, {});
  }
  const gemini = frames(
    { responseId: 'a', usageMetadata: { promptTokenCount: 100, cachedContentTokenCount: 70 } },
    { responseId: 'b', usageMetadata: { promptTokenCount: 15, candidatesTokenCount: 4 } },
  );
  const usage = JSON.parse(runFragmentedStream('gemini', 'responses', gemini).at(-1).data).response.usage;
  assert.equal(usage.total_tokens, 19);
  assert.deepEqual(usage.input_tokens_details, {});
});

test('OpenAI Chat SSE -> Responses SSE emits exact Codex event sequence, monotonic sequence_number, and delayed usage', () => {
  const chatSse = [
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: { role: 'assistant', reasoning_content: 'Plan ' }, finish_reason: null }] })}\r\n\r\n`,
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: { reasoning_content: 'step.' }, finish_reason: null }] })}\r\n\r\n`,
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: { content: 'Hello ' }, finish_reason: null }] })}\r\n\r\n`,
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: { content: 'world' }, finish_reason: null }] })}\r\n\r\n`,
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: 'call_a', type: 'function', function: { name: 'ping', arguments: '' } }] }, finish_reason: null }] })}\r\n\r\n`,
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] })}\r\n\r\n`,
    // Delayed stream_options usage chunk arriving AFTER finish_reason
    `data: ${JSON.stringify({ id: 'chatcmpl-1', model: 'deepseek-r1', choices: [], usage: { prompt_tokens: 50, completion_tokens: 25, total_tokens: 75, prompt_tokens_details: { cached_tokens: 10 }, completion_tokens_details: { reasoning_tokens: 5 } } })}\r\n\r\n`,
    'data: [DONE]\r\n\r\n',
  ].join('');

  let completedMeta = null;
  const frames = runFragmentedStream('openai', 'responses', chatSse, {
    model: 'gpt-5.4',
    onResponsesCompleted: meta => { completedMeta = meta; },
  }, 5);

  const types = frames.map(f => f.event);
  assert.deepEqual(types, [
    'response.created',
    'response.in_progress',
    'response.output_item.added',
    'response.reasoning_summary_part.added',
    'response.reasoning_summary_text.delta',
    'response.reasoning_summary_text.delta',
    'response.reasoning_summary_text.done',
    'response.reasoning_summary_part.done',
    'response.output_item.done',
    'response.output_item.added',
    'response.content_part.added',
    'response.output_text.delta',
    'response.output_text.delta',
    'response.output_text.done',
    'response.content_part.done',
    'response.output_item.done',
    'response.output_item.added',
    'response.function_call_arguments.done',
    'response.output_item.done',
    'response.completed',
  ]);

  const payloads = frames.map(f => JSON.parse(f.data));
  payloads.forEach((p, idx) => assert.equal(p.sequence_number, idx));

  const completed = payloads[payloads.length - 1].response;
  assert.equal(completed.status, 'completed');
  assert.equal(completed.output.length, 3);
  assert.equal(completed.output[0].type, 'reasoning');
  assert.equal(completed.output[0].summary[0].text, 'Plan step.');
  assert.equal(completed.output[1].content[0].text, 'Hello world');
  assert.equal(completed.output[2].type, 'function_call');
  assert.equal(completed.output[2].arguments, '{}'); // empty args normalized to "{}"
  assert.deepEqual(completed.usage, {
    input_tokens: 50,
    output_tokens: 25,
    total_tokens: 75,
    input_tokens_details: { cached_tokens: 10 },
    output_tokens_details: { reasoning_tokens: 5 },
  });
  assert.ok(completedMeta && completedMeta.responseId === completed.id && completedMeta.outputItems.length === 3);
});

test('OpenAI Chat interleaved parallel tool calls -> Anthropic SSE emits strictly sequential blocks and forces stop_reason=tool_use', () => {
  // Upstream returns interleaved deltas for 2 tool calls AND buggy finish_reason:"stop"
  const chatSse = [
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { role: 'assistant', reasoning_content: 'think' }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { content: 'Calling tools' }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: 'call_1', type: 'function', function: { name: 'alpha', arguments: '{"a":' } }] }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { tool_calls: [{ index: 1, id: 'call_2', type: 'function', function: { name: 'beta', arguments: '{"b":' } }] }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: '1}' } }] }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: { tool_calls: [{ index: 1, function: { arguments: '2}' } }] }, finish_reason: null }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] })}\n\n`,
    `data: ${JSON.stringify({ id: 'c1', model: 'gpt-4o', choices: [], usage: { prompt_tokens: 20, completion_tokens: 15, total_tokens: 35 } })}\n\n`,
    'data: [DONE]\n\n',
  ].join('');

  const frames = runFragmentedStream('openai', 'anthropic', chatSse, { model: 'claude-sonnet-4-6' }, 11);
  const events = frames.map(f => JSON.parse(f.data));

  // Verify strict non-overlapping block lifecycle: start(0)..stop(0), start(1)..stop(1), start(2)..stop(2), start(3)..stop(3)
  let openIdx = null;
  const startedIndices = [];
  for (const ev of events) {
    if (ev.type === 'content_block_start') {
      assert.equal(openIdx, null, `overlapping block start at index ${ev.index}`);
      openIdx = ev.index;
      startedIndices.push(ev.index);
    } else if (ev.type === 'content_block_stop') {
      assert.equal(ev.index, openIdx);
      openIdx = null;
    }
  }
  assert.deepEqual(startedIndices, [0, 1, 2, 3]);
  assert.equal(openIdx, null);

  // Thinking block emits signature_delta before stop
  const sigDelta = events.find(e => e.type === 'content_block_delta' && e.delta.type === 'signature_delta');
  assert.ok(sigDelta && sigDelta.index === 0);

  // Forced stop_reason: tool_use even though upstream sent finish_reason: stop
  const msgDelta = events.find(e => e.type === 'message_delta');
  assert.equal(msgDelta.delta.stop_reason, 'tool_use');
  assert.equal(msgDelta.usage.output_tokens, 15);
  assert.equal(events[events.length - 1].type, 'message_stop');
});

test('Anthropic SSE -> Gemini SSE & OpenAI Chat SSE preserve thinking, text, tool calls, and usage', () => {
  const anthSse = [
    `event: message_start\ndata: ${JSON.stringify({ type: 'message_start', message: { id: 'msg_1', model: 'claude-sonnet-4-6', usage: { input_tokens: 30, cache_read_input_tokens: 5 } } })}\n\n`,
    `event: content_block_start\ndata: ${JSON.stringify({ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } })}\n\n`,
    `event: content_block_delta\ndata: ${JSON.stringify({ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'pondering' } })}\n\n`,
    `event: content_block_stop\ndata: ${JSON.stringify({ type: 'content_block_stop', index: 0 })}\n\n`,
    `event: content_block_start\ndata: ${JSON.stringify({ type: 'content_block_start', index: 1, content_block: { type: 'text', text: '' } })}\n\n`,
    `event: content_block_delta\ndata: ${JSON.stringify({ type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: 'Done!' } })}\n\n`,
    `event: content_block_stop\ndata: ${JSON.stringify({ type: 'content_block_stop', index: 1 })}\n\n`,
    `event: content_block_start\ndata: ${JSON.stringify({ type: 'content_block_start', index: 2, content_block: { type: 'tool_use', id: 'toolu_9', name: 'finish', input: {} } })}\n\n`,
    `event: content_block_delta\ndata: ${JSON.stringify({ type: 'content_block_delta', index: 2, delta: { type: 'input_json_delta', partial_json: '{"ok":true}' } })}\n\n`,
    `event: content_block_stop\ndata: ${JSON.stringify({ type: 'content_block_stop', index: 2 })}\n\n`,
    `event: message_delta\ndata: ${JSON.stringify({ type: 'message_delta', delta: { stop_reason: 'tool_use' }, usage: { output_tokens: 12 } })}\n\n`,
    `event: message_stop\ndata: ${JSON.stringify({ type: 'message_stop' })}\n\n`,
  ].join('');

  // To Gemini SSE (data-only frames, no event: line)
  const gemFrames = runFragmentedStream('anthropic', 'gemini', anthSse, { model: 'gemini-2.5-pro' }, 13);
  assert.ok(gemFrames.every(f => f.event === null));
  const gemChunks = gemFrames.map(f => JSON.parse(f.data));
  assert.equal(gemChunks.some(c => c.candidates?.[0]?.content?.parts?.[0]?.thought === true), true);
  assert.equal(gemChunks.some(c => c.candidates?.[0]?.content?.parts?.[0]?.text === 'Done!'), true);
  const fcChunk = gemChunks.find(c => c.candidates?.[0]?.content?.parts?.[0]?.functionCall);
  assert.deepEqual(fcChunk.candidates[0].content.parts[0].functionCall, { id: 'toolu_9', name: 'finish', args: { ok: true } });
  const lastGem = gemChunks[gemChunks.length - 1];
  assert.equal(lastGem.usageMetadata.promptTokenCount, 35);
  assert.equal(lastGem.usageMetadata.cachedContentTokenCount, 5);
  assert.equal(lastGem.usageMetadata.candidatesTokenCount, 12);

  // To OpenAI Chat SSE
  const chatFrames = runFragmentedStream('anthropic', 'openai', anthSse, { model: 'gpt-4o' }, 9);
  assert.equal(chatFrames[chatFrames.length - 1].data, '[DONE]');
  const chatChunks = chatFrames.slice(0, -1).map(f => JSON.parse(f.data));
  assert.equal(chatChunks.some(c => c.choices?.[0]?.delta?.reasoning_content === 'pondering'), true);
  assert.equal(chatChunks.some(c => c.choices?.[0]?.delta?.content === 'Done!'), true);
  assert.equal(chatChunks.some(c => c.choices?.[0]?.finish_reason === 'tool_calls'), true);
  assert.equal(chatChunks.at(-1).usage.prompt_tokens, 35);
  assert.equal(chatChunks.at(-1).usage.prompt_tokens_details.cached_tokens, 5);
});

test('Chat and Anthropic preserve absent, zero and positive cache counts in JSON and SSE', () => {
  for (const n of [undefined, 0, 10]) {
    const details = n == null ? {} : { cached_tokens: n, cache_write_tokens: n };
    const usage = { prompt_tokens: 100, completion_tokens: 5, prompt_tokens_details: details };
    const claude = { input_tokens: 100 - 2 * (n ?? 0), output_tokens: 5,
      ...(n == null ? {} : { cache_read_input_tokens: n, cache_creation_input_tokens: n }) };
    const chat = { choices: [{ message: { content: 'ok' } }], usage };
    assert.deepEqual(translateResponse('openai', 'anthropic', chat).usage, claude);
    assert.deepEqual(translateResponse('anthropic', 'openai', { usage: claude }).usage.prompt_tokens_details, details);
    const frames = (...events) => events.map(e => `data: ${JSON.stringify(e)}\n\n`).join('');
    const toClaude = runFragmentedStream('openai', 'anthropic',
      frames({ choices: [{ delta: { content: 'ok' } }] }, { choices: [], usage }) + 'data: [DONE]\n\n');
    assert.deepEqual(JSON.parse(toClaude.find(e => e.event === 'message_delta').data).usage, claude);
    const toChat = runFragmentedStream('anthropic', 'openai', frames(
      { type: 'message_start', message: { usage: claude } },
      { type: 'message_delta', usage: { output_tokens: 5, cache_creation_input_tokens: null } },
      { type: 'message_stop' },
    ));
    const final = JSON.parse(toChat.at(-2).data).usage;
    assert.equal(final.prompt_tokens, 100);
    assert.deepEqual(final.prompt_tokens_details, details);
  }
});

test('Responses and Anthropic count cache reads and writes once in both JSON and SSE', () => {
  const anthropic = { input_tokens: 10, cache_read_input_tokens: 80, cache_creation_input_tokens: 10, output_tokens: 5 };
  const responses = { input_tokens: 100, output_tokens: 5, total_tokens: 105,
    input_tokens_details: { cached_tokens: 80, cache_write_tokens: 10 }, output_tokens_details: { reasoning_tokens: 0 } };
  assert.deepEqual(translateResponse('anthropic', 'responses', { usage: anthropic }).usage, responses);
  assert.deepEqual(translateResponse('responses', 'anthropic', { usage: responses }).usage, anthropic);
  const frames = (...events) => events.map(e => `data: ${JSON.stringify(e)}\n\n`).join('');
  const toCodex = runFragmentedStream('anthropic', 'responses', frames(
    { type: 'message_start', message: { usage: { ...anthropic, output_tokens: 0 } } },
    { type: 'message_delta', usage: { input_tokens: 10, output_tokens: 5 } },
    { type: 'message_stop' },
  ));
  assert.deepEqual(JSON.parse(toCodex.at(-1).data).response.usage, responses);
  const toClaude = runFragmentedStream('responses', 'anthropic', frames(
    { type: 'response.created', response: { id: 'r' } },
    { type: 'response.completed', response: { id: 'r', usage: responses } },
  ));
  assert.deepEqual(JSON.parse(toClaude.find(e => e.event === 'message_delta').data).usage, anthropic);
});

test('Gemini SSE -> Responses SSE stores thoughtSignature and generates missing call_id', () => {
  const sigStore = createLruCache(16);
  const gemSse = [
    `data: ${JSON.stringify({ candidates: [{ content: { role: 'model', parts: [{ text: 'checking', thought: true }] } }] })}\n\n`,
    `data: ${JSON.stringify({ candidates: [{ content: { role: 'model', parts: [{ functionCall: { name: 'lookup', args: { q: 'hi' } }, thoughtSignature: 'sig_stream_1' }] }, finishReason: 'STOP' }], usageMetadata: { promptTokenCount: 10, candidatesTokenCount: 4, totalTokenCount: 14 } })}\n\n`,
  ].join('');

  const frames = runFragmentedStream('gemini', 'responses', gemSse, {
    model: 'gpt-5.4',
    thoughtSignatureStore: sigStore,
  }, 10);
  const completed = JSON.parse(frames[frames.length - 1].data).response;
  const fc = completed.output.find(item => item.type === 'function_call');
  assert.ok(fc && fc.call_id.startsWith('call_'));
  assert.equal(fc.arguments, '{"q":"hi"}');
  assert.equal(sigStore.get(fc.call_id), 'sig_stream_1');
});

test('Responses SSE -> Anthropic SSE and sanitizeGeminiSchema + token estimation helpers', () => {
  const respSse = [
    `event: response.created\ndata: ${JSON.stringify({ type: 'response.created', sequence_number: 0, response: { id: 'resp_9', model: 'gpt-5.4' } })}\n\n`,
    `event: response.output_text.delta\ndata: ${JSON.stringify({ type: 'response.output_text.delta', sequence_number: 1, delta: 'Hi there' })}\n\n`,
    `event: response.completed\ndata: ${JSON.stringify({ type: 'response.completed', sequence_number: 2, response: { id: 'resp_9', status: 'completed', usage: { input_tokens: 9, output_tokens: 3, total_tokens: 12 } } })}\n\n`,
  ].join('');

  const anthFrames = runFragmentedStream('responses', 'anthropic', respSse, { model: 'claude-sonnet-4-6' });
  const events = anthFrames.map(f => JSON.parse(f.data));
  assert.equal(events[0].type, 'message_start');
  assert.equal(events.find(e => e.type === 'content_block_delta').delta.text, 'Hi there');
  assert.equal(events.find(e => e.type === 'message_delta').delta.stop_reason, 'end_turn');
  assert.equal(events[events.length - 1].type, 'message_stop');

  const cleaned = sanitizeGeminiSchema({
    $schema: 'http://json-schema.org/draft-07/schema#',
    type: 'object',
    additionalProperties: false,
    properties: {
      opt: { anyOf: [{ type: 'string' }, { type: 'null' }], default: 'x' },
    },
  });
  assert.equal(cleaned.properties.opt.type, 'string');
  assert.equal(cleaned.properties.opt.nullable, true);
  assert.equal(cleaned.properties.opt.default, undefined);

  const asciiCount = estimateAnthropicInputTokens({ messages: [{ role: 'user', content: 'hello world' }] });
  const cjkCount = estimateAnthropicInputTokens({ messages: [{ role: 'user', content: '你好世界这是一段更长的中文输入测试内容' }] });
  assert.ok(asciiCount >= 1 && cjkCount > asciiCount);
});

test('Anthropic SSE encoder preserves complete JSON when 3 parallel tools finish out of order (t0 -> t2 -> t1)', () => {
  const sse = [
    `event: response.created\ndata: ${JSON.stringify({ type: 'response.created', sequence_number: 0, response: { id: 'resp_par', model: 'gpt-5.4' } })}\n\n`,
    `event: response.output_item.added\ndata: ${JSON.stringify({ type: 'response.output_item.added', sequence_number: 1, output_index: 0, item: { id: 'fc_0', type: 'function_call', call_id: 'call_0', name: 't0', arguments: '' } })}\n\n`,
    `event: response.output_item.added\ndata: ${JSON.stringify({ type: 'response.output_item.added', sequence_number: 2, output_index: 1, item: { id: 'fc_1', type: 'function_call', call_id: 'call_1', name: 't1', arguments: '' } })}\n\n`,
    `event: response.output_item.added\ndata: ${JSON.stringify({ type: 'response.output_item.added', sequence_number: 3, output_index: 2, item: { id: 'fc_2', type: 'function_call', call_id: 'call_2', name: 't2', arguments: '' } })}\n\n`,
    `event: response.function_call_arguments.delta\ndata: ${JSON.stringify({ type: 'response.function_call_arguments.delta', sequence_number: 4, output_index: 0, call_id: 'call_0', delta: '{"k":0}' })}\n\n`,
    `event: response.function_call_arguments.delta\ndata: ${JSON.stringify({ type: 'response.function_call_arguments.delta', sequence_number: 5, output_index: 1, call_id: 'call_1', delta: '{"partial":' })}\n\n`,
    `event: response.function_call_arguments.delta\ndata: ${JSON.stringify({ type: 'response.function_call_arguments.delta', sequence_number: 6, output_index: 2, call_id: 'call_2', delta: '{"k":2}' })}\n\n`,
    // t0 finishes first -> activeBlock becomes null
    `event: response.output_item.done\ndata: ${JSON.stringify({ type: 'response.output_item.done', sequence_number: 7, output_index: 0, item: { id: 'fc_0', type: 'function_call', status: 'completed', call_id: 'call_0', name: 't0', arguments: '{"k":0}' } })}\n\n`,
    // t2 finishes BEFORE t1 receives its final delta -> must NOT flush un-ended t1
    `event: response.output_item.done\ndata: ${JSON.stringify({ type: 'response.output_item.done', sequence_number: 8, output_index: 2, item: { id: 'fc_2', type: 'function_call', status: 'completed', call_id: 'call_2', name: 't2', arguments: '{"k":2}' } })}\n\n`,
    // t1 now sends remaining JSON delta and finishes
    `event: response.function_call_arguments.delta\ndata: ${JSON.stringify({ type: 'response.function_call_arguments.delta', sequence_number: 9, output_index: 1, call_id: 'call_1', delta: '1}' })}\n\n`,
    `event: response.output_item.done\ndata: ${JSON.stringify({ type: 'response.output_item.done', sequence_number: 10, output_index: 1, item: { id: 'fc_1', type: 'function_call', status: 'completed', call_id: 'call_1', name: 't1', arguments: '{"partial":1}' } })}\n\n`,
    `event: response.completed\ndata: ${JSON.stringify({ type: 'response.completed', sequence_number: 11, response: { id: 'resp_par', status: 'completed', usage: { input_tokens: 10, output_tokens: 20, total_tokens: 30 } } })}\n\n`,
  ].join('');

  const frames = runFragmentedStream('responses', 'anthropic', sse, { model: 'claude-sonnet-4-6' }, 17);
  const events = frames.map(f => JSON.parse(f.data));

  let openIdx = null;
  const tools = new Map();
  for (const ev of events) {
    if (ev.type === 'content_block_start') {
      assert.equal(openIdx, null, `overlapping block start at index ${ev.index}`);
      openIdx = ev.index;
      tools.set(ev.index, { id: ev.content_block.id, name: ev.content_block.name, json: '' });
    } else if (ev.type === 'content_block_delta' && ev.delta.type === 'input_json_delta') {
      tools.get(ev.index).json += ev.delta.partial_json;
    } else if (ev.type === 'content_block_stop') {
      assert.equal(ev.index, openIdx);
      openIdx = null;
    }
  }
  assert.equal(openIdx, null);
  assert.equal(tools.size, 3);

  const byName = Object.fromEntries([...tools.values()].map(t => [t.name, JSON.parse(t.json)]));
  assert.deepEqual(byName, { t0: { k: 0 }, t1: { partial: 1 }, t2: { k: 2 } });
  assert.equal(events.find(e => e.type === 'message_delta').delta.stop_reason, 'tool_use');
});

test('#4549 Gemini results restore DeepSeek tool history without forwarding thought signatures', () => {
  const input = { contents: [
    { role: 'model', parts: [
      { thought: true, text: 'foreign' },
      { functionCall: { id: 'one', name: 'lookup', args: {} }, thoughtSignature: 'foreign' },
      { functionResponse: { id: 'one', name: 'lookup', response: { result: 'found' } } },
    ] },
    { role: 'model', parts: [{ text: 'done' }] },
  ] };
  for (const model of ['deepseek-flash', 'provider/deepseek-chat', 'notdeepseek-chat', 'other']) {
    const { messages } = translateRequest('gemini', 'openai', input, { model }).body;
    assert.deepEqual(messages.map(m => m.role), ['assistant', 'tool', 'assistant']);
    assert.equal(messages[0].reasoning_content, model.includes('deepseek') && !model.startsWith('not') ? '' : undefined);
    assert.equal(messages[1].tool_call_id, 'one');
    assert.equal(messages[2].reasoning_content, undefined);
    assert.equal(JSON.stringify(messages).includes('foreign'), false);
  }
});

const customTools = {
  type: 'additional_tools', role: 'developer',
  tools: [{
    type: 'namespace', name: 'tasks',
    tools: [
      { type: 'custom', name: 'format', description: 'Format free text' },
      { type: 'function', name: 'inspect', parameters: { type: 'object', properties: {} } },
    ],
  }],
};

test('#4519 namespaced Responses tools round-trip through Chat JSON and previous_response_id', () => {
  const input = [customTools, { role: 'user', content: 'Format text' }];
  const request = {
    input, tools: [{ type: 'function', name: 'format' }, { type: 'web_search' }],
    tool_choice: { type: 'custom', name: 'format', namespace: 'tasks' },
  };
  const { ir, body } = translateRequest('responses', 'openai', request);
  const mapped = body.tools.map(t => t.function);
  assert.deepEqual(mapped.map(t => t.name), ['format', 'tasks__format', 'tasks__inspect']);
  assert.deepEqual(mapped[1].parameters.required, ['input']);
  assert.equal(mapped[1].parameters.properties.input.type, 'string');
  assert.deepEqual(body.tool_choice, { type: 'function', function: { name: 'tasks__format' } });
  const text = '  hello "world"\n一行文字  ';
  const calls = [
    { id: 'free', type: 'function', function: { name: 'tasks__format', arguments: JSON.stringify({ input: text }) } },
    { id: 'json', type: 'function', function: { name: 'tasks__inspect', arguments: '{}' } },
  ];
  const responseStore = createLruCache();
  const chat = { choices: [{ message: { tool_calls: calls } }] };
  const response = translateResponse('openai', 'responses', chat, {
    responseTools: ir.responseTools,
    onResponsesCompleted: ({ responseId, outputItems }) => responseStore.set(responseId, { items: [...input, ...outputItems] }),
  });
  const [free, fn] = response.output;
  assert.equal(free.type, 'custom_tool_call');
  assert.equal(free.name, 'format');
  assert.equal(free.namespace, 'tasks');
  assert.equal(free.input, text);
  assert.equal(free.call_id, 'free');
  assert.equal(free.arguments, undefined);
  assert.equal(fn.type, 'function_call');
  assert.equal(fn.namespace, 'tasks');
  assert.equal(fn.name, 'inspect');
  assert.equal(fn.arguments, '{}');
  const next = translateRequest('responses', 'openai', {
    previous_response_id: response.id,
    input: [
      { type: 'custom_tool_call_output', call_id: 'free', output: 'formatted' },
      { type: 'function_call_output', call_id: 'json', output: 'checked' },
    ],
  }, { responseStore }).body;
  assert.deepEqual(next.messages[1].tool_calls, calls);
  assert.deepEqual(next.messages.slice(2), [
    { role: 'tool', tool_call_id: 'free', content: 'formatted' },
    { role: 'tool', tool_call_id: 'json', content: 'checked' },
  ]);
});

test('#4519 fragmented Chat wrappers become raw Responses custom input only for declared calls', () => {
  const { ir } = translateRequest('responses', 'openai', { input: [customTools] });
  const text = 'line 1\n"quoted"\\end';
  const args = JSON.stringify({ input: text });
  const call = (index, name, id, part) => ({ index, id, function: { name, arguments: part } });
  const raw = [
    { tool_calls: [call(0, 'tasks__format', 'call-a', args.slice(0, 11)), call(1, 'other', 'call-b', '{')] },
    { tool_calls: [call(1, undefined, undefined, '}'), call(0, undefined, undefined, args.slice(11))] },
  ].map(delta => 'data: ' + JSON.stringify({ choices: [{ delta }] }) + '\n\n').join('') + 'data: [DONE]\n\n';
  const events = runFragmentedStream('openai', 'responses', raw, { responseTools: ir.responseTools }, 1).map(f => JSON.parse(f.data));
  const added = events.find(e => e.type === 'response.output_item.added' && e.output_index === 0);
  assert.equal(added.item.type, 'custom_tool_call');
  assert.equal(added.item.namespace, 'tasks');
  assert.equal(added.item.input, '');
  const chunks = events.filter(e => e.type === 'response.custom_tool_call_input.delta');
  assert.equal(chunks.map(e => e.delta).join(''), text);
  assert.equal(chunks[0].item_id, added.item.id);
  assert.equal(events.find(e => e.type === 'response.custom_tool_call_input.done').input, text);
  assert.equal(events.some(e => e.type === 'response.function_call_arguments.delta' && e.output_index === 0), false);
  const [custom, ordinary] = events.at(-1).response.output;
  assert.equal(custom.input, text);
  assert.equal(custom.call_id, 'call-a');
  assert.equal(ordinary.type, 'function_call');
  assert.equal(ordinary.arguments, '{}');
});

test('#4519 malformed tool names do not break valid Responses declarations', () => {
  const { body } = translateRequest('responses', 'openai', {
    input: [customTools], tools: [
      { type: 'custom', name: 42 },
      { type: 'namespace', name: {}, tools: [{ type: 'function', name: 'unused' }] },
    ],
  });
  assert.deepEqual(body.tools.map(t => t.function.name), ['tasks__format', 'tasks__inspect']);
});

test('#4519 aliases stay reversible on collision and plain text never becomes a tool call', () => {
  const { ir, body } = translateRequest('responses', 'openai', {
    input: [customTools, customTools], tools: [{ type: 'function', name: 'tasks__format' }],
    tool_choice: { type: 'custom', name: 'format', namespace: 'tasks' },
  });
  const alias = body.tool_choice.function.name;
  assert.notEqual(alias, 'tasks__format');
  assert.equal(body.tools.length, 3);
  const answer = message => translateResponse('openai', 'responses', { choices: [{ message }] }, { responseTools: ir.responseTools });
  const plain = answer({ content: '<DSML>tasks__format</DSML>' });
  assert.equal(plain.output[0].type, 'message');
  assert.equal(plain.output.length, 1);
  const calls = name => ({ tool_calls: [{ id: 'abc', function: { name, arguments: '{}' } }] });
  assert.equal(answer(calls('tasks__format')).output[0].type, 'function_call');
  assert.throws(() => answer(calls(alias)), error => error instanceof TranslateError && error.code === 'invalid_tool_input');
});

test('#4519 Chat headers split by tool index keep the namespace, arguments and emitted output indices', () => {
  const { ir } = translateRequest('responses', 'openai', { input: [customTools] });
  const part = (index, id, name, args) => ({ index, id, function: { name, arguments: args } });
  const chunks = [
    [part(0, 'free', 'tasks__', ''), part(1, 'check'), part(2, 'extra', 'other')],
    [part(1, null, 'tasks__inspect', '{"n":'), part(0, null, 'for')],
    [part(0, null, 'mat', '{"inp'), part(1, null, 'tasks__inspect', '3}')],
    [part(0, null, 'tasks__format', 'ut":"hello"}'), part(2, null, 'other')],
  ];
  const raw = chunks.map(tool_calls =>
    'data: ' + JSON.stringify({ choices: [{ delta: { tool_calls } }] }) + '\n\n').join('') + 'data: [DONE]\n\n';
  const events = runFragmentedStream('openai', 'responses', raw, { responseTools: ir.responseTools }).map(f => JSON.parse(f.data));
  const output = events.at(-1).response.output;
  const ids = ['free', 'check', 'extra'];
  assert.deepEqual(output.map(item => item.call_id), ids);
  for (const type of ['response.output_item.added', 'response.output_item.done']) {
    assert.deepEqual(events.filter(e => e.type === type).map(e => e.item.call_id), ids);
  }
  const calls = Object.fromEntries(output.map(item => [item.call_id, item]));
  assert.equal(calls.free.type, 'custom_tool_call');
  assert.equal(calls.free.name, 'format');
  assert.equal(calls.free.namespace, 'tasks');
  assert.equal(calls.free.input, 'hello');
  assert.equal(calls.check.name, 'inspect');
  assert.equal(calls.check.namespace, 'tasks');
  assert.equal(calls.check.arguments, '{"n":3}');
  assert.equal(calls.extra.name, 'other');
  assert.equal(calls.extra.arguments, '{}');
  for (const e of events.filter(e => e.type === 'response.output_item.added')) {
    assert.equal(output[e.output_index].id, e.item.id);
  }
});

test('#4519 empty calls keep their place and split names preserve overlapping letters', () => {
  const names = ['noop', 'ssh_exec', 'get_weather'];
  const { ir } = translateRequest('responses', 'openai', {
    input: 'tools', tools: names.map(name => ({ type: 'function', name })),
  });
  const part = (index, name, args) => ({ index, id: 'c' + index, function: { name, arguments: args } });
  const chunks = [
    [part(0, 'noop', ''), part(1, 's', ''), part(2, 'get', '')],
    [part(2, 'get_weather', '{"q":'), part(1, 'sh_exec', '{')],
    [part(1, undefined, '}'), part(2, undefined, '1}')],
  ];
  const raw = chunks.map(tool_calls =>
    'data: ' + JSON.stringify({ choices: [{ delta: { tool_calls } }] }) + '\n\n').join('') + 'data: [DONE]\n\n';
  const events = runFragmentedStream('openai', 'responses', raw, { responseTools: ir.responseTools }).map(f => JSON.parse(f.data));
  const output = events.at(-1).response.output;
  assert.equal(output.find(item => item.call_id === 'c1').name, 'ssh_exec');
  assert.deepEqual(output.map(item => item.name), names);
  assert.deepEqual(output.map(item => item.arguments), ['{}', '{}', '{"q":1}']);
});

test('#4519 repeated letters in a fragmented name prefer the declared tool', () => {
  const tools = ['ssh_exec', 'sh_exec'].map(name => ({ type: 'function', name }));
  const { ir } = translateRequest('responses', 'openai', { input: 'tools', tools });
  const raw = ['s', 's', 'h_', 'exec'].map((name, i) => {
    const delta = { tool_calls: [{ index: 0, id: 'one', function: { name, arguments: i === 3 ? '{}' : '' } }] };
    return 'data: ' + JSON.stringify({ choices: [{ delta }] }) + '\n\n';
  }).join('');
  const events = runFragmentedStream('openai', 'responses', raw, { responseTools: ir.responseTools });
  assert.equal(JSON.parse(events.at(-1).data).response.output[0].name, 'ssh_exec');
  const blocks = runFragmentedStream('openai', 'anthropic', raw, { tools: ir.tools }).map(f => JSON.parse(f.data));
  assert.equal(blocks.find(e => e.type === 'content_block_start').content_block.name, 'ssh_exec');
});

test('#4549 paired Gemini results precede intervening text in a parallel Chat tool group', () => {
  const call = id => ({ functionCall: { name: 'lookup', id } });
  const answer = (id, result) => ({ functionResponse: { name: 'lookup', id, response: { result } } });
  const { messages } = translateRequest('gemini', 'openai', { contents: [
    { role: 'model', parts: [call('a'), call('b')] },
    { role: 'model', parts: [answer('b', 'second'), { text: 'intervening' }, answer(undefined, 'first')] },
    { role: 'model', parts: [call('c'), answer('c', 'third')] },
  ] }, { model: 'deepseek-chat' }).body;
  assert.deepEqual(messages.map(m => m.role), ['assistant', 'tool', 'tool', 'assistant', 'assistant', 'tool']);
  assert.deepEqual(messages.map(m => m.content), [null, 'second', 'first', 'intervening', null, 'third']);
  assert.deepEqual(messages.filter(m => m.role === 'tool').map(m => m.tool_call_id), ['b', 'a', 'c']);
  assert.deepEqual(messages.filter(m => m.tool_calls).map(m => m.reasoning_content), ['', '']);
});

test('#4519 text between Chat tool headers and late arguments keeps its position', () => {
  const { ir } = translateRequest('responses', 'openai', { input: [customTools] });
  const tool = (index, name, args = '') => ({
    tool_calls: [{ index, id: 'c' + index, function: { name, arguments: args } }],
  });
  const raw = [
    tool(0, 'noop'), { content: 'after' },
    tool(1, 'tasks__fo'), { reasoning_content: 'thought' },
    tool(1, 'rmat', '{"input":"'), tool(1, undefined, 'done"}'),
  ].map(delta => 'data: ' + JSON.stringify({ choices: [{ delta }] }) + '\n\n').join('') + 'data: [DONE]\n\n';
  const events = runFragmentedStream('openai', 'responses', raw, { responseTools: ir.responseTools })
    .map(frame => JSON.parse(frame.data));
  const outputs = events.at(-1).response.output;
  const order = ['noop', 'message', 'format', 'reasoning'];
  assert.deepEqual(events.filter(e => e.type === 'response.output_item.added').map(e => e.item.name || e.item.type), order);
  assert.deepEqual(outputs.map(item => item.name || item.type), order);
  assert.equal(outputs[0].arguments, '{}');
  assert.equal(outputs[1].content[0].text, 'after');
  assert.equal(outputs[2].namespace, 'tasks');
  assert.equal(outputs[2].input, 'done');
  assert.equal(outputs[3].summary[0].text, 'thought');
});

test('#4519 sequential Anthropic blocks keep both halves of a Chat call split by text', () => {
  const raw = [
    { tool_calls: [{ index: 0, id: 'c', function: { name: 'read', arguments: '{"n":' } }] },
    { content: 'after' },
    { tool_calls: [{ index: 0, function: { arguments: '2}' } }] },
  ].map(delta => 'data: ' + JSON.stringify({ choices: [{ delta }] }) + '\n\n').join('');
  const events = runFragmentedStream('openai', 'anthropic', raw).map(frame => JSON.parse(frame.data));
  assert.deepEqual(events.filter(e => e.type === 'content_block_start').map(e => e.content_block.type), ['tool_use', 'text']);
  assert.equal(events.filter(e => e.index === 0).map(e => e.delta?.partial_json).join(''), '{"n":2}');
  assert.equal(events.find(e => e.index === 1 && e.delta)?.delta.text, 'after');
});
