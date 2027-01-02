// Loaded before the local web front end, never on a remote Host or in Node.
// Older WebKit lacks several primitives used by its client modules.
(() => {
  const provide = (target, key, value) => {
    if (!(key in target)) Object.defineProperty(target, key, { value, configurable: true, writable: true });
  };
  provide(Object, 'hasOwn', (object, key) => Object.prototype.hasOwnProperty.call(object, key));
  provide(Promise, 'withResolvers', function () {
    const pair = {};
    pair.promise = new this((resolve, reject) => Object.assign(pair, { resolve, reject }));
    return pair;
  });
  provide(URL, 'canParse', (...args) => {
    try { new URL(...args); return true; } catch { return false; }
  });
  provide(AbortSignal, 'any', signals => {
    const controller = new AbortController();
    const sources = Array.from(signals);
    const stop = ({ target }) => {
      for (const source of sources) source.removeEventListener('abort', stop);
      controller.abort(target.reason);
    };
    const target = sources.find(source => source.aborted);
    if (target) stop({ target });
    else for (const source of sources) source.addEventListener('abort', stop);
    return controller.signal;
  });
  function at(index) {
    const offset = Math.trunc(index) || 0;
    const i = offset < 0 ? this.length + offset : offset;
    if (i >= 0 && i < this.length) return this[i];
  }
  provide(String.prototype, 'at', at);
  provide(Array.prototype, 'at', at);
  provide(Array.prototype, 'toSorted', function (compare) { return Array.from(this).sort(compare); });
  provide(Array.prototype, 'toReversed', function () { return Array.from(this).reverse(); });
  provide(Array.prototype, 'findLastIndex', function (predicate, thisArg) {
    for (let i = this.length - 1; i >= 0; --i) {
      if (predicate.call(thisArg, this[i], i, this)) return i;
    }
    return -1;
  });
  provide(Array.prototype, 'findLast', function (predicate, thisArg) {
    const index = this.findLastIndex(predicate, thisArg);
    if (index >= 0) return this[index];
  });
})();
