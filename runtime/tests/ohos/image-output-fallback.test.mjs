// Exercise the production JS preload. Only the NDK frame is a stand-in.
import assert from 'node:assert/strict';
import { createRequire, registerHooks } from 'node:module';
import test from 'node:test';
import oracle from './image-attachment-oracle.json' with { type: 'json' };

assert.equal(process.platform, 'openharmony');
const native = '@dsh-go/ohos-native';
const fixture = new URL('image-output-fixture.cjs', import.meta.url).href;
const hooks = registerHooks({
  resolve(specifier, context, next) {
    return specifier === native ? { url: fixture, shortCircuit: true } : next(specifier, context);
  },
  load(url, context, next) {
    return url === fixture ? { format: 'commonjs', source: 'module.exports = {};', shortCircuit: true }
      : next(url, context);
  },
});

let frame, inspect, open;
try {
  const binding = { available: true, fixtureOnly: false, codecIdentity: oracle.identity.buildId,
    colorGetterPolicy: oracle.identity.colorGetterPolicy,
    inspect: data => inspect(data), open: (data, limits) => open(data, limits) };
  createRequire(import.meta.url)(native).load = () => ({ binding });
  await import('../../ohos/image/preload.mjs');
} finally {
  hooks.deregister();
}
const codec = globalThis[Symbol.for('dsh.go.ohos.image-codec')];
const input = Buffer.from(oracle.cases[0].input.hex, 'hex');
const target = { width: 6, height: 4, maxBytes: 1024 };
// A 6 x 4 RGB PNG with no alpha or metadata.
const png = Buffer.from('89504e470d0a1a0a0000000d49484452000000060000000408020000002266d914' +
  '0000001149444154789c63f8ffe12c1a6220570800c34341a16a6ffcec0000000049454e44ae426082', 'hex');
// An opaque 6 x 4 WebP.
const webp = Buffer.from('52494646240000005745425056503820180000003001009d012a0600040002003425a400037000fefbfd5000', 'hex');

function setup({ stage = 'output-container', code = 'ATTACHMENT_WRITE_FAILED', nativeStatus = 0,
                 metadata = false, alpha = false } = {}) {
  const calls = [];
  const mime = alpha ? 'image/png' : 'image/jpeg';
  const data = alpha ? Buffer.from(oracle.cases[1].normalized.hex, 'hex') : webp;
  frame = {
    sourceFacts: { width: 6, height: 4, orientation: 1, mimeType: mime, hasAlpha: alpha },
    async encode({ format, width, height, softMaxBytes }) {
      calls.push(format);
      assert.deepEqual({ width, height, maxBytes: softMaxBytes }, target);
      if (format === 'jpeg') throw Object.assign(new Error(stage), { code, stage, nativeStatus });
      const mimeType = 'image/webp';
      return { data, mimeType, quality: 85, encodedFacts: { mimeType, width, height, frameCount: 1,
        bitDepth: 8, orientation: 1, colorSpace: 'srgb', retainedMetadata: metadata, hasAlpha: alpha } };
    },
    close() { calls.push('close'); },
  };
  inspect = () => frame.sourceFacts;
  open = () => frame;
  return calls;
}

test('the old HAP scanner receives JFIF first without losing the picker Exif segment or changing the input', async () => {
  const calls = setup();
  // A complete APP1 with little-endian IFD0 orientation 1, ahead of the original APP0.
  const exif = Buffer.from('ffe1002245786966000049492a0008000000010012010300010000000100000000000000', 'hex');
  const original = Buffer.concat([input.subarray(0, 2), exif, input.subarray(2)]);
  const reordered = Buffer.concat([input.subarray(0, 20), exif, input.subarray(20)]);
  const picked = Buffer.from(original);
  const seen = [];
  inspect = data => {
    seen.push('inspect');
    assert.deepEqual(data, reordered);
    return { ...frame.sourceFacts, retainedMetadata: true };
  };
  open = data => {
    seen.push('open');
    assert.deepEqual(data, reordered);
    return frame;
  };
  assert.equal((await codec.probe(picked)).carriesMetadata, true);
  await assert.rejects(codec.detect(picked, { maxPixels: 23 }), { code: 'IMAGE_TOO_MANY_PIXELS' });
  await codec.detect(picked, { maxPixels: 24 });
  assert.equal((await codec.encode(picked, target)).mediaType, 'image/webp');
  assert.deepEqual(seen, ['inspect', 'inspect', 'inspect', 'open', 'open']);
  assert.deepEqual(calls, ['close', 'jpeg', 'webp', 'close']);
  assert.deepEqual(picked, original);
  // A different orientation reaches the decoder intact and swaps the display axes.
  picked.writeUInt16LE(6, 2 + 28);
  reordered.writeUInt16LE(6, 20 + 28);
  frame.sourceFacts.orientation = 6;
  const detected = await codec.detect(picked, { maxPixels: 24 });
  assert.deepEqual([detected.width, detected.height], [4, 6]);
});

test('an unrelated marker or truncated JFIF must still reach native validation unchanged', async () => {
  const leading = Buffer.from('ffd8ffe10008457869660000', 'hex');
  const jfif = input.subarray(2, 20);
  for (const bytes of [input, leading, Buffer.concat([leading, jfif.subarray(0, 12)]),
    Buffer.concat([leading, Buffer.from('ffe30002', 'hex'), jfif])]) {
    inspect = data => {
      assert.deepEqual(data, bytes);
      throw Object.assign(new Error('refused'), { code: 'INVALID_IMAGE', stage: 'container-scan' });
    };
    await assert.rejects(codec.probe(bytes), { stage: 'container-scan' });
  }
});

test('an opaque PNG can still become verified WebP when the JPEG output scanner rejects the result', async () => {
  for (const [code, stage] of [
    ['INVALID_IMAGE', 'output-container-scan'],
    ['OHOS_IMAGE_CODEC_UNAVAILABLE', 'output-container-scan'],
    ['OHOS_IMAGE_CODEC_UNAVAILABLE', 'output-container-facts-unknown'],
  ]) {
    const calls = setup({ code, stage });
    frame.sourceFacts.mimeType = 'image/png';
    assert.equal((await codec.encode(png, target)).mediaType, 'image/webp');
    assert.deepEqual(calls, ['jpeg', 'webp', 'close']);
  }
  const calls = setup({ code: 'INVALID_IMAGE', stage: 'source-decode' });
  await assert.rejects(codec.encode(input, target), { stage: 'source-decode' });
  assert.deepEqual(calls, ['jpeg', 'close']);
});

test('an opaque JPEG rejected by output verification can use a verified WebP from the same frame', async () => {
  const calls = setup();
  const result = await codec.encode(input, target);
  assert.equal(result.mediaType, 'image/webp');
  assert.deepEqual(Buffer.from(result.data), webp);
  assert.deepEqual(calls, ['jpeg', 'webp', 'close']);
});

test('the alternate format must still pass all output checks', async () => {
  const calls = setup({ metadata: true });
  await assert.rejects(codec.encode(input, target), { stage: 'encoded-facts' });
  assert.deepEqual(calls, ['jpeg', 'webp', 'close']);
});

test('an explicit NDK JPEG encoding failure can retry the same frame once as WebP', async () => {
  const calls = setup({ stage: 'pack-data', nativeStatus: 7800301 }); // IMAGE_ENCODE_FAILED
  const result = await codec.encode(input, target);
  assert.equal(result.mediaType, 'image/webp');
  assert.deepEqual(Buffer.from(result.data), webp);
  assert.deepEqual(calls, ['jpeg', 'webp', 'close']);
});

test('other failures keep their native cause and alpha sources go straight to WebP', async () => {
  for (const [stage, nativeStatus] of [['pack-data', 0], ['pack-data', 7600103], ['packing-mime', 7800301]]) {
    const calls = setup({ stage, nativeStatus });
    await assert.rejects(codec.encode(input, target), { stage, nativeStatus });
    assert.deepEqual(calls, ['jpeg', 'close']);
  }
  const alphaCalls = setup({ alpha: true });
  const result = await codec.encode(Buffer.from(oracle.cases[1].input.hex, 'hex'), target);
  assert.equal(result.hasAlpha, true);
  assert.deepEqual(alphaCalls, ['webp', 'close']);
});
