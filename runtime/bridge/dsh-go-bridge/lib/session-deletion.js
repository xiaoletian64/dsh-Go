// No filesystem access here: only the bundled engine's fenced lifecycle seam may delete.
const ROOT = "/dsh-go/v1/sessions";
const STATUS = { "session-active": 409, "session-related": 409, "writer-held": 409,
  "not-found": 404, unavailable: 503, "storage-denied": 500, "storage-full": 500, failed: 500 };
function deletionErrorCode(error) {
  if (Object.hasOwn(STATUS, error?.code)) return error.code;
  if (error?.name === "SessionAlreadyOwnedError") return "writer-held";
  switch (error?.code) {
    case "ENOSPC": case "EDQUOT": return "storage-full";
    case "EROFS": case "EPERM": case "EACCES": return "storage-denied";
    default: return "failed";
  }
}
const errorBody = (code, message) => ({ error: { code, message } });

export function sessionDeletionUnavailable(req) {
  try {
    const path = new URL(req.url ?? "/", "http://dsh-go.invalid").pathname;
    if (path === `${ROOT}/deletion` || path === `${ROOT}/delete`)
      return errorBody("unavailable", "Safe session deletion is unavailable.");
  } catch {}
}

export function createSessionDeletion(ctx, { readBody, send, onSessionDeleted }) {
  const seam = async () => {
    const persistence = ctx.get("sessionPersistence");
    const lifecycle = ctx.get("agentLoop");
    const cache = ctx.get("sessionProjectionCache");
    const query = ctx.get("sessionQuery");
    const schedule = ctx.get("schedule");
    const workspace = ctx.get("workspaceRegistry");
    if (persistence?.dshGoDeletion?.version !== 2
      || typeof lifecycle?.dshGoValidateForDeletion !== "function" || typeof lifecycle?.dshGoDisposeForDeletion !== "function"
      || cache?.dshGoDeletionVersion !== 1 || query?.dshGoDeletionVersion !== 1
      || schedule?.dshGoDeletionVersion !== 1 || workspace?.dshGoDeletionVersion !== 1) return;
    if (process.platform === "win32") return;
    try { if (!await schedule.dshGoCanDelete()) return; } catch { return; }
    return { persistence, lifecycle, cache, query, schedule, workspace };
  };
  // The seam walks the chat's whole subagent tree and calls these once per session.
  // Public idle includes maintenance: validate the owned lifecycle too, before
  // disposing any member. Log admission is checked again with the whole tree leased.
  const pendingRemovals = new Map();
  const hooks = (services, rootId, cold = []) => ({
    validate: async (sessionId, options) => {
      await services.lifecycle.dshGoValidateForDeletion(sessionId, options);
      const activity = await ctx.waterfall("workspace/session-activity", { sessionId }, () => Promise.resolve([]));
      if (activity.length) throw Object.assign(new Error("Session has active work."), { code: "session-active" });
    },
    dispose: async (sessionId, { cascade = false } = {}) => {
      // Live instances already produce api-session/removed via session/disposed.
      const sessions = ctx.get("sessions");
      if (sessions && sessions.get(sessionId) === undefined) cold.push(sessionId);
      await services.lifecycle.dshGoDisposeForDeletion(sessionId, { cascade });
    },
    inspectTasks: (sessionId) => services.schedule.dshGoInspectDeletion(sessionId),
    cleanup: async (sessionId) => {
      // Only cleanup sees a committed tree. A retry skips dispose, so keep its
      // cold IDs until cleanup succeeds, not across completed requests.
      if (cold.length) pendingRemovals.set(rootId, cold);
      await services.cache.dshGoForget(sessionId);
      await services.query.dshGoForget(sessionId);
      await services.workspace.dshGoForget(sessionId);
      if (typeof onSessionDeleted === "function") {
        try {
          await onSessionDeleted(sessionId);
        } catch (error) {
          ctx.logger?.warn?.(`session deletion: hive cleanup failed (${error?.message ?? error})`);
        }
      }
    },
  });
  return {
    async handle(req, res, path) {
      if (path !== `${ROOT}/deletion` && path !== `${ROOT}/delete`) return false;
      if (path === `${ROOT}/deletion`) {
        if (req.method !== "GET") send(res, 405, errorBody("unavailable", "Use GET."));
        else send(res, 200, { supported: await seam() !== undefined, version: 1 });
        return true;
      }
      if (req.method !== "POST") {
        req.resume();
        send(res, 405, errorBody("unavailable", "Use POST."));
        return true;
      }
      const services = await seam();
      if (services === undefined) {
        req.resume();
        send(res, 503, errorBody("unavailable", "Safe session deletion is not installed on this host."));
        return true;
      }
      if (String(req.headers["content-type"]).split(";", 1)[0].trim().toLowerCase() !== "application/json") {
        req.resume();
        send(res, 415, errorBody("failed", "Content-Type must be application/json."));
        return true;
      }
      let id;
      try {
        const body = JSON.parse((await readBody(req, 4096)).toString("utf8"));
        if (body === null || typeof body !== "object" || Array.isArray(body)
          || Object.keys(body).length !== 1 || typeof body.sessionId !== "string"
          || body.sessionId.length === 0 || body.sessionId.length > 256
          || /[\u0000-\u001f\u007f]/.test(body.sessionId)) throw new Error("Invalid sessionId.");
        id = body.sessionId;
      } catch (error) {
        send(res, error?.status === 413 ? 413 : 400, errorBody("failed", "Expected {sessionId: string}."));
        return true;
      }
      try {
        await services.persistence.dshGoDeletion.delete(id, hooks(services, id));
        const removed = pendingRemovals.get(id) ?? [];
        pendingRemovals.delete(id);
        for (const sessionId of removed) {
          // Cordis aggregates listener exceptions. Observers cannot undo a deletion.
          try { ctx.emit("api-session/removed", sessionId); }
          catch (error) { ctx.logger?.warn?.(`session deletion: removal listener failed (${error?.message ?? error})`); }
        }
        send(res, 200, { deleted: true, sessionId: id });
      } catch (error) {
        const code = deletionErrorCode(error);
        // Never send filesystem paths, transcript fragments, or engine stacks to clients.
        const messages = { "session-active": "Session has active work.", "session-related": "Check linked schedules and refresh the session list. Subagent sessions are deleted with their parent.",
          "writer-held": "Session is owned by another writer. Try again after it closes.", "not-found": "Session was not found.",
          "storage-full": "Host storage is full. Free up space and refresh the session list.",
          "storage-denied": "Host storage is read-only or access was denied. Check permissions and refresh the session list.",
          unavailable: "Safe session deletion is unavailable.", failed: "Session deletion failed. Refresh the session list." };
        const io = STATUS[code] === 500 && error?.syscall && error.code ? ` (${error.syscall} ${error.code})` : "";
        ctx.logger?.warn?.(`session deletion: ${code}${io}`);
        const body = errorBody(code, messages[code]);
        const blocker = error?.blocker;
        if ((code === "session-related" && (blocker === "schedule" || blocker === "subagent"))
          || (code === "session-active" && blocker === "goal")) body.error.details = { blocker };
        send(res, STATUS[code], body);
      }
      return true;
    },
  };
}
