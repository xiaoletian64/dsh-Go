import { mountWhaleIsland, postBridgeMessage } from './main.js';
import { DEFAULT_DNA, normalizeDna } from './dna.js';

function parseBootConfig() {
  const params = new URLSearchParams(window.location.search);
  const cfg = {
    serialNo: params.has('serialNo') ? Number(params.get('serialNo')) : 42,
    handle: params.get('handle') || 'stargazer',
    daysTogether: params.has('days') ? Number(params.get('days')) : 108,
    starLit: params.has('starLit') ? params.get('starLit') !== '0' && params.get('starLit') !== 'false' : true,
    quality: params.get('quality') || 'auto',
    dna: { ...DEFAULT_DNA },
  };
  for (const key of [
    'theme', 'layout', 'windowStyle', 'whalePalette', 'whaleAccessory',
    'accentPalette', 'plantStyle', 'heroProp', 'defaultMood',
  ]) {
    if (params.has(key)) cfg.dna[key] = params.get(key);
  }
  cfg.dna = normalizeDna(cfg.dna);
  if (params.has('mood')) cfg.mood = params.get('mood');

  // The HUD ships hidden; only the standalone page in a desktop browser turns it on.
  // Inside the Flutter WebView the app draws its own chrome, so leave it off.
  const embedded = params.get('embed') === '1' || params.get('hud') === '0';
  cfg.embedded = embedded;
  if (!embedded) document.getElementById('hudLayer')?.classList.add('standalone');
  return cfg;
}

const stageEl = document.getElementById('stage');
mountWhaleIsland(stageEl, parseBootConfig()).catch((err) => {
  console.error('Whale Island boot error:', err);
  // Send the same fixed causes as the app's page probe, even when the
  // renderer fails before the page finishes loading.
  const message = typeof FinalizationRegistry !== 'function' || typeof WeakRef !== 'function'
    ? 'missing_js_features'
    : typeof WebGL2RenderingContext === 'undefined' ? 'missing_webgl2' : 'stage_error';
  postBridgeMessage({ type: 'error', message });
  document.body.textContent = message;
});
