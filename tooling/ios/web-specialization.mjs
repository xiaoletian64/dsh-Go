// Build-time lowering for the pinned local web app. No runtime evaluation
// of source strings and no rewriting of user pages or TextMate grammars.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';

export const boundaries = {
  goal: /(?<!\S)\//gu,
  skill: /(?<!\S)\/([\w-]+)(?!\S)/gu,
  reference: /(?<!\S)(@"[^"\n]+"|@[^\s]+)/gu,
  primitives: /(?<=^|\s|\p{P}|\p{S})([-.\w+]+)@([-\w]+(?:\.[-\w]+)+)/gu,
};

// Match a token at the start, or consume the preceding boundary with it.
// Remove only that capture and restore the original offsets and lastIndex.
// This avoids rescanning a long invalid email for every character.
export function lowerBoundary(pattern) {
  const email = pattern === boundaries.primitives;
  const prefix = email ? String.raw`(?<=^|\s|\p{P}|\p{S})` : String.raw`(?<!\S)`;
  const gap = email ? String.raw`[\s\p{P}\p{S}]` : String.raw`\s`;
  const body = pattern.source.slice(prefix.length);
  return String.raw`Object.assign(/(${gap})${body}/gu, {
    exec(text) {
      if (this.lastIndex === 0) {
        const first = /^${body}/u.exec(text);
        if (first) { this.lastIndex = first[0].length; return first; }
      } else {
        this.lastIndex--;
        if (this.lastIndex && /[\uDC00-\uDFFF]/.test(text[this.lastIndex])) this.lastIndex--;
      }
      const match = RegExp.prototype.exec.call(this, text);
      if (match) {
        const size = match.splice(1, 1)[0].length;
        match.index += size;
        match[0] = match[0].slice(size);
      }
      return match;
    }
  })`;
}

export function lowerClient(source, pattern) {
  const parts = source.split(pattern.toString());
  if (parts.length !== 2) throw new Error(`Unexpected web client boundary: ${pattern}`);
  return parts.join(lowerBoundary(pattern));
}

export function specializeWeb(files, tools) {
  const esbuild = createRequire(resolve(tools, 'package.json'))('esbuild');
  const root = 'node_modules/@deepseek-ai/';
  const dist = root + 'dsh-web-frontend/dist/';
  const read = name => readFileSync(join(files, name), 'utf8');
  const scripts = [...read(dist + 'index.html').matchAll(/<script\b[^>]*\bsrc="\.\/(assets\/index-[\w-]+\.js)"/g)];
  if (scripts.length !== 1) throw new Error('Expected one local web entry');
  const entry = dist + scripts[0][1];
  const helpers = readFileSync(new URL('../../runtime/ios/web/fallbacks.js', import.meta.url), 'utf8');
  const edits = {
    [entry]: esbuild.transformSync(helpers + '\n' + read(entry), {
      target: 'safari15', minifyWhitespace: true, charset: 'utf8', legalComments: 'inline',
    }).code,
  };
  for (const [client, pattern] of Object.entries(boundaries)) {
    const name = root + `dsh-client-ui-${client}/lib/client.js`;
    edits[name] = lowerClient(read(name), pattern);
  }
  return edits;
}

if (import.meta.main) process.stdout.write(JSON.stringify(specializeWeb(...process.argv.slice(2))));
