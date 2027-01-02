import { PeerError } from './peers.js';

// Keep speaker claims separate from made (files the host actually located).
export function taskReport(report, done, maxLength) {
  if (report === undefined) return;
  if (done === undefined || !report || typeof report !== 'object' || Array.isArray(report)) {
    throw new PeerError('report needs a task result in done');
  }
  const { summary, changed, checks, remaining } = report;
  const strings = list => Array.isArray(list) && list.every(value => typeof value === 'string');
  if ((summary !== undefined && typeof summary !== 'string')
    || (changed !== undefined && !strings(changed)) || (remaining !== undefined && !strings(remaining))
    || (checks !== undefined && (!Array.isArray(checks) || checks.some(check => typeof check?.name !== 'string' || !['passed', 'failed', 'skipped'].includes(check.state))))) {
    throw new PeerError('invalid report: use text, file names, checks with name/state, and remaining items');
  }
  const result = {
    ...(summary && { summary }),
    ...(changed?.length && { changed }),
    ...(checks?.length && { checks: checks.map(({ name, state }) => ({ name, state })) }),
    ...(remaining?.length && { remaining }),
  };
  if (JSON.stringify(result).length > maxLength) throw new PeerError(`keep the report within ${maxLength} characters`);
  if (Object.keys(result).length) return result;
}

// Compare what this seat actually sees. Task revisions alone miss changes to
// offers, blocked dependencies, and answers revealed at the end of an each room.
export function renderBoard({ address, seat, header, rows, fresh, full, undo, wake, focus, fold: board }) {
  const old = seat.lastBoard;
  const next = { key: seat.key, header, rows };
  seat.lastBoard = next;
  undo?.push(() => { if (seat.lastBoard === next) seat.lastBoard = old; });
  const changed = [...rows].filter(([id, row]) => focus?.has(id) || old?.rows.get(id) !== row);
  const delta = !full && old && old.key === seat.key && old.header === header && (wake || changed.length < rows.size);
  const removed = delta ? [...old.rows.keys()].filter(id => !rows.has(id)) : [];
  const visible = delta ? changed : [...rows];
  const finished = new Set(board ? visible.filter(([id]) => !focus?.has(id) && board.get(id)?.state === 'done').map(([id]) => id) : []);
  // Keep individual summaries for a short review. For a long list the
  // result, report and files are still available via read and explicit work.
  const fold = finished.size > 3;
  const lines = visible.filter(([id]) => !fold || !finished.has(id)).map(([, text]) => text);
  if (fold) lines.push(`- done: ${finished.size} tasks (${[...finished].join(', ')}). Read ${address}/<task> for a result.`);
  if (removed.length) lines.push(`Archived: ${removed.join(', ')}.`);
  return [
    ...(delta ? [`${address} changes (work without a change shows all tasks):`, ...(lines.length ? lines : ['No task changes.'])]
      : [header, ...(lines.length ? ['Tasks:', ...lines] : ['No tasks yet.'])]),
    ...(fresh.length ? ['New:', ...fresh] : []),
  ].join('\n');
}
