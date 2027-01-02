// Keep the host's credential service available to provider plugins. This guard
// covers explicit local file targets in DSH's built-in tools, not shell code.
import { statSync } from 'node:fs';
import { homedir } from 'node:os';
import { resolve, sep } from 'node:path';

const permissionNote = [
  'File and command permissions do not authorize spending. Never inspect, copy or print managed credentials.',
  'Use configured models and the host’s credential interfaces only.',
  'Before an additional billable external API call (including a test), obtain explicit user approval for the provider, model, quantity and estimated cost or unknown price.',
  'Use the host’s fee confirmation when available. Stop if approval is unavailable or the approved scope changes.',
].join(' ');

function fileTargets({ name, arguments: args, definition }) {
  if (!args || typeof args !== 'object') return [];
  switch (name) {
    case 'read': case 'read_image': case 'write': case 'edit': return [args.file_path];
    case 'str_replace_editor': case 'grep': case 'glob': return [args.path];
    case 'document_convert': case 'document_render': case 'document_recalculate': return [args.input];
    case 'present': return Array.isArray(args.files) ? args.files.map(file => file?.path) : [];
    case 'apply_patch':
      if (typeof args.input !== 'string') return [];
      // The engine's own pure patch parser supplies both move endpoints.
      return definition?.presentCall?.(args)?.locations?.map(location => location.path) ?? [];
    default: return [];
  }
}

function sameFile(path, filename) {
  if (path === filename) return true;
  // Compare current metadata only, including aliases after an atomic rewrite.
  try {
    const target = statSync(path, { bigint: true, throwIfNoEntry: false });
    if (!target?.isFile() || !target.ino) return false;
    const store = statSync(filename, { bigint: true, throwIfNoEntry: false });
    return target.dev === store?.dev && target.ino === store.ino;
  } catch {
    // Unreadable or malformed targets stay subject to normal FS validation.
    return false;
  }
}

export function installToolAccess(ctx) {
  ctx.inject(['tools', 'credentials'], scope => {
    // The pinned local provider resolves path, dshHome and launch defaults
    // once. Other credential providers need not have any local document.
    const filename = scope.credentials.spec?.filename;
    if (!filename || typeof scope.tools.guard !== 'function') return;
    scope.tools.guard(exec => {
      if (exec.host) return;
      const paths = fileTargets(exec);
      if (!paths.length) return;
      const session = exec.agent?.session;
      const cwd = (session && exec.name !== 'str_replace_editor'
        ? scope.get('workingDirectory')?.get(session) : undefined)
        ?? scope.get('fs')?.config?.cwd ?? process.cwd();
      for (const path of paths) {
        if (typeof path !== 'string' || !path) continue;
        const expanded = path.startsWith('~/') || path.startsWith('~' + sep) ? homedir() + path.slice(1) : path;
        if (sameFile(resolve(cwd, expanded), filename)) {
          return {
            reason: 'Managed credentials are unavailable to file tools. Use configured provider integrations or ask the user to review account settings.',
            info: { name: 'ManagedCredentialAccessError', code: 'MANAGED_CREDENTIAL_ACCESS_DENIED' },
          };
        }
      }
    });
  });
  ctx.inject(['systemPrompt'], ({ systemPrompt }) => {
    const approvalOrder = systemPrompt.getContextOrder?.('APPROVAL_POLICY');
    if (!Number.isFinite(approvalOrder) || typeof systemPrompt.context !== 'function') return;
    systemPrompt.context({
      name: 'dsh-go:tool-access',
      order: approvalOrder + 1,
      text: ({ agent }) => agent ? permissionNote : '',
    });
  });
}
