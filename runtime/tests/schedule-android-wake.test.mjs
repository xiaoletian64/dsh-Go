import assert from 'node:assert/strict';
import test from 'node:test';
import { setImmediate as settle } from 'node:timers/promises';

test('#4012 Android delivers a daily reminder after sleep and keeps the next occurrence', { timeout: 12000 }, async t => {
  // The host reads this marker when loading Schedule. Keep it local to this test process.
  const root = process.env.DSH_GO_RUNTIME_ROOT;
  process.env.DSH_GO_RUNTIME_ROOT = '/synthetic/rootfs';
  t.after(() => {
    if (root === undefined) delete process.env.DSH_GO_RUNTIME_ROOT;
    else process.env.DSH_GO_RUNTIME_ROOT = root;
  });
  const { fixture, signal } = await import('./fixtures/session-first-write-runtime.mjs');
  const f = await fixture(t);
  await f.schedule.getDomain();
  const timer = f.schedule.runtime.time;
  let wall = Date.now();
  const due = Math.ceil((wall + 12 * 3600_000) / 1000) * 1000;
  const start = new Date(due).toISOString().replace(/[-:]/g, '').replace('.000Z', 'Z');
  t.mock.timers.enable({ apis: ['setTimeout'] });
  t.mock.method(Date, 'now', () => wall);
  const task = await f.schedule.remoteCreate({
    ...f.request(),
    timing: { kind: 'rrule', rrule: `DTSTART:${start}\nRRULE:FREQ=DAILY;COUNT=3` },
  }, signal());
  assert.ok(task.id);
  await timer.running;
  await f.schedule.notifications;
  await f.agent.whenIdle();

  // Count actual inbox deliveries after the task-created notice has settled.
  let delivered = 0;
  f.ctx.on('session/event', (session, event) => {
    if (session.id === f.id && event.type === 'agent/inbox/spliced')
      delivered += event.data.inserted.filter(message => message.source.kind === 'schedule').length;
  });
  const advance = async to => {
    wall = to;
    t.mock.timers.tick(60_000);
    await timer.running;
    await settle();
  };
  await advance(wall + 60_000);
  assert.equal(delivered, 0);

  // libuv counted a minute awake while wall time passed the deadline by seven hours.
  await advance(due + 7 * 3600_000);
  await f.schedule.notifications;
  await f.agent.whenIdle();
  assert.equal(delivered, 1);
  assert.equal((await f.schedule.history({ id: task.id, limit: 10 })).records.length, 1);
  // The scheduled message is not a human prompt. Its completed reply still moves the list (#3557).
  await f.ctx.sessions.flush(f.agent.session);
  const lease = await f.ctx.sessionQuery.observeSession(f.id);
  try {
    const metadata = lease.projections.values.sessionListMetadata;
    assert.equal(metadata.lastPromptAt, null);
    assert.equal(metadata.lastReplyAt, wall);
  } finally { lease[Symbol.dispose](); }
  const [next] = await f.stored();
  assert.equal(Date.parse(next.record.scheduledAt), due + 24 * 3600_000);
  await advance(wall + 60_000);
  assert.equal(delivered, 1);
  await timer.dispose();
});
