/**
 * session-watcher.js — host-side turn watcher (task-5).
 *
 * Why: the APNs notifier used to learn about `turn/end` only from a phone's
 * `session/follow` frame stream. When the App is on the workspace list, in the
 * background while not following that session, or killed, there is no stream —
 * and therefore no "round finished" push. The user requirement is explicit:
 * a turn-completion notification must be delivered no matter what the phone is
 * doing (or not doing), and tapping it must jump straight to that session.
 *
 * Design: poll `session/list` over the plugin's loopback unary channel (the same
 * target the phone proxy uses, with a device peer cookie) every
 * `pollIntervalMs` and remember which sessions report `running`. A session that
 * was running and is now idle completed a turn -> notify every device that has a
 * push token. The first successful poll only establishes the baseline, so
 * sessions that were already running when the watcher started are not notified
 * by mistake.
 *
 * Everything is injectable (devices, fetch, notify, clock/timers) and the diff
 * itself is pure, so `test/turn-watcher.mjs` runs with no network, no APNs and
 * no real timers.
 */

/** Default poll cadence (approved default). */
export const DEFAULT_POLL_INTERVAL_MS = 2000;
/** Per-request budget: a stuck session/list must never pile up polls. */
export const DEFAULT_REQUEST_TIMEOUT_MS = 1500;

/**
 * Set of session ids that report `running === true` in one session/list
 * snapshot. Mirrors the App's list model (`SessionListItem.running`); rows
 * without a usable id or with a non-boolean running flag are ignored.
 *
 * @param {unknown} items session/list `items` array (or the value object).
 * @returns {Set<string>}
 */
export function sessionRunningState(items) {
  const list = Array.isArray(items) ? items : Array.isArray(items?.items) ? items.items : [];
  const running = new Set();
  for (const item of list) {
    if (item === null || typeof item !== 'object') continue;
    if (typeof item.sessionId !== 'string' || item.sessionId.length === 0) continue;
 // Only top-level sessions: subagent/teammate children never push.
    if (isSubagentSessionItem(item)) continue;
    if (item.running === true) running.add(item.sessionId);
  }
  return running;
}

/**
 * `session/list` snapshot -> session title info (`sessionId -> {title, blank}`).
 *
 * User requirement: alerts are titled with the title of the session
 * that triggered them (the desktop card title, `projections.values.title`). The
 * watcher already polls the list every tick, so it is the cheapest place to
 * cache that title and hand it to the notification callback.
 *
 * Unlike `sessionRunningState`, this keeps **every** row (subagent children
 * included): approval/question pushes deep-link to a child session and should
 * still show its title. Rows without a usable id are ignored; `title` may be
 * undefined (callers fall back to the App-list wording) and `blank` is true
 * only when the row explicitly says so.
 *
 * @param {unknown} items session/list `items` array (or the value object); rows
 * are the trimmed shape produced by LinkServer.fetchSessionListForWatcher
 * (`{sessionId, running, title?, blank?}`).
 * @returns {Map<string, {title?: string, blank?: boolean}>}
 */
export function sessionTitleInfo(items) {
  const list = Array.isArray(items) ? items : Array.isArray(items?.items) ? items.items : [];
  const titles = new Map();
  for (const item of list) {
    if (item === null || typeof item !== 'object') continue;
    if (typeof item.sessionId !== 'string' || item.sessionId.length === 0) continue;
    titles.set(item.sessionId, {
      title: typeof item.title === 'string' ? item.title : undefined,
      blank: item.blank === true,
    });
  }
  return titles;
}

/**
 * Diff the previous running set against a fresh snapshot.
 *
 * - `ended`: was running, still listed, now idle -> a completed turn (notify);
 * - `dropped`: was running, no longer listed -> do NOT notify (the deep link
 * target is gone; e.g. the session was deleted between polls);
 * - `running`: the new set to remember.
 *
 * Pure so the transition rule is unit-tested instead of only observed live.
 *
 * `titles` is the snapshot's full title map (see `sessionTitleInfo`), so the
 * caller can title the push with the title of the session that just ended
 * without a second `session/list` read.
 *
 * @param {Set<string>|undefined} previousRunning
 * @param {unknown} items
 * @returns {{running: Set<string>, ended: string[], dropped: string[], titles: Map<string, {title?: string, blank?: boolean}>}}
 */
export function diffRunningSessions(previousRunning, items) {
  const list = Array.isArray(items) ? items : Array.isArray(items?.items) ? items.items : [];
  const running = sessionRunningState(list);
  const titles = sessionTitleInfo(list);
  const listed = new Set();
  for (const item of list) {
    if (item !== null && typeof item === 'object' && typeof item.sessionId === 'string') {
      if (isSubagentSessionItem(item)) continue;
      listed.add(item.sessionId);
    }
  }
  const ended = [];
  const dropped = [];
  for (const sessionId of previousRunning ?? []) {
    if (running.has(sessionId)) continue;
    if (listed.has(sessionId)) ended.push(sessionId);
    else dropped.push(sessionId);
  }
  return { running, ended, dropped, titles };
}

/**
 * Watch only when a device can actually receive a push and turn-end
 * notifications are enabled. Pure (config + device list in, boolean out).
 *
 * @param {{notifications?: Record<string, unknown>, devices?: unknown[]}} input
 */
export function shouldWatchSessions({ notifications = {}, devices = [] } = {}) {
  if (notifications.enabled === false) return false;
  if (notifications.turnEnd === false) return false;
  if (notifications.watchSessions === false) return false;
  if (!Array.isArray(devices)) return false;
  return devices.some(
    (device) =>
      device !== null &&
      typeof device === 'object' &&
      typeof device.pushToken === 'string' &&
      device.pushToken.length > 0
  );
}

/**
 * Polls session/list and notifies on running -> idle transitions.
 *
 * The host wiring supplies `listDevices` (active devices with a push token),
 * `fetchSessionList(device)` (loopback session/list) and
 * `notifyTurnEnd(sessionId, titleInfo)` (fan-out to every push-token device;
 * `titleInfo` is the ended session's `{title, blank}` from the same snapshot, so
 * the push can be titled with the session title without another list read).
 * `sync()` starts/stops the timer as devices come and go; `pollOnce()` is the
 * test seam.
 */
export class TurnWatcher {
  constructor({
    listDevices = () => [],
    fetchSessionList = async () => [],
    notifyTurnEnd = () => {},
    isAvailable = () => true,
    config = {},
    log = () => {},
    setIntervalFn = setInterval,
    clearIntervalFn = clearInterval,
    setTimeoutFn = setTimeout,
    clearTimeoutFn = clearTimeout,
  } = {}) {
    this.listDevices = listDevices;
    this.fetchSessionList = fetchSessionList;
    this.notifyTurnEnd = notifyTurnEnd;
    this.isAvailable = isAvailable;
    this.config = config;
    this.log = log;
    this.setIntervalFn = setIntervalFn;
    this.clearIntervalFn = clearIntervalFn;
    this.setTimeoutFn = setTimeoutFn;
    this.clearTimeoutFn = clearTimeoutFn;
    this.pollIntervalMs =
      Number.isInteger(config.pollIntervalMs) && config.pollIntervalMs >= 250
        ? config.pollIntervalMs
        : DEFAULT_POLL_INTERVAL_MS;
    this.requestTimeoutMs =
      Number.isInteger(config.requestTimeoutMs) && config.requestTimeoutMs >= 100
        ? config.requestTimeoutMs
        : DEFAULT_REQUEST_TIMEOUT_MS;
    this.timer = undefined;
    this.polling = false;
    this.primed = false;
 /** @type {Set<string>} */
    this.running = new Set();
 /**
 * sessionId -> {title, blank} from the last snapshot, so pushes
 * can be titled with the triggering session's title (desktop card title).
 * @type {Map<string, {title?: string, blank?: boolean}>}
 */
    this.titles = new Map();
 /** Last error message, so a repeated failure does not spam the log. */
    this.lastError = undefined;
  }

 /** Title info cached from the last successful poll (undefined when unknown). */
  titleInfoFor(sessionId) {
    if (typeof sessionId !== 'string' || sessionId.length === 0) return undefined;
    return this.titles.get(sessionId);
  }

 /** True while the polling timer is armed (used to suppress frame-path pushes). */
  get active() {
    return this.timer !== undefined;
  }

 /** Start/stop polling for the current device set (called on device changes). */
  sync() {
    const devices = this.safeListDevices();
    const shouldWatch = shouldWatchSessions({ notifications: this.config, devices });
    if (!shouldWatch) {
      if (this.active) {
        this.stop();
        this.log('turn watcher stopped (no push-token device / notifications off)');
      }
      return false;
    }
    if (this.active) return true;
    this.primed = false;
    this.running = new Set();
    this.titles = new Map();
    this.lastError = undefined;
    this.timer = this.setIntervalFn(() => {
      void this.pollOnce();
    }, this.pollIntervalMs);
    if (typeof this.timer?.unref === 'function') this.timer.unref();
    this.log('turn watcher started (poll ' + String(this.pollIntervalMs) + 'ms)');
    void this.pollOnce();
    return true;
  }

  stop() {
    if (this.timer !== undefined) {
      this.clearIntervalFn(this.timer);
      this.timer = undefined;
    }
    this.primed = false;
    this.running = new Set();
    this.titles = new Map();
    this.polling = false;
  }

  dispose() {
    this.stop();
  }

 /**
 * One poll cycle. Never throws: transport/host errors are logged (state
 * changes only) and the next interval retries.
 *
 * @returns {Promise<{skipped?: string, primed?: boolean, ended?: string[], dropped?: string[], error?: string}>}
 */
  async pollOnce() {
    if (!this.active) return { skipped: 'inactive' };
    if (this.polling) return { skipped: 'busy' };
    const devices = this.safeListDevices();
    if (!shouldWatchSessions({ notifications: this.config, devices })) {
      this.stop();
      return { skipped: 'no-devices' };
    }
    let available = false;
    try {
      available = this.isAvailable() === true;
    } catch {
      available = false;
    }
    if (!available) return { skipped: 'host-inactive' };
    const device = devices.find((candidate) => typeof candidate?.pushToken === 'string');
    if (device === undefined) return { skipped: 'no-devices' };
    this.polling = true;
    try {
      const items = await this.withTimeout(this.fetchSessionList(device));
      if (!this.primed) {
 // Baseline: sessions already running when the watcher started must not
 // be reported as "just finished" on the first diff.
        this.running = sessionRunningState(items);
        this.titles = sessionTitleInfo(items);
        this.primed = true;
        this.clearError();
        return { primed: true };
      }
      const { running, ended, dropped, titles } = diffRunningSessions(this.running, items);
      this.running = running;
      this.titles = titles;
      this.clearError();
      for (const sessionId of ended) {
        try {
 // hand the session title over with the sessionId so the
 // push is titled with the session, not with the fixed type label.
          this.notifyTurnEnd(sessionId, titles.get(sessionId));
        } catch (error) {
          this.log('turn watcher notify failed: ' + String(error?.message ?? error));
        }
      }
      return { ended, dropped };
    } catch (error) {
      this.noteError(String(error?.message ?? error));
      return { error: String(error?.message ?? error) };
    } finally {
      this.polling = false;
    }
  }

  safeListDevices() {
    try {
      const devices = this.listDevices();
      return Array.isArray(devices) ? devices : [];
    } catch {
      return [];
    }
  }

  withTimeout(promise) {
    return new Promise((resolve, reject) => {
      let settled = false;
      const timer = this.setTimeoutFn(() => {
        if (settled) return;
        settled = true;
        reject(new Error('turn-watch session/list timeout after ' + String(this.requestTimeoutMs) + 'ms'));
      }, this.requestTimeoutMs);
      if (typeof timer?.unref === 'function') timer.unref();
      Promise.resolve(promise).then(
        (value) => {
          if (settled) return;
          settled = true;
          this.clearTimeoutFn(timer);
          resolve(value);
        },
        (error) => {
          if (settled) return;
          settled = true;
          this.clearTimeoutFn(timer);
          reject(error);
        }
      );
    });
  }

  noteError(message) {
    if (message !== this.lastError) {
      this.lastError = message;
      this.log('turn watcher poll failed: ' + message);
    }
  }

  clearError() {
    this.lastError = undefined;
  }
}

/**
 * task-5b: kind of notification a durable session event should produce, or
 * undefined when the event is not a finished turn. Only `completed` and
 * `error` turns notify (aborted/interrupted turns are user-visible in the app).
 *
 * The host emits every durable event on `ctx.on('session/event', (session,
 * event))`; this is the in-process, real-time source that works whether or not
 * any phone is connected or following the session.
 */
export function hostTurnEndKind(event) {
  if (event === null || typeof event !== 'object' || event.type !== 'turn/end') return undefined;
  const kind = event.data?.reason?.kind ?? 'completed';
  if (kind === 'completed') return 'turn-end';
  if (kind === 'error') return 'failure';
  return undefined;
}

/**
 * Build the `session/event` subscriber used by LinkServer.
 *
 * @param {{
 * notifyTurnEnd: (sessionId: string) => void,
 * notifyFailure?: (sessionId: string) => void,
 * config?: { turnEnd?: boolean, failure?: boolean, enabled?: boolean },
 * isEnabled?: => boolean,
 * }} options
 */
export function createHostTurnEventHandler({
  notifyTurnEnd = () => {},
  notifyFailure = () => {},
  config = {},
  isEnabled = () => true,
} = {}) {
  return (session, event) => {
    try {
      if (isEnabled() !== true) return;
      if (config.enabled === false) return;
      const kind = hostTurnEndKind(event);
      if (kind === undefined) return;
      const sessionId = session?.id;
      if (typeof sessionId !== 'string' || sessionId.length === 0) return;
 // User decision: only top-level sessions notify. Subagent /
 // teammate child sessions are internal to the parent's turn; pushing them
 // made a turn-end tap open the child session out of context (blank page /
 // "Turn 2 stuck at the bottom" on the phone).
      if (isSubagentSession(session)) return;
      if (kind === 'turn-end') {
        if (config.turnEnd === false) return;
        notifyTurnEnd(sessionId);
        return;
      }
      if (config.failure === false) return;
      notifyFailure(sessionId);
    } catch {
 /* the host event bus must never break the link */
    }
  };
}

/**
 * DEF-001 / DD-14: extract the approval request a durable `approval/asked`
 * session event carries.
 *
 * Real payload (Host `SessionEventMap`): `{id: ApprovalRequestId, toolName,
 * callId?, reason?}`. Only `approval/asked` starts a wait; `approval/decided` /
 * `approval/policy` are not notifications. The id is the dedupe key and the
 * tool name is the only detail a notification body needs.
 *
 * @param {unknown} event durable session event (`{type, data}`)
 * @returns {{approvalId: string, toolName?: string}|undefined}
 */
export function hostApprovalAsk(event) {
  if (event === null || typeof event !== 'object' || event.type !== 'approval/asked') return undefined;
  const data = event.data;
  if (data === null || typeof data !== 'object') return undefined;
  const approvalId = typeof data.id === 'string' && data.id.length > 0 ? data.id : undefined;
  if (approvalId === undefined) return undefined;
  const rawToolName = typeof data.toolName === 'string' ? data.toolName.trim() : '';
  return {
    approvalId,
    ...(rawToolName.length === 0 ? {} : { toolName: rawToolName }),
  };
}

/**
 * Build the `session/event` subscriber that host-drives approval pushes
 * (DEF-001 / DD-14): `approval/asked` is a durable event, so the notification no
 * longer depends on the phone following the session / being connected.
 *
 * Gates, mirroring the turn-end handler: plugin enabled, `notifications.approval`
 * switch on, top-level sessions only (subagent/teammate children never push,
 * AC-26). Dedupe and fan-out happen in the caller, where the device set lives.
 *
 * @param {{
 * notifyApproval: (sessionId: string, ask: {approvalId: string, toolName?: string}) => void,
 * config?: {enabled?: boolean, approval?: boolean},
 * isEnabled?: => boolean,
 * }} options
 */
export function createHostApprovalEventHandler({
  notifyApproval = () => {},
  config = {},
  isEnabled = () => true,
} = {}) {
  return (session, event) => {
    try {
      if (isEnabled() !== true) return;
      if (config.enabled === false) return;
      if (config.approval === false) return;
      const ask = hostApprovalAsk(event);
      if (ask === undefined) return;
      const sessionId = session?.id;
      if (typeof sessionId !== 'string' || sessionId.length === 0) return;
      if (isSubagentSession(session)) return;
      notifyApproval(sessionId, ask);
    } catch {
 /* the host event bus must never break the link */
    }
  };
}

/**
 * DEF-001 round 2 / AC-23: extract the answer request a durable `tool/call`
 * session event carries.
 *
 * Why not `userQuestions.active`: the Host projection only tracks **timed**
 * asks. Its source comment says a call made under the blocking legacy schema is
 * never tracked, so a session that only ever used the blocking
 * `ask_user_question` folds to the empty view — the polling path can never see
 * it (DESIGN DD-15 assumed the projection, which does not hold for blocking
 * calls). The durable `tool/call` event fires for both schemas, so the call
 * itself is the notification source.
 *
 * `questionCount` is best-effort (`arguments.questions.length`); a malformed or
 * missing arguments payload still notifies, with 0.
 *
 * @param {unknown} event durable session event (`{type, data}`)
 * @returns {{callId: string, questionCount: number}|undefined}
 */
export function hostQuestionAsk(event) {
  if (event === null || typeof event !== 'object' || event.type !== 'tool/call') return undefined;
  const data = event.data;
  if (data === null || typeof data !== 'object') return undefined;
  if (data.name !== 'ask_user_question') return undefined;
  const callId = typeof data.callId === 'string' && data.callId.length > 0 ? data.callId : undefined;
  if (callId === undefined) return undefined;
  let questionCount = 0;
  try {
    const length = JSON.parse(data.arguments)?.questions?.length;
    if (Number.isInteger(length) && length > 0) questionCount = length;
  } catch {
 /* arguments is not JSON (or absent): the count stays 0, the push still goes out */
  }
  return { callId, questionCount };
}

/**
 * Build the `session/event` subscriber that host-drives answer-request pushes
 * (DEF-001 round 2 / AC-23).
 *
 * Gates mirror the approval handler: plugin enabled, `notifications.questions`
 * switch on, top-level sessions only (subagent/teammate children never push,
 * AC-26). Dedupe (`question|<sessionId>|<callId>`) and fan-out happen in the
 * caller, where the device set lives. When the host bus cannot be subscribed
 * the caller keeps {@link QuestionWatcher} as the polling fallback.
 *
 * @param {{
 * notifyQuestion: (sessionId: string, ask: {callId: string, questionCount: number}) => void,
 * config?: {enabled?: boolean, questions?: boolean},
 * isEnabled?: () => boolean,
 * }} options
 */
export function createHostQuestionEventHandler({
  notifyQuestion = () => {},
  config = {},
  isEnabled = () => true,
} = {}) {
  return (session, event) => {
    try {
      if (isEnabled() !== true) return;
      if (config.enabled === false) return;
      if (config.questions === false) return;
      const ask = hostQuestionAsk(event);
      if (ask === undefined) return;
      const sessionId = session?.id;
      if (typeof sessionId !== 'string' || sessionId.length === 0) return;
      if (isSubagentSession(session)) return;
      notifyQuestion(sessionId, ask);
    } catch {
 /* the host event bus must never break the link */
    }
  };
}
/**
 * True when a Host `Session` (the object handed to `ctx.on('session/event')`)
 * is a subagent / teammate child.
 *
 * User decision: turn-end pushes go to **top-level sessions only**.
 * The Host's durable session header carries `origin: 'subagent'` and/or
 * `parentSession` for delegated sessions (see dsh-session header validation).
 *
 * @param {{header?: {origin?: unknown, parentSession?: unknown}}|null|undefined} session
 * @returns {boolean}
 */
export function isSubagentSession(session) {
  const header = session?.header;
  if (header === null || typeof header !== 'object') return false;
  if (header.origin === 'subagent') return true;
  return typeof header.parentSession === 'string' && header.parentSession.length > 0;
}

/**
 * True when one `session/list` row describes a subagent / teammate child.
 * `session/list` exposes `parentSessionId` (header.parentSession) and the
 * optional `origin`; the turn watcher keeps those two fields for that reason.
 *
 * @param {unknown} item
 * @returns {boolean}
 */
export function isSubagentSessionItem(item) {
  if (item === null || typeof item !== 'object') return false;
  if (item.origin === 'subagent') return true;
  return typeof item.parentSessionId === 'string' && item.parentSessionId.length > 0;
}

/**
 * DEF-001 / DD-15: watch answer requests even without device frames.
 *
 * The question watcher is **not** gated by `watchSessions` / `turnEnd` (those
 * gate the turn-end fallback poll, opt-in). It needs a push-token device and
 * the two notification switches only — the design wants this local
 * `session/list` poll on by default so a background/killed app is still told
 * that someone is waiting for an answer (AC-23).
 *
 * @param {{notifications?: Record<string, unknown>, devices?: unknown[]}} input
 */
export function shouldWatchQuestions({ notifications = {}, devices = [] } = {}) {
  if (notifications.enabled === false) return false;
  if (notifications.questions === false) return false;
  if (!Array.isArray(devices)) return false;
  return devices.some(
    (device) =>
      device !== null &&
      typeof device === 'object' &&
      typeof device.pushToken === 'string' &&
      device.pushToken.length > 0
  );
}

/**
 * Active answer requests per session from one trimmed `session/list` snapshot.
 *
 * Input rows are the trimmed shape produced by
 * `LinkServer.fetchSessionListForWatcher` (`{sessionId, ..., userQuestions?}`),
 * where `userQuestions` is `[{callId, questionCount}]` — the projection's
 * `active` entries, count = `questions.length`. Subagent/teammate children are
 * skipped here as the second line of defence (AC-26; the trim keeps their rows
 * so the turn watcher can label them, and this watcher ignores them).
 *
 * @param {unknown} items session/list `items` array (or the value object)
 * @returns {Map<string, Map<string, {callId: string, questionCount: number}>>}
 */
export function sessionActiveQuestions(items) {
  const list = Array.isArray(items) ? items : Array.isArray(items?.items) ? items.items : [];
  const active = new Map();
  for (const item of list) {
    if (item === null || typeof item !== 'object') continue;
    if (typeof item.sessionId !== 'string' || item.sessionId.length === 0) continue;
    if (isSubagentSessionItem(item)) continue;
    const calls = Array.isArray(item.userQuestions) ? item.userQuestions : [];
    const callsById = new Map();
    for (const call of calls) {
      if (call === null || typeof call !== 'object') continue;
      const callId = typeof call.callId === 'string' && call.callId.length > 0 ? call.callId : undefined;
      if (callId === undefined) continue;
      const questionCount =
        Number.isInteger(call.questionCount) && call.questionCount > 0 ? call.questionCount : 0;
      callsById.set(callId, { callId, questionCount });
    }
    if (callsById.size > 0) active.set(item.sessionId, callsById);
  }
  return active;
}

/**
 * Diff the previous active-question map against a fresh snapshot.
 *
 * Only **newly active** `(sessionId, callId)` pairs notify: an answer that was
 * already active when the watcher started is the baseline, so a plugin restart
 * never re-pushes old questions (DD-15). A call that disappears (answered /
 * cancelled) simply leaves the map; it never notifies.
 *
 * @param {Map<string, Map<string, {callId: string, questionCount: number}>>|undefined} previous
 * @param {unknown} items
 * @returns {{active: Map<string, Map<string, {callId: string, questionCount: number}>>,
 *   added: Array<{sessionId: string, callId: string, questionCount: number}>}}
 */
export function diffActiveQuestions(previous, items) {
  const active = sessionActiveQuestions(items);
  const added = [];
  for (const [sessionId, calls] of active) {
    const previousCalls = previous?.get?.(sessionId);
    for (const [callId, call] of calls) {
      if (previousCalls?.has?.(callId) === true) continue;
      added.push({ sessionId, callId, questionCount: call.questionCount });
    }
  }
  return { active, added };
}

/**
 * Polls `session/list` and notifies on newly active answer requests
 * (`projections.values.userQuestions.active`).
 *
 * DEF-001 round 2: this is the **fallback**, not the primary source. The
 * projection only tracks timed asks (blocking `ask_user_question` calls are
 * never folded into it), so the event-driven
 * `createHostQuestionEventHandler` owns question pushes whenever the host
 * `session/event` bus can be subscribed; LinkServer starts this poll only on
 * the fallback path.
 *
 * Mirrors {@link TurnWatcher}: `sync()` starts/stops the 2s timer as push devices come and go,
 * `pollOnce()` is the test seam. The first successful poll
 * only builds the baseline. A poll failure only affects question pushes (the
 * frame path / turn-end path keep working) and is logged once per distinct
 * message.
 */
export class QuestionWatcher {
  constructor({
    listDevices = () => [],
    fetchSessionList = async () => [],
    notifyQuestion = () => {},
    isAvailable = () => true,
    config = {},
    log = () => {},
    setIntervalFn = setInterval,
    clearIntervalFn = clearInterval,
    setTimeoutFn = setTimeout,
    clearTimeoutFn = clearTimeout,
  } = {}) {
    this.listDevices = listDevices;
    this.fetchSessionList = fetchSessionList;
    this.notifyQuestion = notifyQuestion;
    this.isAvailable = isAvailable;
    this.config = config;
    this.log = log;
    this.setIntervalFn = setIntervalFn;
    this.clearIntervalFn = clearIntervalFn;
    this.setTimeoutFn = setTimeoutFn;
    this.clearTimeoutFn = clearTimeoutFn;
    this.pollIntervalMs =
      Number.isInteger(config.pollIntervalMs) && config.pollIntervalMs >= 250
        ? config.pollIntervalMs
        : DEFAULT_POLL_INTERVAL_MS;
    this.requestTimeoutMs =
      Number.isInteger(config.requestTimeoutMs) && config.requestTimeoutMs >= 100
        ? config.requestTimeoutMs
        : DEFAULT_REQUEST_TIMEOUT_MS;
    this.timer = undefined;
    this.polling = false;
    this.primed = false;
 /** @type {Map<string, Map<string, {callId: string, questionCount: number}>>} */
    this.activeQuestions = new Map();
 /** Last error message, so a repeated failure does not spam the log. */
    this.lastError = undefined;
  }

 /** True while the polling timer is armed (used to suppress frame-path pushes). */
  get active() {
    return this.timer !== undefined;
  }

 /** Start/stop polling for the current device set (called on device changes). */
  sync() {
    const devices = this.safeListDevices();
    const shouldWatch = shouldWatchQuestions({ notifications: this.config, devices });
    if (!shouldWatch) {
      if (this.active) {
        this.stop();
        this.log('question watcher stopped (no push-token device / notifications off)');
      }
      return false;
    }
    if (this.active) return true;
    this.primed = false;
    this.activeQuestions = new Map();
    this.lastError = undefined;
    this.timer = this.setIntervalFn(() => {
      void this.pollOnce();
    }, this.pollIntervalMs);
    if (typeof this.timer?.unref === 'function') this.timer.unref();
    this.log('question watcher started (poll ' + String(this.pollIntervalMs) + 'ms)');
    void this.pollOnce();
    return true;
  }

  stop() {
    if (this.timer !== undefined) {
      this.clearIntervalFn(this.timer);
      this.timer = undefined;
    }
    this.primed = false;
    this.activeQuestions = new Map();
    this.polling = false;
  }

  dispose() {
    this.stop();
  }

 /**
  * One poll cycle. Never throws: transport/host errors are logged (state
  * changes only) and the next interval retries.
  *
  * @returns {Promise<{skipped?: string, primed?: boolean,
  *   added?: Array<{sessionId: string, callId: string, questionCount: number}>, error?: string}>}
  */
  async pollOnce() {
    if (!this.active) return { skipped: 'inactive' };
    if (this.polling) return { skipped: 'busy' };
    const devices = this.safeListDevices();
    if (!shouldWatchQuestions({ notifications: this.config, devices })) {
      this.stop();
      return { skipped: 'no-devices' };
    }
    let available = false;
    try {
      available = this.isAvailable() === true;
    } catch {
      available = false;
    }
    if (!available) return { skipped: 'host-inactive' };
    const device = devices.find((candidate) => typeof candidate?.pushToken === 'string');
    if (device === undefined) return { skipped: 'no-devices' };
    this.polling = true;
    try {
      const items = await this.withTimeout(this.fetchSessionList(device));
      if (!this.primed) {
 // Baseline: questions already active when the watcher started (including
 // after a plugin restart) must not be pushed again.
        this.activeQuestions = sessionActiveQuestions(items);
        this.primed = true;
        this.clearError();
        return { primed: true };
      }
      const { active, added } = diffActiveQuestions(this.activeQuestions, items);
      this.activeQuestions = active;
      this.clearError();
      for (const entry of added) {
        try {
          this.notifyQuestion(entry.sessionId, { callId: entry.callId, questionCount: entry.questionCount });
        } catch (error) {
          this.log('question watcher notify failed: ' + String(error?.message ?? error));
        }
      }
      return { added };
    } catch (error) {
      this.noteError(String(error?.message ?? error));
      return { error: String(error?.message ?? error) };
    } finally {
      this.polling = false;
    }
  }

  safeListDevices() {
    try {
      const devices = this.listDevices();
      return Array.isArray(devices) ? devices : [];
    } catch {
      return [];
    }
  }

  withTimeout(promise) {
    return new Promise((resolve, reject) => {
      let settled = false;
      const timer = this.setTimeoutFn(() => {
        if (settled) return;
        settled = true;
        reject(new Error('question-watch session/list timeout after ' + String(this.requestTimeoutMs) + 'ms'));
      }, this.requestTimeoutMs);
      if (typeof timer?.unref === 'function') timer.unref();
      Promise.resolve(promise).then(
        (value) => {
          if (settled) return;
          settled = true;
          this.clearTimeoutFn(timer);
          resolve(value);
        },
        (error) => {
          if (settled) return;
          settled = true;
          this.clearTimeoutFn(timer);
          reject(error);
        }
      );
    });
  }

  noteError(message) {
    if (message !== this.lastError) {
      this.lastError = message;
      this.log('question watcher poll failed: ' + message);
    }
  }

  clearError() {
    this.lastError = undefined;
  }
}
