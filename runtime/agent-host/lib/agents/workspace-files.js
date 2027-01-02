// Read-only file panel for a live Agent. The Hub, never a request, supplies
// the session directory. Both the named path and the resolved file stay in it.
import { constants } from 'node:fs';
import { lstat, open, readdir, realpath } from 'node:fs/promises';
import { isAbsolute, parse, relative, resolve, sep } from 'node:path';
import { AgentError } from './errors.js';
import { inside } from './instruction-files.js';

const denied = () => new AgentError('workspace-file/outside-workspace', 'not a public workspace file');
const missing = () => new AgentError('workspace-file/not-found', 'no such workspace file');
const privateFile = /^(?:\.|id_(?:rsa|dsa|ecdsa|ed25519)(?:\.|$)|(?:credentials?|secrets?|tokens?|passwords?|private[-_]?key)(?:\.|$))|\.(?:key|p12|pfx|pem|jks|kdbx)$/i;
// A timestamp is an ordinary POSIX name. A colon can open a stream on NTFS.
const visible = name => !privateFile.test(name) && !/[\x00-\x1f\\]/.test(name) && (sep === '/' || !name.includes(':'));

function check(root, target) {
  if (!inside(root, target)) throw denied();
  if (target === root) return;
  const names = relative(root, target).split(sep);
  // What the App itself sent (file-upload.js) can be looked at again, one file at a time.
  const sent = names.length === 3 && names[0] === '.dsh-go' && names[1] === 'uploads';
  if (!(sent ? names.slice(2) : names).every(visible)) throw denied();
}

async function entries(folder) {
  return (await readdir(folder, { withFileTypes: true })).filter(e => visible(e.name) && (e.isFile() || e.isDirectory()));
}

async function search(root, query) {
  const matches = [], folders = [root];
  for (let i = 0; i < folders.length && i < 256; i++) {
    for (const item of await entries(folders[i]).catch(() => [])) {
      const file = resolve(folders[i], item.name);
      if (item.isDirectory() && folders.length < 256) folders.push(file);
      if (!item.name.toLowerCase().includes(query)) continue;
      matches.push({ path: relative(root, file).split(sep).join('/'), kind: item.isDirectory() ? 'directory' : 'file' });
      if (matches.length === 100) return matches;
    }
  }
  return matches;
}

export async function readAgentWorkspace(cwd, { method, path, query, range }) {
  if (!cwd || !isAbsolute(cwd) || cwd === parse(cwd).root) throw denied();
  const root = await realpath(cwd);
  if (root === parse(root).root || root.split(sep).some(s => /^\.(ssh|gnupg|aws|kube)$/i.test(s))) throw denied();
  if (method === 'search') {
    if (typeof query !== 'string') throw new AgentError('bad-request', 'search query required');
    return search(root, query.trim().toLowerCase());
  }
  if (typeof path !== 'string' || path.includes('\0') || /^[a-z][a-z+.-]+:|^[/\\]{2}/i.test(path)) throw denied();
  const request = resolve(cwd, path);
  check(cwd, request);
  const file = await realpath(request).catch(() => { throw missing(); });
  check(root, file);
  const info = await lstat(file, { bigint: true });
  if (method === 'list') {
    if (!info.isDirectory()) throw new AgentError('workspace-file/not-directory', 'not a directory');
    const children = await entries(file);
    // Carry times for the same first 120 files as the phone panel. Avoid
    // making a separate round trip over SSH for each one.
    let timed = 0;
    const listed = await Promise.all(children.slice(0, 2000).map(async e => {
      const child = { name: e.name, type: e.isDirectory() ? 'directory' : 'file' };
      if (!e.isFile() || timed++ >= 120) return child;
      const details = await lstat(resolve(file, e.name)).catch(() => null);
      if (!details?.isFile()) return child;
      return { ...child, size: details.size, mtimeMs: Math.trunc(details.mtimeMs) };
    }));
    return { path: relative(root, file).split(sep).join('/'), entries: listed, truncated: children.length > listed.length };
  }
  if (method === 'read' && info.isDirectory()) throw new AgentError('workspace-file/is-directory', 'path is a directory');
  if (!info.isFile()) throw missing();
  const meta = { absolutePath: request, bytes: Number(info.size), version: [info.dev, info.ino, info.size, info.mtimeNs, info.ctimeNs].join(':') };
  if (method === 'stat') return meta;
  if (method !== 'read' && method !== 'readBytes') throw new AgentError('bad-request', 'unknown workspace operation');
  const { offset, length, limit } = range ?? {};
  const size = method === 'read' ? limit : length;
  if (!Number.isSafeInteger(offset) || offset < (method === 'read' ? 1 : 0) || !Number.isSafeInteger(size) || size < 1) {
    throw new AgentError('bad-request', 'invalid file range');
  }
  const fd = await open(file, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  try {
    const current = await fd.stat({ bigint: true });
    if (!current.isFile() || current.ino !== info.ino || current.dev !== info.dev || current.ctimeNs !== info.ctimeNs) throw denied();
    if (method === 'read') {
      if (current.size > 2 * 1024 * 1024) throw new AgentError('workspace-file/too-large', 'text is too large to preview');
      const text = await fd.readFile('utf8');
      const lines = text ? text.split(/\r?\n/) : [];
      if (lines.at(-1) === '') lines.pop();
      const page = lines.slice(offset - 1, offset - 1 + Math.min(limit, 5000));
      return { ...meta, text: page.join('\n'), lines: page.length, offset, eof: offset - 1 + page.length >= lines.length };
    }
    const buffer = Buffer.alloc(Math.min(length, 1024 * 1024));
    const { bytesRead } = await fd.read(buffer, 0, buffer.length, offset);
    return { ...meta, offset, data: buffer.subarray(0, bytesRead).toString('base64'), eof: offset + bytesRead >= meta.bytes };
  } finally { await fd.close(); }
}
