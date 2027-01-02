import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source = readFileSync('assets/web/dsh_web_export.js', 'utf8');
const origin = 'http://127.0.0.1:3080';
const route = 'api/session.export?sessionId=s%201&includeDescendants=true';
function page(pageOrigin) {
  const original = [];
  const navigate = [];
  class Link extends URL {
    hasAttribute(name) { return name === 'download' && this.download != null; }
    click() { original.push(this.href); }
  }
  const window = {location: {origin: pageOrigin, assign: url => navigate.push(url)}};
  const install = vm.runInNewContext('(' + source + ')', {window, URLSearchParams, HTMLAnchorElement: Link});
  install(origin);
  const once = Link.prototype.click;
  install(origin);
  assert.equal(once, Link.prototype.click);
  function download(url, filename = 'dsh-session-s_1.zip') {
    const anchor = new Link(url, pageOrigin);
    anchor.download = filename;
    anchor.click();
  }
  return {original, navigate, download};
}
const dsh = page(origin);
dsh.download(route);
assert.deepEqual(dsh.navigate, [origin + '/' + route]);
assert.deepEqual(dsh.original, []);
dsh.download(route, null);
dsh.download('http://127.0.0.1:4080/' + route);
dsh.download('blob:' + origin + '/image');
dsh.download('api/session.markdown?sessionId=s1');
dsh.download('api/session.export?sessionId=s1&includeDescendants=false');
dsh.download('api/session.export?includeDescendants=true');
dsh.download(route + '&sessionId=other');
dsh.download(route + '&format=json');
dsh.download('http://name@127.0.0.1:3080/' + route);
assert.equal(dsh.original.length, 9);
assert.equal(dsh.navigate.length, 1);
const external = page('https://example.invalid');
external.download(origin + '/' + route);
assert.deepEqual(external.navigate, []);
assert.equal(external.original.length, 1);
