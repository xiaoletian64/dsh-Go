// Desktop owns its profile. Install a single removable Cordis entry without
// reserializing the user's comments, !!js expressions or other plugin settings.
import { randomUUID } from 'node:crypto';
import { copyFile, lstat, mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import { isYamlSeq, parseYamlDocument } from './vendor/agent-backends/agent-backends.mjs';

const id = 'dsh-go-desktop-hive';

// Installed host versions are garbage-collected. Give Desktop a stable, self-contained
// plugin directory, independent of the app's current executable and of npm.
async function installPlugin(dir) {
  await mkdir(join(dir, 'agents'), { recursive: true, mode: 0o700 });
  await writeFile(join(dir, 'package.json'), '{"private":true,"type":"module"}\n');
  for (const source of ['agents/asks.js', 'agents/peer-tools.js', 'agents/session-modes.js',
    'agents/dsh-peer.js', 'web-hive-link.js', 'web-hive-plugin.js']) {
    await copyFile(new URL(source, import.meta.url), join(dir, source));
  }
}

export function desktopPatch(text, entry, action) {
  const header = /^(?:\uFEFF)?(?:[ \t]*(?:#[^\r\n]*|---)?\r?\n)*/.exec(text)[0];
  const body = text.slice(header.length);
  // Desktop may reflow even quoted paths. Match the parsed entry but splice
  // only its source range so unrelated plugins and !!js expressions survive.
  const target = { insert: [entry] };
  const { contents: list, errors } = parseYamlDocument(body, { keepSourceTokens: true });
  const index = !errors.length && isYamlSeq(list)
    ? list.items.findIndex(item => isDeepStrictEqual(item?.toJSON(), target)) : -1;
  const installed = index >= 0;
  const nl = text.includes('\r\n') ? '\r\n' : '\n';
  if (action === 'status') return installed;
  if (!installed && body.includes(id)) throw new Error('Desktop hive entry differs. Check the Desktop profile before changing it.');
  if (action === 'off') {
    if (!installed) return text;
    const tokens = list.srcToken.items;
    const [start, end, lineEnd] = list.items[index].range;
    if (!list.flow) {
      const dash = tokens[index].start.find(t => t.type === 'seq-item-ind').offset;
      const rest = body.slice(0, dash) + body.slice(lineEnd);
      return header + (list.items.length === 1 ? '[]' + nl : '') + rest;
    }
    const comma = i => tokens[i]?.start.find(t => t.type === 'comma')?.offset;
    const after = comma(index + 1);
    const before = comma(index);
    if (after !== undefined) return header + body.slice(0, start) + body.slice(end, after) + body.slice(after + 1);
    const left = before === undefined ? body.slice(0, start) : body.slice(0, before) + body.slice(before + 1, start);
    return header + left + body.slice(end);
  }
  if (action !== 'on') throw new Error('expected desktop-hive on, off or status');
  if (installed) return text;
  const row = JSON.stringify(target);
  if (body.startsWith('[')) {
    if (!/^\[\s*\]/.test(body) && !/^\[\s*\{/.test(body)) throw new Error('Unsupported Desktop profile array');
    return header + '[' + row + (/^\[\s*\]/.test(body) ? '' : ',') + body.slice(1);
  }
  if (!/^-(?:\s|$)/.test(body)) throw new Error('Expected a Desktop profile patch list');
  return header + '- ' + row + nl + body;
}

export async function desktopHive(action, dataRoot, dshHome = process.env.DSH_HOME?.trim() || join(homedir(), '.dsh')) {
  const file = resolve(dshHome, 'profiles', 'desktop', 'cordis.patch.yml');
  const dir = join(dataRoot, 'dsh', 'desktop-plugin');
  const entry = { id, name: join(dir, 'web-hive-plugin.js').replaceAll('\\', '/'), config: { desktop: true, dataRoot } };
  const info = await lstat(file).catch(error => {
    if (error.code === 'ENOENT') throw new Error('Open DSH Desktop once to initialize its profile, then try again.');
    throw error;
  });
  if (!info.isFile()) throw new Error('Expected a regular Desktop profile patch file');
  const text = await readFile(file, 'utf8');
  const next = desktopPatch(text, entry, action);
  if (action === 'status') return next;
  if (action === 'on') await installPlugin(dir);
  if (text !== next) {
    const temp = file + '.' + randomUUID();
    try {
      await writeFile(temp, next, { flag: 'wx', mode: info.mode & 0o777 });
      if (await readFile(file, 'utf8') !== text) throw new Error('Desktop profile changed during installation. Try again.');
      await rename(temp, file);
    } finally {
      await rm(temp, { force: true });
    }
  }
  return action === 'on';
}
