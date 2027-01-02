// A window is a suffix of the same live feed. Positions are assigned by the
// Host, unlike an agent's seq (optional, and reusable in a child lane).
import { AgentError } from './errors.js';

const settings = new Set([
  'session.ready', 'session.title', 'session.cwd', 'session.status', 'mode.changed',
  'model.changed', 'effort.changed', 'context.capacity', 'rate-limit',
]);

// Keep the facts still in force at the cut. The next page replaces this
// prefix, so a task's output and an unanswered question are never replayed twice.
function standing(entries, end) {
  const latest = new Map(), tasks = new Map(), lanes = new Map(), laneByAgent = new Map(), asks = new Map();
  for (let i = 0; i < end; i++) {
    const [, event] = entries[i], { type, taskId, agentId } = event;
    if (type === 'subagent.start') {
      const call = event.parentCallId ?? laneByAgent.get(agentId) ?? agentId;
      laneByAgent.set(agentId, call);
      // A lane can be announced again under its task ID or moved into
      // the background. Its progress and usage still belong to this call.
      const progress = lanes.get(call)?.[1];
      const start = event.parentCallId == null && call !== agentId ? { ...event, parentCallId: call } : event;
      lanes.set(call, progress ? [start, { ...progress, agentId }] : [start]);
    } else if (type === 'subagent.progress') {
      const lane = lanes.get(laneByAgent.get(agentId));
      if (lane) {
        const previous = lane[1];
        lane[1] = { ...previous, ...event, agentId: lane[0].agentId };
        if (previous?.usage && event.usage) lane[1].usage = { ...previous.usage, ...event.usage };
      }
    } else if (type === 'subagent.end') {
      lanes.delete(laneByAgent.get(agentId));
    } else if (event.parentCallId == null) {
      switch (type) {
        case 'session.reset':
          tasks.clear();
          lanes.clear();
          laneByAgent.clear();
          asks.clear();
          for (const key of latest.keys()) if (!settings.has(key)) latest.delete(key);
          break;
        case 'pending.changed': {
          // A dropped follow-up leaves the backend queue, but remains
          // available for the user to resend until that text is recorded.
          const old = latest.get(type), items = event.items ?? [];
          const waiting = new Set(items.map(item => item.id));
          const dropped = new Set([...(old?.dropped ?? []), ...(event.dropped ?? [])]);
          const keep = (old?.items ?? []).filter(item => !waiting.has(item.id) && dropped.has(item.id));
          latest.set(type, { ...event, items: [...keep, ...items],
            dropped: [...keep.map(item => item.id), ...(event.dropped ?? [])] });
          break;
        }
        case 'user.message': {
          const pending = latest.get('pending.changed');
          if (pending?.dropped.length) {
            const text = event.text?.trim();
            pending.items = pending.items.filter(item => !pending.dropped.includes(item.id) || item.text?.trim() !== text);
          }
          break;
        }
        case 'tool.result':
          // Some backends end a child with only its owner's tool result.
          lanes.delete(event.callId);
          break;
        case 'task.start':
          tasks.set(taskId, { start: event });
          break;
        case 'task.update': {
          const task = tasks.get(taskId);
          if (task) task.update = { ...event, patch: { ...task.update?.patch, ...event.patch } };
          break;
        }
        case 'task.output': {
          const task = tasks.get(taskId);
          if (task) task.output = { ...event, text: ((task.output?.text ?? '') + event.text).slice(-65536) };
          break;
        }
        case 'task.end':
          tasks.delete(taskId);
          break;
        case 'tasks.snapshot': {
          const active = new Set(event.taskIds);
          for (const id of tasks.keys()) if (!active.has(id)) tasks.delete(id);
          break;
        }
        case 'permission.request': case 'question.request':
          asks.set(event.request.requestId, event);
          break;
        case 'permission.settled': case 'question.settled':
          asks.delete(event.requestId);
          break;
        default:
          if (type === 'model.changed' && event.model === '<synthetic>') break;
          if (settings.has(type) || ['context.usage', 'todo.write', 'goal.change'].includes(type)) {
            latest.delete(type);
            latest.set(type, event);
          }
      }
    }
  }
  return [
    ...latest.values(), ...[...tasks.values()].flatMap(Object.values),
    ...[...lanes.values()].flat(), ...asks.values(),
  ];
}

export function sessionWindow(feed, turns, cursor) {
  const entries = [], starts = [];
  let floor = 0, end;
  for (const entry of feed.entries.values()) {
    const [pos, event] = entry;
    if (event.type.startsWith('host.')) continue;
    if (event.parentCallId == null) {
      if (event.type === 'session.reset') {
        starts.length = 0;
        floor = entries.length;
        end = undefined;
      } else if (event.type === 'turn.start') {
        if (pos === cursor?.before) end = entries.length;
        if (end === undefined) starts.push(entries.length);
      }
    }
    entries.push(entry);
  }
  // A missing boundary means a trim, reset, or replacement happened.
  if (cursor && (feed.epoch !== cursor.epoch || end === undefined)) {
    throw new AgentError('history-expired', 'the session history has changed');
  }
  const cut = starts.length > turns ? starts.at(-turns) : floor;
  // Retention can split the oldest turn, including on a short first
  // attachment. Keep its standing state, but only show whole turns. A
  // flat history without any turn markers still uses the full stream.
  const start = cut === 0 && feed.floor > 0 ? starts[0] ?? end ?? 0 : cut;
  const result = {};
  if (cut > floor || (!cursor && start > 0)) {
    const seed = standing(entries, start === floor ? start + 1 : start);
    result.history = { epoch: feed.epoch, before: entries[start][0], seed };
    if (cut === floor) result.history.hasEarlier = false;
  }
  if (cursor) {
    // The last page starts at the most recent reset. Keep durable settings
    // from before it, never the discarded messages.
    result.events = [];
    if (cut === floor && floor > 0) result.events = standing(entries, floor + 1);
    else if (start > cut) result.events = standing(entries, start);
    // Only a turn larger than the unary reply needs another reader. Keep
    // any synthetic prefix here, and let the linked reader stop at before.
    if (cursor.stream && start < end) result.streamFrom = entries[start][0];
    else for (let i = start; i < end; i++) result.events.push(entries[i][1]);
  }
  return result;
}
