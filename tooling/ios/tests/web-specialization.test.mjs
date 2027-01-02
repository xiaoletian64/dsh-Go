import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { boundaries, lowerClient, specializeWeb } from '../web-specialization.mjs';

const helpers = readFileSync(new URL('../../../runtime/ios/web/fallbacks.js', import.meta.url), 'utf8');

function matches(re, text, start) {
  const result = [];
  re.lastIndex = start;
  for (let match; (match = re.exec(text));) {
    result.push([match.index, re.lastIndex, ...match]);
  }
  return [...result, re.lastIndex];
}

test('token text, groups, offsets, repeated matches and search from a cursor match the pinned patterns', () => {
  const texts = [
    '/goal /work-now /cmd\t/abc\n/not:command a/jump',
    '@folder/ @"my file.txt"。 @a/x.png… @picture.jpg! no@match.t',
    '中文 /x @name / @/end/ /z   /a  /b /c',
    'a@b.co short@x!a@b.co/one@two.three ✉️a@b.co .c@d.e',
    '😀a@b.co，a@b.co😄+foo@bar.co -name@foo.org  @emoji😀.txt',
    'a'.repeat(4096) + ' @file.md',
  ];
  for (const pattern of Object.values(boundaries)) {
    const literal = pattern.toString();
    const patched = lowerClient(literal, pattern);
    assert.doesNotMatch(patched, /\(\?<[!=]/);
    const re = vm.runInNewContext(patched);
    for (const text of texts) {
      for (let start = 0; start <= Math.min(80, text.length + 1); ++start) {
        assert.deepEqual(matches(re, text, start), matches(pattern, text, start), `${literal} from ${start}`);
        re.lastIndex = pattern.lastIndex = start;
        assert.equal(re.test(text), pattern.test(text));
        assert.equal(re.lastIndex, pattern.lastIndex);
      }
    }
    assert.throws(() => lowerClient('', pattern));
    assert.throws(() => lowerClient(literal + literal, pattern));
  }
});

test('missing WebKit helpers support local sessions and cancellation without changing native helpers', async () => {
  const realm = vm.createContext({ AbortController, AbortSignal: class {}, URL: function WebURL(...args) { return new URL(...args); } });
  const run = code => vm.runInContext(code, realm);
  const native = run('Array.prototype.toSorted');
  run(helpers);
  assert.equal(run('Array.prototype.toSorted'), native);
  run(`delete Object.hasOwn; delete Promise.withResolvers;
    delete Array.prototype.toSorted; delete Array.prototype.toReversed;
    delete Array.prototype.at; delete String.prototype.at;
    delete Array.prototype.findLast; delete Array.prototype.findLastIndex;`);
  run(helpers);
  assert.equal(run('Object.hasOwn({x: 1}, "x")'), true);
  assert.equal(run('Object.hasOwn({}, "toString")'), false);
  assert.equal(run('const list = [3, 1, 2]; list.toSorted().toReversed().join("")'), '321');
  assert.equal(run('list.join("")'), '312');
  assert.equal(run('list.at(-1)'), 2);
  assert.equal(run('"xy".at(-1)'), 'y');
  assert.equal(run('list.findLast(n => n > 1)'), 2);
  assert.equal(run('list.findLastIndex(n => n === 5)'), -1);
  const { promise, resolve } = run('Promise.withResolvers()');
  resolve(4);
  assert.equal(await promise, 4);
  const first = new AbortController(), second = new AbortController();
  const any = run('AbortSignal.any');
  const signal = any([first.signal, second.signal]);
  second.abort('stop');
  first.abort('later');
  assert.equal(signal.reason, 'stop');
  assert.equal(any([first.signal, second.signal]).reason, 'later');
  assert.equal(any([]).aborted, false);
  assert.equal(run('URL.canParse("notes", "https://example.test")'), true);
  assert.equal(run('URL.canParse("relative")'), false);
});

test('the pinned browser payload loses class static blocks and literal lookbehind only in the iOS copy', t => {
  const { DSH_PREFIX: files, ESBUILD_PREFIX: tools } = process.env;
  if (!files || !tools) return t.skip('Requires DSH_PREFIX plus the locked OHOS ESBUILD_PREFIX');
  const require = createRequire(resolve(files, 'package.json'));
  const acorn = require('acorn');
  const walk = require('acorn-walk');
  const edits = specializeWeb(files, tools);
  assert.equal(Object.keys(edits).length, 5);
  for (const [name, output] of Object.entries(edits)) {
    const input = readFileSync(resolve(files, name), 'utf8');
    if (name.endsWith('/client.js')) {
      const patterns = text => [...acorn.tokenizer(text, { ecmaVersion: 'latest' })]
        .filter(token => token.type.label === 'regexp' && /\(\?<[!=]/.test(token.value.pattern));
      assert.equal(patterns(input).length, 1, name);
      assert.equal(patterns(output).length, 0, name);
    } else {
      assert.match(name, /\/dist\/assets\/index-[\w-]+\.js$/);
      const blocks = text => {
        let count = 0;
        walk.simple(acorn.parse(text, { ecmaVersion: 'latest', sourceType: 'module' }), {
          StaticBlock() { ++count; },
        });
        return count;
      };
      assert.ok(blocks(input) > 0);
      assert.equal(blocks(output), 0);
      assert.match(output, /withResolvers/);
    }
  }
});
