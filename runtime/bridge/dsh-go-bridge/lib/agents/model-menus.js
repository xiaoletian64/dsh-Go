// Only option lists cross devices. Current selections, commands, permissions,
// prompts and account details belong to the individual session.
import { randomUUID } from 'node:crypto';
import { mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

function options(rows, models = false) {
  if (!Array.isArray(rows)) return [];
  return rows.filter(row => typeof row?.id === 'string' && row.id).map(row => {
    const option = { id: row.id };
    for (const key of ['label', 'description', 'group', 'groupName']) {
      if (typeof row[key] === 'string') option[key] = row[key];
    }
    if (models && Array.isArray(row.efforts)) option.efforts = options(row.efforts);
    return option;
  });
}

function choices(caps) {
  return {
    models: { options: options(caps?.models?.options, true) },
    modes: { options: options(caps?.modes?.options) },
    effort: { levels: options(caps?.effort?.levels) },
  };
}

export class ModelMenus {
  #file;
  #rows;
  #pending = Promise.resolve();

  constructor(root) { this.#file = join(root, 'agent-menus.json'); }
  get pending() { return this.#pending; }

  #read() {
    return this.#rows ??= readFile(this.#file, 'utf8')
      .then(text => new Map(Object.entries(JSON.parse(text))))
      .catch(() => new Map());
  }

  async get(backend, route) {
    await this.#pending;
    const entry = (await this.#read()).get(backend);
    return entry?.route === route ? choices(entry) : {};
  }

  keep(backend, route, caps) {
    const menu = { route, ...choices(caps) };
    // A transient model-list error yields no options. Keep the last useful
    // menu until a successful discovery can replace it.
    if (!menu.models.options.length && !menu.effort.levels.length && !menu.modes.options.length) return;
    this.#pending = this.#pending.then(async () => {
      const rows = await this.#read();
      const previous = rows.get(backend);
      if (!menu.models.options.length && previous?.route === route && previous.models?.options?.length) return;
      if (JSON.stringify(previous) === JSON.stringify(menu)) return;
      rows.set(backend, menu);
      await mkdir(dirname(this.#file), { recursive: true });
      const temporary = this.#file + '.' + randomUUID() + '.tmp';
      try {
        await writeFile(temporary, JSON.stringify(Object.fromEntries(rows)), { mode: 0o600 });
        await rename(temporary, this.#file);
      } finally {
        await rm(temporary, { force: true });
      }
    }).catch(() => {}); // A read-only profile must not block a live chat.
  }
}
