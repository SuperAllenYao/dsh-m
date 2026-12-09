/**
 * notifier.js — read-only frame inspector that turns Remote events into APNs
 * notifications (approval arrival / turn end / turn failure).
 *
 * The bridge stays transparent: the frame is forwarded byte-for-byte, and this
 * inspector only parses a copy to decide whether a short push is worthwhile.
 * Notifications never contain message bodies, tool output or reasons — only the
 * event kind, tool name and session id.
 */

import { shortFingerprint } from './audit.js';
import { tokenFingerprint } from './apns.js';
import { normalizeLang, pushBody, pushFallbackTitle } from './i18n.js';

const DEDUPE_LIMIT = 512;

/** iOS UNNotificationCategory identifier registered by the app for approvals. */
export const APPROVAL_CATEGORY = 'dshm-approval';

/**
 * Session title information carried by a push (`session/list` row ->
 * `projections.values.title` + the row's `blank` flag).
 *
 * User requirement: the alert **title** must be the title of the
 * session that triggered the push (the desktop session-card title), and only the
 * **body** describes the event. A session id alone is not enough — the title is
 * looked up through `resolveSessionTitle`.
 *
 * @typedef {{title?: unknown, blank?: unknown}} SessionTitleInfo
 */

/**
 * Pure: pick the alert title for a session.
 *
 * - `info` missing (no row / not polled yet) -> "未命名会话" fallback, so a
 * cold cache still gets a session-shaped title and never a fixed event type;
 * - a non-empty title -> that title (desktop card title);
 * - an empty/blank title -> same wording as the App session list
 * (`apps/ios/DSHm/Protocol/RemoteModels.swift`, `displayTitle`):
 * "新会话" when the row is blank, "未命名会话" otherwise.
 *
 * @param {SessionTitleInfo|null|undefined} info
 * @param {string} fallback session-shaped title used when no title info exists (callers pass "未命名会话")
 * @param {{blank?: string, unnamed?: string}} [labels] localized empty-title wording
 *   (UI copy, not user data: DD-11/AC-17 — a real session title stays verbatim)
 * @returns {string}
 */
export function pushTitleForSession(info, fallback, labels = {}) {
  if (info === null || typeof info !== 'object') return fallback;
  const title = typeof info.title === 'string' ? info.title.trim() : '';
  if (title.length > 0) return title;
  if (info.blank === true) return typeof labels.blank === 'string' ? labels.blank : '新会话';
  return typeof labels.unnamed === 'string' ? labels.unnamed : '未命名会话';
}

/**
 * Session id carried by a session-follow open frame
 * (`{type:'open', streamId, endpoint, payload:{args:{request:{address}}}}').
 * Orders of preference: normal session address, subagent child address, then
 * the flat legacy shapes some clients still send.
 */
function sessionIdFromOpenFrame(frame) {
  if (typeof frame.endpoint === 'string' && !frame.endpoint.includes('session')) return undefined;
  const args = frame.payload?.args;
  const address = args?.request?.address ?? args?.address;
  const candidates = [address?.sessionId, address?.childSessionId, args?.request?.sessionId, args?.sessionId];
  for (const candidate of candidates) {
    if (typeof candidate === 'string' && candidate.length > 0) return candidate;
  }
  return undefined;
}

/**
 * True when one session-follow open frame targets a **subagent/teammate child**
 * address (`kind:"subagent"`, `parentSessionId`, or `childSessionId`).
 *
 * Subagent sessions never push (user requirement 2026-11-05; same policy the
 * TurnWatcher applies to its `session/list` rows). The frame path must know this
 * before it emits approval/question/turn-end alerts for a followed child stream.
 */
export function isSubagentFollowAddress(address) {
  if (address === null || typeof address !== 'object') return false;
  if (address.kind === 'subagent') return true;
  if (typeof address.parentSessionId === 'string' && address.parentSessionId.length > 0) return true;
  if (typeof address.childSessionId === 'string' && address.childSessionId.length > 0) return true;
  return false;
}

function followAddressFromOpenFrame(frame) {
  const args = frame.payload?.args;
  return args?.request?.address ?? args?.address;
}

export class Notifier {
 /**
 * @param {{
 * devices: import('./devices.js').DeviceStore,
 * apns: import('./apns.js').ApnsProvider,
 * audit: import('./audit.js').AuditLog,
 * config: {
 * enabled?: boolean, approval?: boolean, turnEnd?: boolean, failure?: boolean,
 * questions?: boolean, silent?: boolean, silentMinIntervalMs?: number,
 * },
 * log?: (message: string) => void,
 * now?: => number,
 * isTurnEndWatched?: (device) => boolean,
 * isApprovalWatched?: (device) => boolean,
 * isQuestionWatched?: (device) => boolean,
 * resolveSessionTitle?: (sessionId: string) => Promise<SessionTitleInfo|undefined>|SessionTitleInfo|undefined,
 * hostInfo?: () => {hostId?: string, hostName?: string},
 * }} options
 *
 * `resolveSessionTitle` is the session-title source: the caller
 * (link-server) resolves the title of the session that triggered the push from
 * its `session/list` cache, refreshing it on demand. It may be async — the
 * alert is already queued behind `this.queue`, so resolving there never blocks
 * the frame bridge.
 *
 * `hostInfo` (DD-09 / AC-13) is the source of the `hostId` / `hostName` fields
 * every payload root carries, so a phone paired with several Macs can route a
 * notification to the Mac that sent it. A getter, because link-server builds
 * the Notifier before it knows the effective host name. Unit tests that build a
 * Notifier without it keep the pre-multi-Mac payload shape byte for byte.
 */
  constructor({
    devices,
    apns,
    audit,
    config = {},
    log = () => {},
    now = () => Date.now(),
    isTurnEndWatched = () => false,
    isApprovalWatched = () => false,
    isQuestionWatched = () => false,
    resolveSessionTitle = () => undefined,
    hostInfo,
  }) {
 /** Session-title resolver (see the constructor JSDoc above). */
    this.resolveSessionTitle =
      typeof resolveSessionTitle === 'function' ? resolveSessionTitle : () => undefined;
    this.devices = devices;
    this.apns = apns;
    this.audit = audit;
 /** 来源 Mac 的 {hostId, hostName} 取值器（见构造函数 JSDoc）；未注入时 payload 不带这两个字段。 */
    this.hostInfo = typeof hostInfo === 'function' ? hostInfo : undefined;
    this.config = {
      enabled: true,
      approval: true,
      turnEnd: true,
      failure: true,
      questions: true,
      silent: true,
      silentMinIntervalMs: 3000,
      ...config,
    };
    this.log = log;
    this.now = now;
 /**
 * task-5: true while the host-side TurnWatcher owns turn-end delivery for the
 * device (a push-token device is being polled), so the frame path must stay
 * quiet and not double-push. Approval/question frames are unaffected.
 */
    this.isTurnEndWatched = typeof isTurnEndWatched === 'function' ? isTurnEndWatched : () => false;
 /**
  * DEF-001 (DD-14/DD-15/DD-16): while the host path owns approval/question
  * delivery for this device set (host event bus / list-diff watcher active),
  * the frame path must stay quiet so the same event is not pushed twice.
  * Predicates are global by design: the host path is not per-device.
  */
    this.isApprovalWatched = typeof isApprovalWatched === 'function' ? isApprovalWatched : () => false;
    this.isQuestionWatched = typeof isQuestionWatched === 'function' ? isQuestionWatched : () => false;
    this.seen = new Set();
 /** deviceId -> last silent-push timestamp (M4 coalescing window). */
    this.lastSilentAt = new Map();
 /**
 * deviceId|streamId -> sessionId（来自手机侧的 open 帧）。
 * turn/end 事件本身不带 sessionId，通知要深链到会话就必须从 follow 流映射出来。
 */
    this.streamSessions = new Map();
 // deviceId|streamId -> true：该 follow 流指向子代理/teammate 子会话。
 // 用户要求（2026-11-05）：**子代理会话永不推送**——与 TurnWatcher 的
 // 「subagent/teammate children never push」同一口径；frame 路径（审批/提问/
 // 回合结束/失败）也必须抑制，否则手机会收到子代理通知。
    this.subagentStreams = new Set();
    this.queue = Promise.resolve();
  }

  dedupe(key) {
    if (this.seen.has(key)) return false;
    this.seen.add(key);
    if (this.seen.size > DEDUPE_LIMIT) this.seen.delete(this.seen.values().next().value);
    return true;
  }

 /**
 * Inspect one **device → Host** frame (text only, never modified) to learn the
 * session behind each stream. `turn/end` events carry no sessionId, so a
 * turn-end notification would otherwise deep-link nowhere (user report
 * tapping it opened the workspace list instead of the session).
 */
  observeDevice(device, data, isBinary) {
    if (!this.config.enabled || isBinary) return;
    let frame;
    try {
      frame = JSON.parse(typeof data === 'string' ? data : data.toString('utf8'));
    } catch {
      return;
    }
    if (frame === null || typeof frame !== 'object') return;
    const streamId = typeof frame.streamId === 'string' ? frame.streamId : undefined;
    if (streamId === undefined) return;
    const key = device.deviceId + '|' + streamId;
    if (frame.type === 'open') {
      const sessionId = sessionIdFromOpenFrame(frame);
      if (sessionId === undefined) this.streamSessions.delete(key);
      else this.streamSessions.set(key, sessionId);
 // DEF-002: 记住这条 follow 流是否指向子代理会话；`observe` 用它抑制全部推送。
      if (isSubagentFollowAddress(followAddressFromOpenFrame(frame))) this.subagentStreams.add(key);
      else this.subagentStreams.delete(key);
      return;
    }
    if (frame.type === 'end' || frame.type === 'cancel' || frame.type === 'error') {
      this.streamSessions.delete(key);
      this.subagentStreams.delete(key);
    }
  }

 /** Inspect one upstream mux frame (text only) without modifying it. */
  observe(device, data, isBinary) {
    if (!this.config.enabled || isBinary) return;
    let frame;
    try {
      frame = JSON.parse(typeof data === 'string' ? data : data.toString('utf8'));
    } catch {
      return;
    }
    const value = frame?.type === 'item' ? frame.value : undefined;
    if (value === undefined || value === null) return;
 // DEF-002 / 用户要求：子代理会话永不推送。open 帧记下的子代理流在这里统一
 // 短路——审批、提问、回合结束、失败都不发 alert，也不发后台静默推送。
    const streamId =
      typeof frame.streamId === 'string'
        ? frame.streamId
        : (typeof value.streamId === 'string' ? value.streamId : undefined);
    if (streamId !== undefined && this.subagentStreams.has(device.deviceId + '|' + streamId)) {
      this.log('suppressed subagent push: ' + String(value.type ?? value.event ?? 'event') + ' stream=' + streamId);
      return;
    }
    if (value.type === 'waterfall' && value.event === 'approval/request') {
 // DEF-001 (DD-14): the host event bus owns approval delivery whenever it is
 // active — the frame path would push the same event a second time.
      if (this.isApprovalWatched(device)) {
        this.log('suppressed frame-path approval push: host path active');
        return;
      }
      if (!this.config.approval || !this.dedupe('approval|' + String(value.eventId))) return;
      const rawToolName = typeof value.request?.toolName === 'string' ? value.request.toolName.trim() : '';
      if (rawToolName.length === 0) this.log('approval push missing toolName: ' + String(value.eventId));
      // Payload keeps the historical placeholder; the body localizes it.
      const toolName = rawToolName.length > 0 ? rawToolName : '未知工具';
      const sessionId = typeof value.agentId === 'string' ? value.agentId : undefined;
      this.notify(device, {
        kind: 'approval',
 // title = the triggering session's title; body follows the device language
 // (AC-17) and only describes the pending action.
        titleSessionId: sessionId,
        bodyParams: { toolName: rawToolName },
        threadId: sessionId,
 // Frame-path fallback keeps the pre-existing shape (C-4): eventId + category
 // make iOS render the 允许/拒绝 actions (M4). The host path never sends them.
        category: APPROVAL_CATEGORY,
        data: { type: 'approval', toolName, eventId: value.eventId, sessionId: value.agentId },
      });
      return;
    }
    if (value.type === 'waterfall' && value.event === 'user-questions/request') {
 // DEF-001 (DD-15): the host-side list watcher owns question delivery while it
 // is running; keep the frame path as the fallback for hosts without it.
      if (this.isQuestionWatched(device)) {
        this.log('suppressed frame-path question push: host path active');
        return;
      }
      if (!this.config.questions || !this.dedupe('question|' + String(value.eventId))) return;
      const questions = Array.isArray(value.request?.questions) ? value.request.questions : [];
 // A waterfall without usable questions can only open an empty card; the
 // iOS side treats it as not answerable as well (StreamFrames P1-4).
      if (questions.length === 0) return;
      const sessionId = typeof value.agentId === 'string' ? value.agentId : undefined;
      this.notify(device, {
        kind: 'question',
        titleSessionId: sessionId,
        bodyParams: { count: questions.length },
        threadId: sessionId,
        data: {
          type: 'question',
          eventId: value.eventId,
          sessionId: value.agentId,
          questionCount: questions.length,
        },
      });
      return;
    }
    if (value.type === 'event' && value.event?.type === 'turn/end') {
      const event = value.event;
      const reasonKind = event.data?.reason?.kind ?? 'completed';
      const streamId = typeof frame.streamId === 'string' ? frame.streamId : undefined;
      const sessionId =
        typeof event.data?.sessionId === 'string' && event.data.sessionId.length > 0
          ? event.data.sessionId
          : (streamId === undefined ? undefined : this.streamSessions.get(device.deviceId + '|' + streamId));
 // task-5 (user requirement): turn-end delivery must not depend on the phone
 // following the session. When the host-side TurnWatcher is polling (a
 // push-token device exists), it owns turn-end notifications and this frame
 // path stays quiet so the device is not pushed twice.
      if (reasonKind === 'completed' && this.isTurnEndWatched(device)) return;
      const key = 'turn|' + String(sessionId ?? '') + '|' + String(event.seq);
      if (!this.dedupe(key)) return;
      if (reasonKind === 'completed') {
        if (!this.config.turnEnd) return;
        this.notify(device, {
          kind: 'turn-end',
          titleSessionId: sessionId,
 // Title carries the session; the body only describes the event (device language).
          threadId: sessionId,
          data: { type: 'turn-end', sessionId },
        });
        return;
      }
      if (reasonKind === 'error') {
        if (!this.config.failure) return;
        this.notify(device, {
          kind: 'failure',
          titleSessionId: sessionId,
 // The protocol has no error text on turn/end (only reason.kind), so
 // there is no cheap detail to append: report the event only.
          threadId: sessionId,
          data: { type: 'failure', sessionId },
        });
      }
      return;
    }
  }

 /** Stop accepting new notifications and drop dedupe state (dispose path). */
  dispose() {
    this.seen.clear();
    this.lastSilentAt.clear();
    this.queue = Promise.resolve();
  }

 /**
 * Resolve the alert title — and whether the session is a **subagent child** —
 * for one push.
 *
 * `title` is the session-shaped fallback (localized when omitted); `titleSessionId` is the
 * session the alert belongs to, resolved through `resolveSessionTitle`. The
 * resolver may be async (link-server refreshes its `session/list` title cache
 * on demand) — this runs inside the send queue, never on the bridge path.
 *
 * A subagent row carries `parentSessionId`; the user requirement (2026-11-05) is
 * that subagent sessions **never push**, so `notify` suppresses the alert and
 * the silent push whenever this returns a parent (second line of defence when
 * the open frame was not observed, e.g. the plugin restarted mid-stream).
 */
  async alertTitleInfo(titleSessionId, fallbackTitle, lang, titleInfo) {
    // UI copy (not user data): the empty-title wording follows the device
    // language; a real session title is always shown verbatim.
    const labels = { blank: pushFallbackTitle(lang, true), unnamed: pushFallbackTitle(lang, false) };
    const fallback =
      typeof fallbackTitle === 'string' && fallbackTitle.length > 0 ? fallbackTitle : labels.unnamed;
    let info = titleInfo;
    if (info === undefined) {
      if (typeof titleSessionId !== 'string' || titleSessionId.length === 0) {
        return { title: fallback };
      }
      try {
        info = await this.resolveSessionTitle(titleSessionId);
      } catch {
        info = undefined;
      }
    }
    const parentSessionId =
      typeof info?.parentSessionId === 'string' && info.parentSessionId.length > 0
        ? info.parentSessionId
        : undefined;
    return {
      title: pushTitleForSession(info, fallback, labels),
      ...(parentSessionId === undefined ? {} : { parentSessionId }),
    };
  }

 /**
  * Queue one alert push for one device.
  *
  * `lang` comes from the device record (`language`, C-2; missing/invalid -> zh)
  * and selects the body wording + empty-title fallback (AC-17). A real session
  * title is user data and is never translated.
  *
  * `dedupeKey` is intentionally NOT part of this method: one event fans out to
  * several devices, so the caller dedupes **once per event** before the loop
  * (`link-server` host paths) or before calling `notify` (frame path).
  *
  * @returns {boolean} true when the alert was queued for delivery.
  */
  notify(device, { kind, title, titleSessionId, titleInfo, body, bodyParams, threadId, data, category, collapseId }) {
    const lang = normalizeLang(device?.language);
    const resolvedBody = body !== undefined ? body : pushBody(lang, kind, bodyParams ?? {});
    const delivery = this.apns.mode === 'ready' ? 'push' : this.apns.mode;
    this.audit.record('notify.' + kind, {
      deviceId: device.deviceId,
      delivery,
      pushToken: device.pushToken === undefined ? 'none' : tokenFingerprint(device.pushToken),
 // A short correlation fingerprint only — never the event payload.
      ref: shortFingerprint(String(data?.eventId ?? data?.sessionId ?? '')),
    });
    if (device.pushToken === undefined) return false;
    this.queue = this.queue
      .then(async () => {
        const resolvedTitle = await this.alertTitleInfo(titleSessionId, title, lang, titleInfo);
        if (resolvedTitle.parentSessionId !== undefined) {
 // 用户要求：子代理会话永不推送（alert 与后台静默推送都不发）。
          this.log('suppressed subagent push: ' + kind + ' session=' + String(titleSessionId));
          this.audit.record('notify.suppressed-subagent', {
            deviceId: device.deviceId,
            delivery,
            kind,
            ref: shortFingerprint(String(resolvedTitle.parentSessionId)),
          });
          return { suppressed: true };
        }
        let result;
        try {
          result = await this.apns.send({
            deviceToken: device.pushToken,
            environment: device.pushEnvironment,
            topic: this.apns.topic,
            title: resolvedTitle.title,
            body: resolvedBody,
            threadId,
            data: this.withHostFields(data),
            category,
            collapseId,
          });
        } finally {
 // Only non-subagent events reach the silent (background refresh) push.
          this.sendSilent(device, kind, data);
        }
        return result;
      })
      .then((result) => {
        if (result?.ok === false) this.log('APNs send failed (' + kind + '): ' + String(result.error));
      })
      .catch((error) => this.log('APNs send failed (' + kind + '): ' + String(error?.message ?? error)));
    return true;
  }

 /**
 * 给 payload 根补上来源 Mac 的 `hostId` / `hostName`（DD-09 / AC-13）。
 * 调用方：notify（alert）与 sendSilent（后台刷新）。真值：APNs payload JSON 根字段，
 * App 点通知时先按 hostId 找 Mac 档案、再在该连接里开会话。
 * 未注入 hostInfo（单测）或取不到非空字符串时原样返回 `data`，不改既有 payload 形状。
 */
  withHostFields(data) {
    if (typeof this.hostInfo !== 'function') return data;
    let info;
    try {
      info = this.hostInfo() ?? {};
    } catch {
      info = {};
    }
    const hostId = typeof info.hostId === 'string' && info.hostId.length > 0 ? info.hostId : undefined;
    const hostName = typeof info.hostName === 'string' && info.hostName.length > 0 ? info.hostName : undefined;
    if (hostId === undefined && hostName === undefined) return data;
    const root = data === undefined || data === null || typeof data !== 'object' ? {} : { ...data };
    if (hostId !== undefined) root.hostId = hostId;
    if (hostName !== undefined) root.hostName = hostName;
    return root;
  }

 /**
 * M4: background refresh push (content-available) for the same key events.
 *
 * Coalesced per device with `silentMinIntervalMs` so a burst of turn-ends does
 * not burn the iOS background budget; the alert push above is never coalesced.
 * The payload is `{aps:{"content-available":1}, type:"sync", reason, sessionId?, hostId?, hostName?}`
 * — iOS refreshes data only, it never answers/approves from a silent push.
 */
  sendSilent(device, kind, data) {
    if (this.config.silent !== true) return;
    if (device.pushToken === undefined) return;
    const now = this.now();
    const last = this.lastSilentAt.get(device.deviceId);
 // The first silent push for a device always goes out; only a burst inside
 // the window is coalesced.
    if (last !== undefined && now - last < this.config.silentMinIntervalMs) return;
    this.lastSilentAt.set(device.deviceId, now);
    this.audit.record('notify.sync', {
      deviceId: device.deviceId,
      delivery: this.apns.mode === 'ready' ? 'push' : this.apns.mode,
      reason: kind,
      ref: shortFingerprint(String(data?.eventId ?? data?.sessionId ?? '')),
    });
    this.queue = this.queue
      .then(() => this.apns.send({
        deviceToken: device.pushToken,
        environment: device.pushEnvironment,
        topic: this.apns.topic,
        silent: true,
        data: this.withHostFields({
          type: 'sync',
          reason: kind,
          ...(data?.sessionId === undefined ? {} : { sessionId: data.sessionId }),
          ...(data?.eventId === undefined ? {} : { eventId: data.eventId }),
        }),
      }))
      .then((result) => {
        if (result.ok === false) this.log('APNs silent send failed (' + kind + '): ' + String(result.error));
      })
      .catch((error) => this.log('APNs silent send failed (' + kind + '): ' + String(error?.message ?? error)));
  }
}