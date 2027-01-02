import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const stage = readFileSync(new URL('../../app/assets/companion/stage.js', import.meta.url), 'utf8');
const float = readFileSync(new URL('../../app/assets/companion/float.js', import.meta.url), 'utf8');
const scene = readFileSync(new URL('../../app/assets/companion/scene.js', import.meta.url), 'utf8');

async function canvasAllocation(search, pixelRatio = 3, recording) {
  const options = [];
  const messages = [];
  const events = {};
  const makeCanvas = () => ({
    clientWidth: 390, clientHeight: 844, width: 0, height: 0,
    getBoundingClientRect: () => ({ left: 0, top: 0, width: 390, height: 844 }),
    events: {},
    addEventListener(type, handler) { this.events[type] = handler; },
    getContext(type, attributes) {
      if (type === '2d') return { setTransform() {}, clearRect() {} };
      options.push(attributes);
      return { canvas: this, getContextAttributes: () => ({ alpha: true }), ...recording?.gl };
    },
  });
  const canvases = { stage: makeCanvas(), fx: makeCanvas() };
  const context = vm.createContext({
    URL, URLSearchParams, TextEncoder, AbortController, performance: recording?.clock ?? performance, Path2D: class {},
    setInterval: () => 0, clearInterval() {}, requestAnimationFrame: recording?.schedule, cancelAnimationFrame() {},
    location: { search, href: `http://127.0.0.1:1/fixture/app/index.html${search}` },
    document: {
      hidden: false, documentElement: { dataset: {} },
      getElementById: id => canvases[id] ?? { style: {} }, querySelector: () => ({}), addEventListener() {},
    },
    window: {
      devicePixelRatio: pixelRatio, addEventListener(type, handler) { events[type] = handler; },
      DshCompanion: { postMessage(message) { messages.push(JSON.parse(message)); } },
      CubismFw: {
        CubismUserModel: class { constructor() { if (recording) return recording.model; } },
        CubismMatrix44: class { setMatrix(m) { this.m = Array.from(m); } },
        Option: class {}, CubismFramework: { startUp() {}, initialize() {} },
        ...recording?.framework,
      },
    },
    // Stop at the external model boundary, after the real context and resize
    // paths run. This fixture does not claim to render Cubism or emulate a GPU.
    fetch: recording?.fetch ?? (async () => ({ ok: true, json: async () => ({}) })),
  });
  vm.runInContext(float, context);
  vm.runInContext(scene, context);
  if (recording?.scene) Object.assign(context.window.companionScene, recording.scene);
  vm.runInContext(stage, context);
  await new Promise(resolve => setImmediate(resolve));
  return { canvases, options, messages, events, stage: context.window.stage, ready: context.document.documentElement.dataset.ready };
}

test('a dense moc3 requests enough mask textures, sharing repeated and reordered sets', async () => {
  for (const [sets, textures, precise] of [[36, 1, false], [37, 2, false], [51, 2, false], [128, 4, false], [129, 4, true]]) {
    const masks = Array.from({ length: sets }, (_, i) => [i, i + 1]);
    masks.push([1, 0], [0, 1], []);
    if (sets === 51) {
      // #782: a large model with deep masks and many repeated drawables.
      masks[sets - 1] = Array.from({ length: 16 }, (_, i) => i);
      while (masks.length < 715) masks.push([...masks[masks.length % sets]].reverse());
    }
    const allocation = {};
    const renderer = {
      useHighPrecisionMask(value) { allocation.precise = value; },
      isUsingHighPrecisionMask: () => allocation.precise === true,
      setClippingMaskBufferSize(size) { allocation.size = size; },
      startUp() { throw new Error('fixture stops before drawing'); },
    };
    const framework = {
      CubismUserModel: class {
        loadModel() {
          this._model = {
            getDrawableMaskCounts: () => masks.map(m => m.length),
            getDrawableMasks: () => masks,
            getDrawableCount: () => masks.length,
            isUsingMasking: () => true,
          };
        }
        loadExpression() {}
        createRenderer(w, h, count) { allocation.textures = count; }
        getRenderer() { return renderer; }
      },
      CubismModelSettingJson: class {
        getModelFileName() { return 'fixture.moc3'; }
        getExpressionCount() { return 0; }
        getMotionGroupCount() { return 0; }
        getEyeBlinkParameterCount() { return 0; }
        getLipSyncParameterCount() { return 0; }
        getPhysicsFileName() {}
        getPoseFileName() {}
      },
    };
    const fetch = async () => ({
      ok: true, json: async () => ({ model: 'fixture.model3.json' }),
      arrayBuffer: async () => new Uint8Array([77, 79, 67, 51, 5]).buffer,
    });
    const room = await canvasAllocation('', 2, { framework, fetch });
    assert.equal(room.messages.at(-1).message, 'fixture stops before drawing');
    assert.equal(allocation.textures, textures);
    assert.equal(renderer.isUsingHighPrecisionMask(), precise);
    assert.equal(allocation.size, precise ? undefined : 1024);
  }
});

test('#2189 a low GPU room reports real startup progress and failures reach the app immediately', async () => {
  let released = 0;
  const model = { async load() { throw new Error('fixture model failed'); }, release() { released++; } };
  const room = await canvasAllocation('?gpuBudget=low', 2, { model });
  assert.equal(released, 1);
  assert.deepEqual(room.messages, [{ type: 'loading' }, { type: 'error', message: 'fixture model failed' }]);
  const scene = { resize() { throw new Error('fixture scene failed'); } };
  const broken = await canvasAllocation('', 2, { scene });
  assert.deepEqual(broken.messages, [{ type: 'error', message: 'fixture scene failed' }]);
});

test('#2164 a context lost during loading never reports a blank room as ready', async () => {
  const model = {
    async load(gl) { gl.canvas.events.webglcontextlost({ preventDefault() {} }); },
    adapt() {}, setRenderTargetSize() {}, startExpression() {},
    getRenderer: () => ({ setModelColor() {} }),
    core: { getModel: () => ({ parameters: { count: 0 }, drawables: { count: 0 }, parts: { count: 0 } }) },
    expressions: new Map(), motions: new Map(), alias: new Map(), ruleAlias: new Map(), tailIds: [], hitZones: [],
  };
  const room = await canvasAllocation('?hour=12&reduceMotion=1', 2, { model });
  assert.deepEqual(room.messages.map(m => m.type), ['contextLost']);
  assert.equal(room.ready, undefined);
});

test('iPhone budget reaches both canvases before model allocation and disables MSAA', async () => {
  const { canvases, options } = await canvasAllocation('?dpr=1.5&antialias=0&maxTexture=2048');
  for (const canvas of Object.values(canvases)) {
    assert.equal(canvas.width, 585);
    assert.equal(canvas.height, 1266);
  }
  assert.equal(options[0].antialias, false);
  assert.equal(options[0].preserveDrawingBuffer, false);
  assert.equal(options[0].depth, false);
});

test('without a budget the model draws at the screen density up to 3x, its marks at 2x', async () => {
  const { canvases, options } = await canvasAllocation('');
  assert.equal(canvases.stage.width, 1170);
  assert.equal(canvases.stage.height, 2532);
  assert.equal(canvases.fx.width, 780);
  assert.equal(canvases.fx.height, 1688);
  assert.equal(options[0].antialias, false);
  const dense = await canvasAllocation('', 4);
  assert.equal(dense.canvases.stage.width, 1170);
  const lowDensity = await canvasAllocation('', 1);
  assert.equal(lowDensity.options[0].antialias, true);
});

test('she starts at the resolution her last visit settled on, never below half', async () => {
  for (const [given, width] of [['0.7', 819], ['0.1', 585], ['2', 1170], ['nope', 1170]]) {
    const { canvases } = await canvasAllocation(`?quality=${given}`);
    assert.equal(canvases.stage.width, width, `quality=${given}`);
    // Her marks keep their own density.
    assert.equal(canvases.fx.width, 780);
  }
});

test('#2194 scene and props occupy the viewport on WebViews without CSS inset', () => {
  const css = readFileSync(new URL('../../app/assets/companion/stage.css', import.meta.url), 'utf8');
  const rules = [...css.replace(/\/\*[^]*?\*\//g, '').matchAll(/([^{}]+)\{([^}]+)\}/g)];
  for (const layer of ['.scene', '.water', '.props', '.vignette', '.shafts', '#stage', '#fx']) {
    const style = rules.filter(([, selectors]) => selectors.split(',').some(s => s.trim() === layer))
      .map(([, , declarations]) => declarations).join('\n');
    for (const side of ['top', 'right', 'bottom', 'left']) {
      assert.ok(style.includes(`${side}:`), `${layer} needs a ${side} edge`);
    }
  }
});

test('a low GPU budget takes the blur and blend layers away before the first paint', () => {
  const css = readFileSync(new URL('../../app/assets/companion/stage.css', import.meta.url), 'utf8');
  const low = [...css.matchAll(/html\[data-gpu-budget='low'\][^{]*\{[^}]*\}/g)].map((m) => m[0]).join('\n');
  assert.match(low, /\.shafts\s*\{\s*mix-blend-mode:\s*normal;/);
  for (const part of ['.shafts i', '.whale', '.reef']) assert.ok(low.includes(part), part);
  assert.equal((low.match(/filter:\s*none/g) ?? []).length, 2);
});

test('nothing in the room animates on a clock of its own', () => {
  // A CSS animation keeps the page compositing at the screen's full rate, and
  // Flutter re-blurring its glass over it, while she idles at 30 (stage.js `water`).
  const css = readFileSync(new URL('../../app/assets/companion/stage.css', import.meta.url), 'utf8');
  assert.doesNotMatch(css, /@keyframes|\banimation\s*:/);
});


test('floating models keep native screen density while an explicit device budget still wins', async () => {
  const native = await canvasAllocation('?mode=float', 3);
  assert.equal(native.canvases.stage.width, 1170);
  assert.equal(native.canvases.stage.height, 2532);
  const capped = await canvasAllocation('?mode=float', 5);
  assert.equal(capped.canvases.stage.width, 1560);
  const budget = await canvasAllocation('?mode=float&dpr=1.5&antialias=0', 3);
  assert.equal(budget.canvases.stage.width, 585);
  assert.equal(budget.options[0].antialias, false);
});

async function mouthFrames() {
  let now = 0;
  let nextFrame;
  let mouth;
  const recorded = new Error('stop before GPU draw');
  const emptyModel = { parameters: { count: 0 }, drawables: { count: 0 }, parts: { count: 0 } };
  const model = {
    async load() {}, adapt() {}, setRenderTargetSize() {}, startExpression() {},
    getRenderer: () => ({ setModelColor() {} }), core: { getModel: () => emptyModel },
    expressions: new Map(), motions: new Map(), alias: new Map(), ruleAlias: new Map(),
    tailIds: [], hitZones: [], set() {},
    add(id, value) { if (id === 'ParamMouthOpenY') mouth = value; },
    tick(dt, animation) {
      animation.before(this, dt);
      throw recorded;
    },
  };
  const { stage, ready } = await canvasAllocation('?hour=12&reduceMotion=1', 2, {
    model, clock: { now: () => now }, schedule: (callback) => { nextFrame = callback; return 1; },
  });
  assert.equal(ready, '1');
  return {
    command: message => stage.command(message),
    frame() {
      now += 40;
      mouth = undefined;
      assert.throws(() => nextFrame(now), error => error === recorded);
      assert.equal(typeof mouth, 'number');
      return mouth;
    },
  };
}

test('a recorded silent clip replaces the previous text rhythm through its last frame', async () => {
  const room = await mouthFrames();
  room.command({ type: 'say', chars: 100 });
  room.command({ type: 'loudness', levels: [0, 0, 0, 0], frameMs: 40 });
  assert.deepEqual(Array.from({ length: 8 }, () => room.frame()), Array(8).fill(0));
  room.command({ type: 'say', chars: 8 });
  assert.ok(room.frame() > 0);
});

test('a measured voice fades the previous pose and still opens on its own sound', async () => {
  const room = await mouthFrames();
  room.command({ type: 'say', chars: 100 });
  const previous = room.frame();
  assert.ok(previous > 0);
  room.command({ type: 'loudness', levels: [0, 0, 0, 0.9, 0, 0], frameMs: 40 });
  const quiet = room.frame(), quieter = room.frame(), sound = room.frame();
  assert.ok(quiet > 0 && quiet < previous);
  assert.ok(quieter < quiet);
  assert.ok(sound > quieter);
});

test('an unreadable loudness sample leaves the text rhythm available', async () => {
  const room = await mouthFrames();
  room.command({ type: 'say', chars: 24 });
  room.command({ type: 'loudness', levels: [NaN], frameMs: 40 });
  assert.ok(room.frame() > 0);
});

test("settled in the full log's window she draws at thirty, even while she speaks", async () => {
  let now = 0;
  let nextFrame;
  const recorded = new Error('stop before GPU draw');
  const emptyModel = { parameters: { count: 0 }, drawables: { count: 0 }, parts: { count: 0 } };
  const model = {
    async load() {}, adapt() {}, setRenderTargetSize() {}, startExpression() {},
    getRenderer: () => ({ setModelColor() {} }), core: { getModel: () => emptyModel, getDrawableCount: () => 0 },
    expressions: new Map(), motions: new Map(), alias: new Map(), ruleAlias: new Map(),
    tailIds: [], hitZones: [], set() {}, add() {},
    tick() { throw recorded; },
  };
  const { stage, ready } = await canvasAllocation('?hour=12&reduceMotion=1', 2, {
    model, clock: { now: () => now }, schedule: (callback) => { nextFrame = callback; return 1; },
  });
  assert.equal(ready, '1');
  // Frames offered every 20 ms: how many of them she draws.
  const drawn = (offered) => {
    let count = 0;
    for (let i = 0; i < offered; i++) {
      now += 20;
      try {
        nextFrame(now);
      } catch (error) {
        if (error !== recorded) throw error;
        count++;
      }
    }
    return count;
  };
  stage.command({ type: 'say', chars: 100 });
  assert.equal(drawn(10), 10, 'speaking in her room: sixty');
  stage.command({ type: 'place', mode: 'portrait', cx: 195, cy: 82, r: 38 });
  assert.equal(drawn(10), 5, 'in the window: thirty');
  stage.command({ type: 'place', mode: 'room' });
  assert.equal(drawn(10), 10, 'back in her room: sixty again');
});

test("her ball centres on what it shows of her, then on where the person moved her", async () => {
  let now = 0;
  let nextFrame;
  const recorded = new Error('stop at the draw');
  const emptyModel = { parameters: { count: 0 }, drawables: { count: 0 }, parts: { count: 0 } };
  // Her body across -0.5…0.5 from her feet (-1) to the top of her head (1),
  // and a tail far out to one side near her feet, under what the ball shows.
  const drawables = [[-0.5, -1, 0.5, -1, 0.5, 1, -0.5, 1], [0.4, -0.95, 1.5, -0.9, 1.5, -0.8]];
  let view = null;
  const model = {
    async load() {}, adapt() {}, setRenderTargetSize() {}, startExpression() {},
    getRenderer: () => ({ setModelColor() {} }),
    core: {
      getModel: () => emptyModel,
      getDrawableCount: () => drawables.length,
      getDrawableOpacity: () => 1,
      getDrawableDynamicFlagIsVisible: () => true,
      getDrawableVertices: (i) => drawables[i],
    },
    matrix: { transformX: (x) => x, transformY: (y) => y },
    expressions: new Map(), motions: new Map(), alias: new Map(), ruleAlias: new Map(),
    tailIds: [], hitZones: [], set() {}, add() {}, tick() {},
    draw(projection) { view = projection.m; throw recorded; },
  };
  const gl = { viewport() {}, clearColor() {}, clear() {}, enable() {}, blendFunc() {}, isContextLost: () => false };
  const { stage } = await canvasAllocation('?hour=12&reduceMotion=1', 2, {
    model, gl, clock: { now: () => now }, schedule: (callback) => { nextFrame = callback; return 1; },
  });
  const frame = () => {
    view = null;
    for (let i = 0; i < 3 && !view; i++) {
      now += 40;
      try {
        nextFrame(now);
      } catch (error) {
        if (error !== recorded) throw error;
      }
    }
    assert.ok(view, 'a frame was drawn');
    // Model space to the stage's CSS pixels (390 x 844), for her centre line
    // and a point at the top of her head.
    const [sx, , , , , sy, , , , , , , tx, ty] = view;
    return { x: ((sx * 0 + tx + 1) / 2) * 390, top: ((1 - (sy * 1 + ty)) / 2) * 844, scale: sx };
  };
  stage.command({ type: 'place', mode: 'portrait', cx: 195, cy: 82, r: 38 });
  const own = frame();
  assert.ok(Math.abs(own.x - 195) < 1e-6, `her middle at the ball's, not pulled toward her tail: ${own.x}`);
  assert.ok(own.top > 82 - 38 && own.top < 82, `the top of her head just inside the ball: ${own.top}`);
  stage.command({ type: 'place', mode: 'portrait', cx: 195, cy: 82, r: 38, dx: 0.5, dy: -0.25, zoom: 2 });
  const moved = frame();
  assert.ok(Math.abs(moved.x - (195 + 19)) < 1e-6, `moved right half the ball's radius: ${moved.x}`);
  assert.ok(Math.abs(moved.scale / own.scale - 2) < 1e-9, 'twice her own framing');
  assert.ok(moved.top < own.top, 'grown, and moved up a quarter of it');
});

// Feed the real rendering loop a controllable frame clock. Cubism and the GPU
// are inert, so the only performance changes are those introduced here.
async function qualityFrames(search = '', lifecycle = {}) {
  let now = 0;
  let next;
  const empty = { parameters: { count: 0 }, drawables: { count: 0 }, parts: { count: 0 } };
  const model = {
    async load() {}, adapt() {}, setRenderTargetSize() {}, startExpression() {}, stopMotions() {},
    getRenderer: () => ({ setModelColor() {} }), core: { getModel: () => empty, getDrawableCount: () => 0 },
    expressions: new Map(), motions: new Map(), alias: new Map(), ruleAlias: new Map(),
    tailIds: [], hitZones: [], set() {}, add() {}, tick() {}, draw() {}, release: lifecycle.release,
  };
  const gl = { viewport() {}, clearColor() {}, clear() {}, enable() {}, blendFunc() {}, isContextLost: () => false };
  const room = await canvasAllocation('?hour=12&reduceMotion=1' + search, 2, {
    model, gl: { ...gl, getExtension: lifecycle.getExtension }, scene: { step() {}, clear() {}, busy: () => false },
    clock: { now: () => now }, schedule(callback) { next = callback; return 1; },
  });
  assert.equal(room.ready, '1');
  return {
    command: room.stage.command, events: room.events, messages: room.messages,
    width: () => room.canvases.stage.width,
    saved: () => room.messages.filter(m => m.type === 'quality').map(m => m.value),
    advance(ms, period) {
      const end = now + ms;
      while (now < end) {
        now += period;
        next(now);
      }
    },
  };
}

for (const leave of ['dispose', 'pagehide']) {
  test('#2164 a room releases its model and GL context once on ' + leave + ', never when merely covered', async () => {
    const releases = [];
    const room = await qualityFrames('', {
      release() { releases.push('model'); },
      getExtension(name) {
        assert.equal(name, 'WEBGL_lose_context');
        return { loseContext() { releases.push('context'); } };
      },
    });
    room.command({ type: 'pause' });
    room.events.pagehide?.({ persisted: true });
    room.command({ type: 'resume' });
    assert.deepEqual(releases, []);
    if (leave === 'dispose') room.command({ type: 'dispose' });
    else room.events.pagehide?.({ persisted: false });
    assert.deepEqual(releases, ['model', 'context']);
    room.command({ type: 'dispose' });
    room.events.pagehide?.({ persisted: false });
    assert.deepEqual(releases, ['model', 'context']);
    assert.deepEqual(room.messages.map(m => m.type), ['ready']);
  });
}

test('#2164 leaving a loading room discards the pending model without a late ready or error', async () => {
  let complete;
  let released = 0;
  const model = {
    load: () => new Promise(resolve => { complete = resolve; }),
    release() { released++; },
  };
  const room = await canvasAllocation('?hour=12&reduceMotion=1', 2, { model });
  room.stage.command({ type: 'dispose' });
  complete();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(released, 1);
  assert.deepEqual(room.messages, []);
});

test('#1266 overlay and chat log frames do not lower or persist the room resolution', async () => {
  const room = await qualityFrames();
  room.advance(4000, 16);
  room.command({ type: 'covered', on: true });
  room.advance(9000, 180);
  room.command({ type: 'covered', on: false });
  room.command({ type: 'place', mode: 'top', share: 0.5 });
  room.advance(9000, 120);
  room.command({ type: 'place', mode: 'portrait', cx: 195, cy: 82, r: 38 });
  room.advance(9000, 120);
  room.command({ type: 'place', mode: 'room' });
  room.advance(2000, 16);
  assert.equal(room.width(), 780);
  assert.deepEqual(room.saved(), []);
});

test('#1274 a bare stage still adapts to sustained load and recovers at full speed', async () => {
  const room = await qualityFrames('&bare=1');
  room.advance(4000, 16);
  room.advance(2300, 120);
  room.command({ type: 'pause' });
  room.command({ type: 'resume' });
  room.advance(1400, 120);
  assert.deepEqual(room.saved(), [], 'slow frames on opposite sides of a pause are separate');
  room.advance(3200, 120);
  assert.deepEqual(room.saved(), [0.85]);
  assert.equal(room.width(), 663);
  room.advance(77000, 16);
  assert.equal(room.width(), 780);
  assert.deepEqual(room.saved(), [0.85, 1]);
});
