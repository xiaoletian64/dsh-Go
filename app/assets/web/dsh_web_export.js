// The official session-log exporter preflights its ZIP with HEAD, then clicks
// a detached <a download>. A document click listener cannot see that anchor.
// Let the app's normal navigation delegate offer the native export page.
// Other links, Blob URLs and upload inputs keep the browser's behavior.
function dshSessionExport(origin) {
  if (window.location.origin !== origin || window.__dshSessionExport) return;
  var link = HTMLAnchorElement.prototype;
  var click = link.click;
  link.click = function () {
    if (this.hasAttribute('download') && this.origin === origin && !this.username && !this.password &&
        this.pathname === '/api/session.export') {
      var query = new URLSearchParams(this.search);
      if (Array.from(query).length === 2 && query.get('sessionId') && query.get('includeDescendants') === 'true') {
        window.location.assign(this.href);
        return;
      }
    }
    return click.apply(this, arguments);
  };
  window.__dshSessionExport = true;
}
