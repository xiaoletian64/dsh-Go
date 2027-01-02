// What a person says in a room along with words: pictures and files. A message carries a few,
// each small enough that all of it travels in one channel frame (4 MiB, base64 grows it by a third).
// The bytes stay on the host the person sent them to: the room's records pass on a description,
// never the bytes. Each file is kept in a folder of the room under the host's data directory,
// where the agents on this host can open it, and goes away with the room.
import { constants } from 'node:fs';
import { mkdir, open, readdir, readFile, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { dirname, extname, isAbsolute, join, relative, sep } from 'node:path';
import { AgentError } from './errors.js';
import { dimensions, MEDIA_TYPES } from './image-input.js';

export const FILE_LIMITS = { maxFiles: 6, maxFileBytes: 2 * 1024 * 1024, maxMessageBytes: 2.5 * 1024 * 1024 };
const MAX_NAME = 100;

/** What a person may preview of the files a task made: by extension, anything else is bytes. */
const MADE_TYPES = new Map([
  ...['md', 'txt', 'json', 'yaml', 'yml', 'js', 'ts', 'dart', 'py', 'go', 'rs', 'java', 'kt', 'c', 'cpp', 'h', 'sh', 'html', 'css', 'xml', 'toml'].map(ext => [ext, `text/${{ md: 'markdown', txt: 'plain', yml: 'yaml', js: 'javascript', ts: 'typescript', sh: 'x-shellscript' }[ext] ?? ext}`]),
  ['png', 'image/png'], ['jpg', 'image/jpeg'], ['jpeg', 'image/jpeg'], ['gif', 'image/gif'], ['webp', 'image/webp'], ['svg', 'image/svg+xml'], ['pdf', 'application/pdf'],
]);
export function madeType(name) {
  return MADE_TYPES.get(String(name).split('.').pop().toLowerCase()) ?? 'application/octet-stream';
}

/** The most of a made file one `room-made-read` returns. */
export const MADE_WINDOW = 1024 * 1024;
/** What a page may load from its folder. A page runs scripts, so what else lies there (keys, settings, sources) stays unread. */
const PAGE_ASSETS = new Set('html htm css js mjs json map txt csv xml svg png jpg jpeg gif webp avif ico bmp woff woff2 ttf otf wasm mp3 m4a ogg wav mp4 webm pdf md'.split(' '));
const extension = name => extname(name).slice(1).toLowerCase();
const loadable = segments => segments.every(each => each && !each.startsWith('.') && !/[\\\0]/.test(each)) && PAGE_ASSETS.has(extension(segments.at(-1)));

/** Where `asset` of the page at `page` really is; undefined when the page may not load it. */
async function assetPath(page, asset) {
  const segments = asset.split('/');
  if (!['html', 'htm'].includes(extension(page)) || !loadable(segments)) return undefined;
  const folder = await realpath(dirname(page)), real = await realpath(join(folder, ...segments));
  // A link counts as what it points at: `style.css` may be `.env`, or a file outside the folder (`..`).
  const inside = relative(folder, real);
  return !isAbsolute(inside) && loadable(inside.split(sep)) ? real : undefined;
}

/** Up to `length` bytes from `offset` of the made file at `path`, or of `asset` in the folder of that page. */
export async function readMade(path, { asset, offset, length }) {
  const full = asset === undefined ? path : await assetPath(path, asset).catch(() => undefined);
  // O_NONBLOCK: opening a named pipe would otherwise wait for a writer.
  const handle = full && await open(full, constants.O_RDONLY | constants.O_NONBLOCK).catch(() => undefined);
  if (!handle) throw notHere();
  try {
    let info = await handle.stat();
    if (!info.isFile()) throw notHere();
    if (asset !== undefined) {
      // A link may have taken the place of what was checked: what is open must be what the page may load now.
      const now = await assetPath(path, asset).then(real => real && stat(real)).catch(() => undefined);
      if (!now || now.ino !== info.ino || now.dev !== info.dev) throw notHere();
    }
    for (let tries = 0; ; tries++) {
      const bytes = Buffer.alloc(Math.min(length, Math.max(0, info.size - offset)));
      const { bytesRead } = await handle.read(bytes, 0, bytes.length, offset);
      // Written over meanwhile: these bytes are not of the version they would be told as.
      const after = await handle.stat();
      if (after.size === info.size && after.mtimeMs === info.mtimeMs) return { info, data: bytes.subarray(0, bytesRead) };
      if (tries === 2) throw new AgentError('file-changing', 'this file is being written');
      info = after;
    }
  } finally {
    await handle.close();
  }
}

export const notHere = () => new AgentError('not-found', 'this file is not on this host');
const bad = message => new AgentError('bad-request', message);

/** A file name, never a path: its last segment, safe on every system, with its extension kept when it is cut short. */
export function fileName(name) {
  let leaf = String(name ?? '').split(/[\\/]/).pop().replace(/[\x00-\x1f\x7f<>:"|?*]/g, '').replace(/^[.\s]+|[.\s]+$/g, '');
  if (leaf.length > MAX_NAME) {
    const dot = leaf.lastIndexOf('.'), ext = dot > 0 && leaf.length - dot <= 16 ? leaf.slice(dot) : '';
    leaf = leaf.slice(0, MAX_NAME - ext.length) + ext;
  }
  return leaf || 'file';
}

/** What `room-say` carries, checked before anything is written: [{name, mediaType, data}] with base64 data. */
export function decodeAttachments(raw) {
  if (!Array.isArray(raw)) throw bad('files must be an array');
  if (raw.length > FILE_LIMITS.maxFiles) throw new AgentError('file-limit', `at most ${FILE_LIMITS.maxFiles} files with one message`);
  let total = 0;
  return raw.map(file => {
    if (!file || typeof file.data !== 'string' || typeof file.mediaType !== 'string' || typeof file.name !== 'string') throw bad('each file needs name, mediaType and data');
    if (!/^[\w.+-]+\/[\w.+-]+$/.test(file.mediaType) || file.mediaType.length > 127) throw bad('mediaType is not a media type');
    if (file.data.length > Math.ceil(FILE_LIMITS.maxFileBytes / 3) * 4) throw new AgentError('too-large', `a file may be ${FILE_LIMITS.maxFileBytes} bytes at most`);
    const bytes = Buffer.from(file.data, 'base64');
    if (bytes.length === 0 || bytes.toString('base64') !== file.data) throw bad('data must be canonical base64 and not empty');
    total += bytes.length;
    if (bytes.length > FILE_LIMITS.maxFileBytes) throw new AgentError('too-large', `a file may be ${FILE_LIMITS.maxFileBytes} bytes at most`);
    if (total > FILE_LIMITS.maxMessageBytes) throw new AgentError('too-large', `one message may carry ${FILE_LIMITS.maxMessageBytes} bytes at most`);
    const picture = MEDIA_TYPES.has(file.mediaType) ? dimensions(bytes) : undefined;
    if (picture && picture.mediaType !== file.mediaType) throw bad('mediaType does not match the picture');
    return { name: fileName(file.name), mediaType: file.mediaType, bytes, ...(picture ? { width: picture.width, height: picture.height } : {}) };
  });
}

/** The files of all rooms on this host, in `<root>/<room>/files/<id>-<name>`. */
export class RoomFiles {
  constructor(root) {
    this.root = root;
  }

  dir(room) {
    return join(this.root, room, 'files');
  }

  path(room, { id, name }) {
    return join(this.dir(room), `${id}-${name}`);
  }

  async put(room, file) {
    await mkdir(this.dir(room), { recursive: true, mode: 0o700 });
    // Whole or not there: the record that names it is written after.
    await writeFile(`${this.path(room, file)}.new`, file.bytes, { mode: 0o600 });
    await rename(`${this.path(room, file)}.new`, this.path(room, file));
  }

  read(room, file) {
    return readFile(this.path(room, file));
  }

  remove(room) {
    return rm(join(this.root, room), { recursive: true, force: true });
  }

  /** The rooms that are gone take their files with them, also those a restart finds left over. */
  async keepOnly(rooms) {
    const names = await readdir(this.root).catch(error => {
      if (error?.code === 'ENOENT') return [];
      throw error;
    });
    for (const room of names) if (!rooms.has(room)) await this.remove(room);
  }
}
