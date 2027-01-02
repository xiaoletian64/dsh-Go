// The official sidebar's drawer, seen from the app. Injected by dsh-app's
// WebView page after every load (idempotent): it only reports, and only when
// the official layout turns the sidebar into a drawer (phone widths) — the
// app's own phone layout has its own drawer (dsh_web_phone.js).
//
// The app's marker sits in DSH Web's leading seat, over the page's own header
// row; the sidebar, opened, slides over that row. So the marker steps aside
// while the sidebar is up instead of covering the sidebar's brand and rows.
(function () {
  if (window.__dshAppSidebar) return;

  var CHANNEL = 'DshAppSidebar';

  function frame() {
    return document.querySelector('[data-slot="root"] > [class*="_frame"]');
  }

  // The drawer is up while the frame keeps it open: the official layout puts
  // `data-sidebar-drawer` on the frame at phone widths and folds the sidebar
  // away with `data-sidebar-collapsed`. Wider windows show the sidebar as a
  // column (no drawer): nothing to cover, so that reads as closed.
  //
  // The app's own phone layout sets `html[data-dsh-app-layout="drawer"]`; its
  // drawer is the app's (dsh_web_phone.js, dsh_web_phone.css) and the marker
  // sits below it, so only the official layout's drawer counts here.
  function open() {
    if (document.documentElement.getAttribute('data-dsh-app-layout') === 'drawer') return false;
    var f = frame();
    return !!f && f.hasAttribute('data-sidebar-drawer') && !f.hasAttribute('data-sidebar-collapsed');
  }

  function send(message) {
    try {
      var channel = window[CHANNEL];
      if (channel && channel.postMessage) channel.postMessage(message);
    } catch (e) {
      // No channel (an old shell): nothing to tell.
    }
  }

  // Closed to start with: the app's marker is up before the page says
  // otherwise, and a load that finishes on an error page never says.
  var last = false;
  function report() {
    var now = open();
    if (now === last) return;
    last = now;
    send(now ? 'open' : 'closed');
  }

  // The frame can be replaced when the page rebuilds its layout; keep the
  // attribute watch on whichever frame is there, and report the new state.
  var watched = null;
  // The bundled frontend uses both ?. and ?? (Chromium 80). An older
  // parser fails before the loader can put an error on the screen.
  var chrome = /(?:Chrome|Chromium)\/(\d+)/.exec((window.navigator || {}).userAgent || '');
  var legacy = chrome && Number(chrome[1]) < 80 && !frame();
  if (legacy) send('legacyWebView');
  // Some Android WebViews parse optional chaining but still lack APIs
  // used by the client loader. Report only on a failed or empty boot.
  var abort = window.AbortSignal || {};
  var missingAbort = chrome && typeof (abort.prototype || {}).throwIfAborted !== 'function';
  function missingBootApi(error) {
    if (!chrome) return false;
    if (missingAbort && error.includes('throwIfAborted is not a function')) return true;
    return ['any', 'timeout'].some(function (key) {
      return typeof abort[key] !== 'function' && error.includes('AbortSignal.' + key + ' is not a function');
    }) || ['findLast', 'toSorted', 'toReversed'].some(function (key) {
      return typeof Array.prototype[key] !== 'function' && error.includes('.' + key + ' is not a function');
    });
  }
  var missingClone = typeof window.structuredClone !== 'function';
  var reported = false;
  function bootNotice(reason) {
    if (reported) return;
    reported = true;
    send(reason);
  }
  // A browser can return 200 for every resource yet fail before the loader
  // even starts. Only flag a still-empty mount point, never an error screen
  // or an in-progress plugin boot. A late mount can still finish normally.
  if (!legacy && !frame()) {
    window.setTimeout(function () {
      if (document.hidden || frame() || document.querySelector('[data-dsh-boot]')) return;
      var root = document.getElementById('root');
      if (root && !root.firstElementChild && !root.textContent.trim()) {
        bootNotice(missingAbort || (chrome && missingClone) ? 'legacyWebView' : 'emptyRoot');
      }
    }, 10000);
  }
  // A plugin can stay pending without raising an error. The official loader
  // updates the spinner's inline arc as plugins activate. Count visible time
  // since that changed, then offer a retry without interrupting the boot.
  var spinner = null;
  var slowNotice = false;
  var slowTimer;
  var arc;
  var progress = new MutationObserver(function () {
    if (!spinner) return;
    var next = spinner.getAttribute('style');
    if (next === arc) return;
    arc = next;
    if (slowNotice) watchSpinner(null);
    else armRetry();
  });
  function armRetry() {
    window.clearTimeout(slowTimer);
    if (!spinner || document.hidden || slowNotice) return;
    slowTimer = window.setTimeout(function () {
      if (document.hidden || reported || frame()) return;
      slowNotice = true;
      send('pluginBootSlow');
    }, 30000);
  }
  function watchSpinner(next) {
    if (spinner === next) return;
    // Keep watching after the notice so a late mount, failure or renewed
    // progress clears the retry action. Offer it only once per document.
    if (slowNotice) {
      if (!spinner) return;
      send('pluginBootClear');
      next = null;
    }
    spinner = next;
    arc = spinner && spinner.getAttribute('style');
    progress.disconnect();
    if (spinner) {
      progress.observe(spinner, { attributes: true, attributeFilter: ['style'] });
      document.addEventListener('visibilitychange', armRetry);
    } else {
      document.removeEventListener('visibilitychange', armRetry);
    }
    armRetry();
  }
  // Opening a conversation can fail after the shell mounted. One signal
  // per kind, without passing error text, URLs or rejection values to the app.
  function pageFailure(event) {
    var script = event.type === 'error';
    send(script ? 'scriptError' : 'promiseRejected');
    if (!chrome) return;
    var reason = script ? event.message : event.reason;
    if (reason instanceof Error) reason = reason.message;
    if (typeof reason === 'string' &&
        (missingBootApi(reason) || (missingClone && reason.includes('structuredClone is not defined')))) {
      bootNotice('legacyWebView');
    }
  }
  var checkBoot = !legacy;
  var frameObserver = new MutationObserver(report);
  function bind() {
    var f = frame();
    // A failed plugin boot leaves the official loader in place instead of
    // mounting a frame. Only send a fixed signal, never the page's text.
    if (checkBoot && f) {
      checkBoot = false;
      watchSpinner(null);
      window.addEventListener('error', pageFailure, { once: true });
      window.addEventListener('unhandledrejection', pageFailure, { once: true });
    }
    if (checkBoot && !reported) {
      var boot = document.querySelector('[data-dsh-boot]');
      watchSpinner(boot && boot.querySelector('[data-dsh-boot-spinner]'));
      if (boot && boot.textContent.includes('Failed to load plugins')) {
        if (missingClone && boot.textContent.includes('structuredClone is not defined')) {
          bootNotice('missingStructuredClone');
        } else if (missingBootApi(boot.textContent)) {
          bootNotice('legacyWebView');
        } else if (boot.textContent.includes('web boot:') && boot.textContent.includes(': import failed')) {
          bootNotice('pluginImportFailed');
        }
      }
    }
    if (f === watched) return;
    frameObserver.disconnect();
    watched = f;
    if (f) {
      frameObserver.observe(f, {
        attributes: true,
        attributeFilter: ['data-sidebar-drawer', 'data-sidebar-collapsed'],
      });
    }
    report();
  }

  // Page load can finish before React mounts the root slot. Watch from the
  // document so a late root (or its replacement) also gets a frame listener.
  new MutationObserver(bind).observe(document.documentElement, { childList: true, subtree: true });
  new MutationObserver(report).observe(document.documentElement, {
    attributes: true,
    attributeFilter: ['data-dsh-app-layout'],
  });
  window.__dshAppSidebar = true;
  bind();
})();
