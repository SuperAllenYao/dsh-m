import Combine
import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif

/// P0 (detail spinner): what a deferred `session/follow` open should do next.
///
/// `openStream()` cannot open while the link is down; the old code simply returned
/// there and recovery relied on `generation` changing. That misses two real paths:
/// (a) a **silent dsh-m/2 resume**, which keeps the generation on purpose
/// (`P1ResumePlan.bumpGeneration == false`), and (b) a phase flip that lands before
/// SwiftUI installs the view's `.onChange`. This policy makes the recovery explicit
/// and bounded: wait while the link is busy, open exactly once as soon as it is
/// connected, and surface a retryable error after `deferredStreamOpenTimeout`
/// instead of spinning forever.
enum DeferredStreamOpenPolicy {
    enum Action: Equatable {
 /// Nothing was deferred (or the stream is already open): do nothing.
        case idle
 /// Link not ready yet: keep waiting; the deadline task owns the failure.
        case wait
 /// Link is ready and nothing is open: open the stream now (idempotent).
        case open
 /// Deadline elapsed with the link still down: surface the retry entry.
        case fail
    }

    static func action(
        phaseIsConnected: Bool,
        wantsStream: Bool,
        hasOpenStream: Bool,
        deadlineElapsed: Bool
    ) -> Action {
        // DEF-001 修复：`wantsStream` 表达「详情页在屏、应该有会话流」，不再用
        // 「本次是否处于 defer 状态」表达。旧口径下 10s 截止会清掉 defer 标记，
        // 之后链路恢复（P1 silent resume 不递增 generation）就再也不会补开会话流，
        // 快照永远不来 → 进度条与历史消息永远不加载。
        guard wantsStream else { return .idle }
 // A stream that is already open wins over any stale deferral: reopening it
 // would replace the live handle and drop frames.
        if hasOpenStream { return .idle }
        if phaseIsConnected { return .open }
        return deadlineElapsed ? .fail : .wait
    }
}

/// task-2：「打开详情页」是否要立刻踢一次重连（纯函数，单测覆盖）。
///
/// 用户报障「有时进入会话详情后要等很多秒进度条才开始加载」。列表页有
/// LinkService.handlePageEnter()——链路处于.reconnecting /.disconnected 时取
/// 消退避等待、立即重连（该入口注释原文：an explicit page enter is a user-visible
/// resume and must not wait for it）。详情页原本没有这个入口：用户在退避窗口
/// （0.5–10 s，scheduleReconnect 的指数退避）里点进会话时，首窗与历史补齐只能
/// 等下一次退避，恰好就是「等很多秒」的形态。
///
/// 判定口径（与列表页一致，避免重启正在进行的握手）：
/// -.reconnecting /.disconnected → true：取消退避，立即重连；
/// -.connecting → false：重启会把正要成功的 TLS/WSS 轮次取消（P0-5 教训）；
/// -.connected → false：复用现有链路（P0-5 reuse-first）；
/// -.unpaired /.needsRepair → false：重连无意义，走配对/修复流程。
enum DetailOpenReconnectPolicy {
    static func shouldReconnectNow(_ phase: LinkService.Phase) -> Bool {
        switch phase {
        case .reconnecting, .disconnected:
            return true
        case .unpaired, .connecting, .connected, .needsRepair:
            return false
        }
    }
}

/// task-2：历史补齐第一页的「并行预取」判定（纯函数，单测覆盖）。
///
/// 用户报障「进度条加载速度太慢 / 首屏后很久才开始加载」。缓存命中时，第一页
/// `session/page` 原本要等「缓存读盘 → 合成快照应用 → rows 重建」全部做完才发出；
/// 这三步都是主线程/本地工作，而翻页只依赖缓存 payload 里的 cursor + oldestSeq。
/// 因此在应用缓存**之前**就把第一页请求发出去，让网络与本地恢复并行。
///
/// 只在「缓存 payload 确实还有更早历史、详情页在屏、链路可用、journal 还空」时预取；
/// 任何条件不满足都不发额外请求（零浪费口径）。
///
/// task-3：`shouldConsume` 同时约束页间流水线的下页预取
/// （`runHistoryFillLoop` 每页消费）——预取结果只能用于它当初请求的 beforeSeq。
enum FillPagePrefetchPolicy {
    static func shouldPrefetch(
        payloadOldestSeq: Int?,
        payloadHasMore: Bool?,
        journalIsEmpty: Bool,
        detailOnScreen: Bool,
        transportAvailable: Bool
    ) -> Bool {
        guard payloadHasMore == true, journalIsEmpty, detailOnScreen, transportAvailable else {
            return false
        }
        guard let oldest = payloadOldestSeq else { return false }
        return oldest > 0
    }

 /// 预取结果只能用于它当初请求的 beforeSeq；journal 前沿变了就必须丢弃重取。
    static func shouldConsume(prefetchedBeforeSeq: Int?, requestedBeforeSeq: Int) -> Bool {
        guard let prefetched = prefetchedBeforeSeq else { return false }
        return prefetched == requestedBeforeSeq
    }
}

/// Retry policy for the exact `/api/changes.summary` fetch (task-2: cross-end
/// file-change consistency, handoff §2.4).
///
/// The protocol says the Host keeps one turn's file summary in process memory and
/// drops it on a restart / session release, so **404 is the only terminal failure**.
/// Everything else — timeout / TLS / relay 5xx / the relay proxy's own 404
/// `route/not-allowed` (packages/dsh-m-link/lib/link-server.js:1618-1623) — is
/// retried with a 1 s → 2 s → 4 s backoff so a network handover or relay hiccup
/// does not pin the meta.diffs aggregate for the rest of the session.
enum FileChangesFetchPolicy {
 /// Reply bodies the relay proxy uses when the failure is on the relay side, not
 /// the Host releasing the summary. A bare 404 without these is the Host's.
    static let relayFailureMarkers = [
        "route/not-allowed",
        "upstream-connect-failed",
        "upstream-unreachable",
    ]

    enum FailureKind: Equatable {
 /// Host really dropped the summary: stop; the fallback is all we have.
        case hostReleased
 /// Network / relay / auth / decoding fault: retry with backoff.
        case transient
    }

    enum Decision: Equatable {
        case retry(delay: TimeInterval)
        case giveUp
    }

 /// 1 s → 2 s → 4 s (three retries after the first attempt).
    static let backoff: [TimeInterval] = [1, 2, 4]
    static var maxRetries: Int { backoff.count }

    static func failureKind(for error: Error) -> FailureKind {
        guard let linkError = error as? LinkError,
              case let .httpStatus(status, body) = linkError,
              status == 404 else { return .transient }
        if relayFailureMarkers.contains(where: { body.contains($0) }) { return .transient }
        return .hostReleased
    }

    static func decision(afterFailure kind: FailureKind, retriesMade: Int) -> Decision {
        guard kind == .transient else { return .giveUp }
        guard retriesMade < maxRetries else { return .giveUp }
        return .retry(delay: backoff[max(0, retriesMade)])
    }
}

/// Bookkeeping for the newest turn's exact summary fetch: which seq is loading,
/// how many retries were made, and which seqs are 404-terminal. Value type so the
/// transitions are unit-tested. `loadingSeqs` is what keeps the card/sheet from
/// presenting the fallback numbers while the exact ones are still being fetched
/// (the reported 18-vs-50-file mismatch, handoff §2.1).
struct FileChangesFetchState: Equatable {
    enum Outcome: Equatable {
        case scheduledRetry(delay: TimeInterval)
        case failedPermanently
        case failedTransiently
    }

    private(set) var loadingSeqs: Set<Int> = []
    private(set) var attempts: [Int: Int] = [:]
    private(set) var terminalSeqs: Set<Int> = []

    mutating func begin(seq: Int) {
        loadingSeqs.insert(seq)
        if attempts[seq] == nil { attempts[seq] = 0 }
    }

    mutating func succeeded(seq: Int) {
        loadingSeqs.remove(seq)
        attempts[seq] = nil
    }

    mutating func failed(seq: Int, error: Error) -> Outcome {
        let kind = FileChangesFetchPolicy.failureKind(for: error)
        let retriesMade = attempts[seq] ?? 0
        switch FileChangesFetchPolicy.decision(afterFailure: kind, retriesMade: retriesMade) {
        case .giveUp:
            loadingSeqs.remove(seq)
            attempts[seq] = nil
            if kind == .hostReleased { terminalSeqs.insert(seq) }
            return kind == .hostReleased ? .failedPermanently : .failedTransiently
        case .retry(let delay):
            attempts[seq] = retriesMade + 1
            return .scheduledRetry(delay: delay)
        }
    }

    mutating func reset() {
        loadingSeqs.removeAll()
        attempts.removeAll()
        terminalSeqs.removeAll()
    }

    func isLoading(_ seq: Int?) -> Bool {
        guard let seq else { return false }
        return loadingSeqs.contains(seq)
    }

    func isTerminal(_ seq: Int) -> Bool { terminalSeqs.contains(seq) }
    func retriesMade(_ seq: Int) -> Int { attempts[seq] ?? 0 }
}

// MARK: - Exact summary 本地缓存（Host 释放后的精确数字）

/// 成功取到的 `/api/changes.summary` 按 `sessionId + seq` 落盘缓存。
///
/// 协议 §3.9：Host 只在进程内存里持有最近一轮 summary，重启 / 释放会话后 exact
/// fetch 必然 404。缓存让 App 下次打开同一会话时仍先显示 Host 口径的精确数字，
/// 而不是退回工具聚合（#2：数字不因取数失败而「看起来变了」）。
///
/// UserDefaults 单键存一个条目数组；容量上限 `maxEntries`（默认 200）条，超出后
/// 按写入时间淘汰最旧。纯值类型 + 可注入 defaults，便于单测用独立 suite。
struct FileChangesSummaryCache {
    struct StoredFile: Codable, Equatable {
        var path: String
        var display: String?
        var added: Int?
        var deleted: Int?
    }

    struct StoredSummary: Codable, Equatable {
        var turn: Int?
        var files: [StoredFile]
        var total: Int?
        var added: Int?
        var deleted: Int?

        init(_ summary: ChangesSummaryValue) {
            turn = summary.turn
            files = summary.files.map {
                StoredFile(path: $0.path, display: $0.display, added: $0.added, deleted: $0.deleted)
            }
            total = summary.total
            added = summary.added
            deleted = summary.deleted
        }

        var value: ChangesSummaryValue {
            ChangesSummaryValue(
                turn: turn,
                files: files.map {
                    ChangesSummaryValue.File(
                        path: $0.path,
                        display: $0.display,
                        added: $0.added,
                        deleted: $0.deleted
                    )
                },
                total: total,
                added: added,
                deleted: deleted
            )
        }
    }

    struct Entry: Codable, Equatable {
        var sessionId: String
        var seq: Int
        var savedAt: Double
        var summary: StoredSummary
    }

    static let defaultsKey = "DSHm.fileChanges.exactSummaries.v1"
 /// 跨会话总条目上限。200 条约几十 KB，正常使用远用不满；超出淘汰最旧。
    static let defaultMaxEntries = 200

    var defaults: UserDefaults = .standard
    var maxEntries = FileChangesSummaryCache.defaultMaxEntries
    /// 按档案分区（DD-05 / BASIS-07）：摘要里只有 sessionId、没有 Mac 维度，两台 Mac 的同号会话会串；
    /// 有档案时读写 `<档案 uuid>.` 前缀键（解绑按前缀清），nil 沿用旧键。键的拼法与列表折叠状态同一处。
    var profileId: UUID? = nil

    /// 当前实际读写的键。
    var storageKey: String { WorkspaceViewModel.scopedDefaultsKey(Self.defaultsKey, profileId: profileId) }

 /// 该会话已缓存的 exact 摘要（seq → summary）。命中即可直接显示精确数字。
    func load(sessionId: String) -> [Int: ChangesSummaryValue] {
        var result: [Int: ChangesSummaryValue] = [:]
        for entry in entries() where entry.sessionId == sessionId {
            result[entry.seq] = entry.summary.value
        }
        return result
    }

    mutating func save(_ summary: ChangesSummaryValue, sessionId: String, seq: Int) {
        var all = entries().filter { !($0.sessionId == sessionId && $0.seq == seq) }
        all.append(Entry(
            sessionId: sessionId,
            seq: seq,
            savedAt: Date().timeIntervalSince1970,
            summary: StoredSummary(summary)
        ))
        if all.count > maxEntries {
            all.sort { $0.savedAt < $1.savedAt }
            all.removeFirst(all.count - maxEntries)
        }
        persist(all)
    }

    private func entries() -> [Entry] {
        guard let data = defaults.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    private func persist(_ entries: [Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

/// Session detail state: owns the session/follow subscription, applies frames
/// through SessionJournal and rebuilds render rows (turn grouping).
@MainActor
final class SessionViewModel: ObservableObject {
    let sessionId: String
 /// `session/follow` address. Subagent sessions (Agent Teams teammates) carry a
 /// durable parent address; see SessionFollowAddress.
    let address: SessionFollowAddress
 /// v5.4 task-13: non-nil when this detail was opened as a child subagent
 /// session from its parent (drives subagents/prompt + interruptByParent).
    let subagentContext: SubagentSessionContext?

 /// 会话流：**一条平铺的消息行流** + 运行状态 + 最新一轮文件变更。
 /// 设计决策删除 turn UI，与 DSH 桌面端一致；turn 边界只参与派生状态。
    @Published private(set) var flow = SessionFlow()
 /// 渲染行速记（视图/单测读它，等价于 `flow.rows`）。
    var rows: [FlowRow] { flow.rows }
 /// task-5: 空白会话（窗口里没有任何事件且不在加载）——空态/状态图标派生用。
 /// computed：事件与 `isLoading` 都是 @Published，视图会跟着重算。
    var isBlankSession: Bool { journal.events.isEmpty && !isLoading }
    @Published private(set) var isLoading = true
    @Published private(set) var isRunning = false
    @Published private(set) var liveAssistantText: String = ""
 /// task-5: 实时思考文本（`assistant-stream` 的 reasoning-delta，10Hz 节流发布）。
 /// 与 `liveAssistantText` 同生命周期：持久 `assistant/message` / `turn/end` /
 /// snapshot 结算后清空（空串 = 没有可展示的思考）。
    @Published private(set) var liveReasoningText: String = ""
 /// task-5: 实时「准备中」的工具调用（`tool-call-delta` 按 index 合并）。
 /// 持久 `tool/call` / `assistant/message` / `turn/end` / snapshot 结算后清空。
    @Published private(set) var liveToolPreparations: [LiveToolPreparation] = []
 /// task-5: 上一轮 turn 是否失败（状态图标用）。`turn/end.reason.kind` ∈
 /// interrupted/blocked/error → true；completed/aborted（或无 reason）→ false；
 /// 新 `turn/start` → false；snapshot 重建后按窗口内最后一条 turn 边界重算。
    @Published private(set) var lastTurnFailed: Bool = false
    @Published private(set) var streamErrorText: String?
    @Published private(set) var title: String?
    @Published private(set) var permissionsValue: String?
    @Published private(set) var todos: [JSONValue]?
    @Published private(set) var planActive: Bool = false
    @Published private(set) var modelSelectionText: String?
 /// v0.2.0 model selection: `session/modelCatalog` result.
    @Published private(set) var modelCatalog: ModelCatalog?
 /// v0.2.0: current durable selection parsed from
 /// `projections.values.modelSelection.next` (falls back to `lastUsed`).
    @Published private(set) var modelSelection: ModelSelection?
    @Published private(set) var modelCatalogLoading = false
    @Published private(set) var modelCatalogErrorText: String?
 /// DEF-002：通知进详情时首帧可能早于链路恢复，`session/modelCatalog` 会失败一次。
 /// 记录「已经尝试过」，供链路恢复/回前台/首帧快照做补载；没有尝试过时不抢先发请求
 /// （详情 `.task` 是正常入口）。
    private var modelCatalogLoadAttempted = false
 /// A `session/selectModel` round trip is in flight (rows disabled).
    @Published private(set) var modelSelecting = false
 /// Selection submitted and awaiting the Host's answer (row spinner).
    @Published private(set) var modelSelectionPending: ModelSelection?
 /// Sheet-local failure text of the last selection attempt.
    @Published private(set) var modelSelectionErrorText: String?
    @Published private(set) var approvalPolicy: String?
    @Published private(set) var sandboxMode: String?
 /// M5: selectable permission presets of this session. Loaded lazily from the
 /// read-only `permissionPresets/catalog` proxy when the permission sheet opens;
 /// a failed load leaves the list empty so re-opening the sheet retries.
    @Published private(set) var presetOptions: [PermissionPresetOption] = []
 /// M5: host-recommended preset — the sheet's highlight fallback until the
 /// session's own `permissions.currentValue` lands in the projections.
    @Published private(set) var presetDefault: String?
 /// M5: a `POST /session/permission` round trip is in flight (rows disabled).
    @Published private(set) var permissionSwitching = false
 /// M5: sheet-local failure text (preset switch or catalog load).
    @Published private(set) var permissionSwitchError: String?
 /// M5: catalog fetch in flight (drives the sheet placeholder).
    @Published private(set) var permissionCatalogLoading = false
    @Published private(set) var sending = false
    @Published private(set) var actionErrorText: String?
 /// DD-01: relay 帧的到达时间（仅供诊断，全工程 0 读取点）。**不能**是
 /// `@Published`：每个 relay 帧都写一次，会让 `SessionDetailView` 的 body
 /// 逐帧全量重算（`messageItems` 重建 O(groups)）。
    private(set) var lastEventAt: Date?

 /// v5.5 §14.5: context-window usage of this session. Seeded from the
 /// `session/follow` snapshot projections (first frame), then refreshed by the
 /// throttled `session/list` read after `assistant/attempt` / turn activity.
    @Published private(set) var contextPressure: ContextPressureValue?
 /// v5.4: client-side prompt queue while a turn runs (see `PromptQueue`).
    @Published private(set) var queuedPrompts = PromptQueue()
 /// Round2 §3 (task-2): optimistic echoes for prompts the host accepted but has
 /// not materialized as durable `user/message` events yet. The important case
 /// is `mode:"steer"`: the host only inserts it into the running agent's inbox
 /// and appends the durable message when the turn reaches its next step, which
 /// can lag by a whole tool call — the App used to paint nothing until then.
    @Published private(set) var pendingUserEchoes = SessionRowBuilder.PendingUserEchoStore()
 /// task-2 / tech-design §14: pending user-question calls of this session
 /// (projection `userQuestions.active`; refreshed by snapshot and after answers).
    @Published private(set) var activeUserQuestions: [UserQuestionCall] = []
 /// v5.4 compatibility: the detail/list status line only needs the count.
    var userQuestionsActiveCount: Int { activeUserQuestions.count }
 /// v5.4: parsed parent `subagentCatalog` projection (task-13 consumes it).
    @Published private(set) var subagentCatalog: [SubagentCatalogEntry] = []
 /// v0.2.0 live discovery: the projection only arrives with a journal snapshot,
 /// so children reported by `session/list` are kept separately and merged into
 /// `subagentCatalog` (see `SubagentCatalogMerge`).
    private var projectionSubagents: [SubagentCatalogEntry] = []
    private var discoveredSubagents: [SubagentCatalogEntry] = []
 /// v5.4 task-13: runtime status of child subagent sessions (parent detail only).
    @Published private(set) var subagentRuntimes: [String: SubagentRuntime] = [:]
    @Published var draft: String = ""
 /// R2 (design 2.4): debounce pipeline persisting the draft to DraftStore.
    private var draftPersistCancellable: AnyCancellable?
 /// Exact-fetch (protocol §3.9) summaries keyed by workspace/changes seq.
    @Published private(set) var fileChangeSummaries: [Int: ChangesSummaryValue] = [:]
 /// task-2: loading/retry/404-terminal bookkeeping of the exact fetch. While
 /// `loadingSeqs` contains the newest seq the card/sheet show a loading state
 /// instead of the meta.diffs fallback numbers.
    @Published private(set) var fileChangeFetch = FileChangesFetchState()
 /// Seqs the Host really released (404 only). Computed view of the fetch state.
    var fileChangeUnavailableSeqs: Set<Int> { fileChangeFetch.terminalSeqs }
 /// #2: 成功取到的 exact summary 的磁盘缓存（Host 进程内存释放后仍显示精确数字）。
 /// 单测可替换成独立 UserDefaults suite，避免污染标准域。
    var fileChangesSummaryCache = FileChangesSummaryCache(profileId: CacheIO.currentProfileId())
 /// 懒加载的「本会话」磁盘缓存镜像；一旦载入就不再每次渲染读 UserDefaults。
    private var loadedFileChangesSummaryCache: [Int: ChangesSummaryValue]?

    private(set) var journal = SessionJournal()
 /// M2b-2: the detail was first painted from the on-disk window cache. The live
 /// `session/follow` snapshot replaces it (sequence de-duplication in
 /// `SessionJournal`); the detail banner clears as soon as that snapshot lands.
    @Published private(set) var isShowingCachedWindow = false
 /// M2b-2: the restored window is older than the 24h display TTL (still shown).
    @Published private(set) var cachedWindowIsStale = false

 // MARK: - Automatic full-history load (view contract)

 /// Increments after each merged history batch. The detail view re-anchors the
 /// scroll position when it changes (bottom-follow or visible-row anchor).
    @Published private(set) var historyBatchToken: Int = 0
 /// Cached render groups (folded process groups), rebuilt together with the rows.
 /// The view body reads this directly and never recomputes O(rows) per render.
    @Published private(set) var flowGroups: [FlowRowGroup] = []
 /// E2E-only filler diagnostics (e2e-history-fill). The product path leaves it nil.
    @Published private(set) var historyFillProbeValue: String?

 /// Internal filler state. The only UI coupled to it is the 2pt top progress
 /// bar in `SessionDetailView.messageList` (handoff r4 §2.1 / §6.3-8); the
 /// filler itself stays silent (user: 无痕), and completed/failed/idle show nothing.
    enum HistoryFillState: String {
        case idle
        case loading
        case completed
        case failed
        case pausedOffline
    }
 /// Observable so the detail view can render the top 2pt fill progress bar
 /// (handoff r4 §6.3-8). All writes happen on the MainActor (class is @MainActor).
    @Published private(set) var historyFillState: HistoryFillState = .idle
 /// Deterministic progress of the full-history filler (design r2, approved
 /// ). `nil` while hidden: no older history, reveal delay, or after
 /// the completion fade. `SessionDetailView` renders the top 2pt bar from it.
    @Published private(set) var historyFillProgress: HistoryFillProgress?
    private var fillProgressTracker = HistoryFillProgressTracker()
    private var fillProgressRevealTask: Task<Void, Never>?
    private var fillProgressHideTask: Task<Void, Never>?
    private var fillProgressRevealed = false
    private var fillProgressRevealedAt: Date?
    private var fillProgressSawCacheRestore = false
 /// The off-main first-paint cache read finished (hit or miss): the progress
 /// origin may be armed once the first-screen window is known.
    private var firstPaintCacheFinished = false
    private var historyFillTask: Task<Void, Never>?
    private var historyFillStartedAt: Date?
    private var historyFillCompletedAt: Date?
 /// DEF-010: `journal.olderHistoryUnloadCount` as of the last completion. A
 /// window rebuild that discarded loaded history moves the journal's counter,
 /// which voids the completion (the window that was filled is gone).
    private var historyFillCompletedUnloadCount = 0
    private var historyFillPages = 0
 /// L3e：详情加载时间线（AC-05/AC-06 取证，只记录不设门）。
    private(set) var historyLoadTimeline = HistoryLoadTimeline()
    private var historyFillBytes = 0
    private var historyFillFailures = 0
 /// Consecutive *transient* (link/transport) page failures. Reset on any progress;
 /// bounded by `historyFillTransientRetryLimit` so a flaky 5G/relay burst keeps
 /// retrying (unconditional full history) without spinning forever.
    private var historyFillTransientRetries = 0
 /// ~30 retries with 1/2/4s capped backoff ≈ 2 minutes of tolerated link trouble.
 /// A real-device 10× run once hit 6 consecutive transient failures (~30s) and the
 /// old code marked the fill terminally `failed` with `hasMore=1` — the session
 /// never reached its first event until reopened.
    private static let historyFillTransientRetryLimit = 30

 /// Consecutive empty `session/page` replies while the Host still claims older
 /// history. Bounded by `historyFillEmptyPageRetryLimit` so a Host that keeps
 /// answering `records: []` cannot spin the filler forever.
    private var historyFillEmptyPages = 0
 /// Watchdog bookkeeping: the fill can
 /// end up failed/idle after a transient failure or after `reopenStream()`
 /// cancelled the task and reset the state; nothing re-starts it afterwards.
    private var lastHistoryFillWatchdogAt: Date?
    private var historyFillWatchdogTask: Task<Void, Never>?
    private var historyFillWatchdogRestarts = 0
 /// Last successful page merge (probe: real-device logs can tell "still
 /// progressing" from "stalled after N pages").
    private var historyFillLastProgressAt: Date?
 /// Test seam: watchdog cooldown in seconds (production 10s; unit tests set 0
 /// to drive deterministic recovery without wall-clock waits).
    var historyFillWatchdogCooldown: TimeInterval = 10
 /// Test seam: scales the filler's retry sleeps (production 1.0; unit tests set
 /// 0 so the 1/2/4s backoff sequences run instantly).
    var historyFillBackoffScale: Double = 1
 /// Empty pages (with 1/2/4s backoff) after which the fill is treated as done.
    private static let historyFillEmptyPageRetryLimit = 3
    private var historyFillForegroundObserver: NSObjectProtocol?

 // MARK: - DEBUG-only 自动化取证钩子（生产 env 不设置 → 零行为）
 //
 // `DSHM_FILL_PACE_MS`：把补齐每页之间的间隔拉长，好让自动化真机场景能跨多个
 // 插入批次持续滚动（只改节奏，不改数据/布局/发布语义）。
    private static let jitterFillPaceSeconds: Double = {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["DSHM_FILL_PACE_MS"],
              let ms = Double(raw), ms > 0 else { return 0 }
        return ms / 1000.0
        #else
        return 0
        #endif
    }()

 /// A history/older batch was merged but its rows rebuild has not run yet: the
 /// view anchors on historyBatchToken, so the token must change *after* the rows
 /// are on screen.
    private var pendingHistoryBatch = false
 /// True between start() and stop(): the filler only runs while the detail lives.
    private var detailOnScreen = false

 // MARK: - 协议 v1（projV1）投影历史页 / lazy-fetch 状态

 /// 投影流式历史页是否可用：P1 通道协商成功（`welcome.caps.projV1=true`）且
 /// 测试 loader 未接管。false = 走既有 JSON 页路径（契约 §6 兼容矩阵）。
    private var projectedHistoryFillEnabled: Bool {
        historyPageLoader == nil && (link?.projectedHistoryAvailable ?? false)
    }

 /// lazy-fetch（契约 §7）在途/已成功的目标 seq（同一行重复点击只发一次）。
    private var lazyFullFetchInFlight: Set<Int> = []
    private var lazyFullFetched: Set<Int> = []

 /// 7 段客户端埋点（契约 §9）：投影页/帧/回退累计与各段时刻。
 ///
 /// **同一时间轴**：`action`（进入动作）= 0 = `historyFillStartedAt`，其余各段
 /// 都是相对该起点的毫秒（`projectedElapsedMs()`）。AC-10 要求
 /// `action ≤ connect ≤ firstByte ≤ firstChunkDecoded ≤ firstPixel ≤
 /// lastFrame ≤ fullHistory` 且强制 `lastFrame ≤ fullHistory`——所以 `connect`
 /// 取「连接完成在本时间轴上的位置」（进入动作前已连接 → 0），**不是**连接轮次
 /// 耗时；轮次耗时另记 `connectMs`（AC-03 证据，口径 = `ConnectionMetrics`）。
    private var projV1PageCount = 0
    private var projV1FrameCount = 0
    private var projV1FallbackPages = 0
 /// 契约 §9 要求的失败诊断计数（DD-11 失败分支必须可观测）：
 /// - `projV1FrameTimeouts`：帧间空闲超时次数（`min(10s, unary 超时)`）；
 /// - `projV1PartialPageRetries`：页未收齐（含超时/中断/解码失败）导致按新
 /// beforeSeq 重取的次数。二者可同时自增（超时导致的半页重取是典型情况）。
    private var projV1FrameTimeouts = 0
    private var projV1PartialPageRetries = 0
    private var projV1ConnectMs: Int?
    private var projV1FirstByteMs: Int?
    private var projV1FirstChunkDecodedMs: Int?
    private var projV1FirstPixelMs: Int?
    private var projV1LastFrameMs: Int?
    private var projV1FullHistoryMs: Int?
 /// 投影页内最小 seq（用于契约 §5 的 next cursor 纯函数）。
    private var projV1PageMinSeq: Int?
 /// lazy-fetch 成功后强制一次全量派生重建（data 变了但窗口 seq 范围没变，
 /// 增量分支会误判 "unchanged"）。
    private var forceFullRebuild = false

 /// E2E/指标 gate（沿用既有 AppModel/ConnectionMetrics 口径）：只有该 gate 下
 /// 才挂隐藏可访问元素 `proj-v1-metrics` / `proj-v1-history-progress`。
    static var projV1MetricsEnabled: Bool {
        #if DEBUG
 // hosted 单测无法改进程环境变量：允许测试用 seam 直接打开 gate（只影响
 // Debug 构建；Release/E2E 仍只看环境变量）。
        if let override = projV1MetricsTestOverride { return override }
        #endif
        let env = ProcessInfo.processInfo.environment
        return env["DSHM_E2E"] == "1" || env["DSHM_STARTUP_METRICS"] == "1"
    }

    #if DEBUG
 /// 单测 seam：强制开关 `proj-v1-metrics` gate（nil = 按环境变量）。
    static var projV1MetricsTestOverride: Bool?
    #endif

 /// E2E 隐藏元素 `proj-v1-metrics` 的单行 JSON（nil = 非 gate/无数据）。
 /// 字段口径见 Lead 跨段约定与契约 §9：mode/action/connect/firstByte/
 /// firstChunkDecoded/firstPixel/fullHistory/lastFrame/pages/frames/fallbacks/
 /// events/oldestSeq/rows（未发生的段省略）。
    @Published private(set) var projV1MetricsValue: String?
 /// E2E 隐藏元素 `proj-v1-history-progress`：`oldest=..;hasMore=0|1;full=0|1`。
    @Published private(set) var projV1HistoryProgressValue: String?

 /// Oldest loaded log position (diagnostics/tests only: the view has no entry).
    var oldestLoadedSeq: Int? { journal.oldestSeq }
 /// Test seam：分页状态（lazy-fetch 窄页的 hasMore 不得改动它）。
    var hasMoreOlderForTesting: Bool { journal.hasMoreOlder }
 /// Test seam：某事件当前的 data（lazy-fetch 全文回填断言用）。
    func eventDataForTesting(seq: Int) -> JSONValue? {
        journal.events.first { $0.seq == seq }?.data
    }
 /// The session's first event is loaded (filler terminal state).
    var reachedFirstEvent: Bool { journal.hasReachedOldest }

 /// M2b-2: first-paint cache read+apply cost (ms).
    private(set) var cacheLoadMilliseconds: Double = 0
    #if DEBUG
 /// Test seam: rows rebuilds since init. The 300-message cache restore must
 /// rebuild exactly once (no per-chunk rebuild/scroll flash).
    private(set) var rebuildRowsCountForTesting = 0
 /// task-3 test seam（L3c 流水线时序取证）：每页「原始 JSONValue 到手」与
 /// 「合入完成」的单调钟时刻。断言「页 N+1 的请求先于页 N 的合入」用
 /// （请求时刻由测试 loader 自己记录，同一 CACurrentMediaTime 时钟）。
    private(set) var historyFillPageArrivedAtForTesting: [CFTimeInterval] = []
    private(set) var historyFillPageMergedAtForTesting: [CFTimeInterval] = []
    #endif
    private let windowCache: SessionWindowCacheStore
 /// Phone-sized first session/follow window (12-20 messages).
    private(set) var firstWindowMessages: Int
    private var cacheSaveTask: Task<Void, Never>?
    private var firstPaintCacheTask: Task<Void, Never>?
 /// task-2：缓存恢复期间并行发出的第一页历史预取（见 FillPagePrefetchPolicy）。
 /// task-3（L3c）：同一单槽被页间流水线循环复用（页 N 到手即预取页 N+1）。
    private struct FillPagePrefetch {
        let beforeSeq: Int
 /// nil = 预取失败（正常网络路径会按原语义重试，不把失败当结果用）。
        let value: JSONValue?
    }
    private var fillPagePrefetchTask: Task<Void, Never>?
    private var fillPagePrefetch: FillPagePrefetch?
 /// task-3（L3c）：在途预取的 beforeSeq——任务落地前 take 也要能匹配判定。
    private var fillPagePrefetchInFlightBeforeSeq: Int?
    private var cachedChunksTask: Task<Void, Never>?
    private(set) var didRestoreFirstPaintCache = false
 /// Compatibility alias for older tests/E2E (same value).
    var didRestoreWindowFromCache: Bool { didRestoreFirstPaintCache }
 /// 打开阶段的锚底信号：缓存窗口先上屏、live 快照后到；视图在它为 true 之前
 /// 必须无条件贴底（冷启动/通知深链进入时"停在旧消息"的根因）。
    @Published private(set) var hasLiveSnapshot = false

 // MARK: - Detail state / seams (unchanged by the autoload refactor)

 /// E2E-gated in-app detail timing (detail-metrics hidden element).
    @Published private(set) var detailMetricsValue: String?
 /// E2E in-app send clock (send-metrics hidden element).
    @Published private(set) var sendMetricsValue: String?
    private var detailViewVisible = false
    private var detailFirstFrameMarked = false
 /// #1/#2: 已发起过 exact 请求的 seq（UI 不再用它表达 loading，只做去重/诊断）。
    private(set) var requestedFileChangeSeqs: Set<Int> = []
 /// task-2: retry timers and stale-completion guards per changes seq.
    private var fileChangeRetryTasks: [Int: Task<Void, Never>] = [:]
    private var fileChangeFetchTokens: [Int: Int] = [:]
    private var fileChangeFetchTokenValue = 0
 /// task-2: lifecycle reset triggers (network path / foreground / reconnect).
    private var lastFileChangeNetworkGeneration = NetworkPathMonitor.shared.changeGeneration
    private var lastFileChangeLinkConnected = false
    #if canImport(UIKit)
    private var fileChangeForegroundObserver: NSObjectProtocol?
    #endif
    private weak var link: LinkService?
 /// M5 test seams (unit tests have no socket).
    var permissionCatalogLoader: (() async throws -> PermissionPresetCatalog)?
    var permissionSwitcher: ((String) async throws -> SessionPermissionUpdate)?
    private var permissionCatalogLoaded = false
 /// v0.2.0 model-selection test seams.
    var modelCatalogLoader: (() async throws -> ModelCatalog)?
    var modelSelector: ((ModelSelection) async throws -> ModelSelection)?
    private var modelCatalogLoaded = false
    private var modelCatalogUnknownSelection: ModelSelection?
 /// DD-05: last time a `model/selection` event was handled. `nil` = this Host has
 /// never pushed one (old Host, or a fresh session before the first switch), which
 /// arms the 30s `session/follow` refollow fallback below.
    private var lastModelSelectionEventAt: Date?
 /// DD-05: 30s refollow timer (`session/follow` snapshot replay) while
 /// `lastModelSelectionEventAt == nil`; only runs while the detail is on screen.
    private var modelRefollowTimer: Task<Void, Never>?
    private var stream: RemoteStreamHandle?
    private var restartTask: Task<Void, Never>?
    private var rebuildTask: Task<Void, Never>?
    private var pendingEchoStaleTask: Task<Void, Never>?
    private var liveTextThrottleTask: Task<Void, Never>?
    private var observedGeneration = -1
 /// P0: `openStream()` ran while the link was down; the phase sink (and the
 /// view's `.onChange` fallback) re-opens it once the link is ready. A silent
 /// dsh-m/2 resume deliberately does not bump `generation`, so generation
 /// alone cannot recover this.
    private var streamOpenDeferred = false
 /// Bounded wait for a deferred open: after this the UI shows a retryable
 /// error instead of an unbounded spinner.
    private var deferredStreamOpenDeadlineTask: Task<Void, Never>?
 /// Budget for the deferred open (P0 detail-spinner fix: ≤10 s, then retry UI).
    static let deferredStreamOpenTimeout: TimeInterval = 10
    private var pendingRebuild = false
 /// Incremental render state (B's FlowState): auto-detects append/prepend/reset
 /// from the journal window so a running turn does not rebuild all rows.
    private var renderState = SessionRowBuilder.FlowState()
    private var lastKnownRunning = false
    private var subagentDebounceTask: Task<Void, Never>?
    private var lastSubagentCatalogIds: [String] = []
    private var projectionUserQuestions: [UserQuestionCall] = []
    private var liveUserQuestionWaterfalls: [UserQuestionWaterfall] = []
    private var pendingUserQuestionsCancellable: AnyCancellable?
    private var phaseCancellable: AnyCancellable?
    private var locallyAnsweredCallIds: Set<String> = []
    private var userQuestionSubmitGate = UserQuestionSubmitGate()
    private var dismissedLiveWaterfallEventIds: Set<String> = []

 /// Display text for the v5.5 status-strip context cell.
    var contextPressureText: String { contextPressure?.displayText ?? "—" }

 // MARK: - Model selection (v0.2.0)

 /// DD-05: the selection the status strip and the model sheet display.
 /// Session projection first (`journal.modelSelection`, kept live by the
 /// `model/selection` event), deployment default from `session/modelCatalog`
 /// as the fallback for fresh sessions. Derived value only — never written back
 /// to the session or the catalog.
    var effectiveModelSelection: ModelSelection? {
        if let modelSelection { return modelSelection }
        guard let defaultSelection = modelCatalog?.defaultSelection else { return nil }
        return ModelSelection(defaultSelection: defaultSelection)
    }

 /// Status-strip model entry content. `nil` for subagent sessions (desktop
 /// parity: addressed subagent sessions expose no model selection).
    var modelTriggerState: ModelTriggerState? {
        guard !isSubagentSession else { return nil }
        if let catalog = modelCatalog {
            return catalog.triggerState(for: effectiveModelSelection, isLoading: modelCatalogLoading)
        }
        if modelCatalogLoading {
            return ModelTriggerState(text: L10n.t("正在加载模型…"), isLoading: true)
        }
        return ModelTriggerState(text: L10n.t("请选择模型"), isLoading: false)
    }

 /// True when the status-strip model entry should open the selection sheet.
    var canSelectModel: Bool { !isSubagentSession }

 /// Child session id -> catalog label, used by collapsed relay cards.
    var subagentLabels: [String: String] {
        var labels: [String: String] = [:]
        for entry in subagentCatalog {
            labels[entry.id] = entry.displayLabel
        }
        return labels
    }

 // MARK: - Subagent context / capsule (v5.4 task-13)

    var isSubagentSession: Bool { subagentContext != nil }
    var isReadOnlySubagent: Bool { subagentContext?.isReadOnly ?? false }
    var subagentReadOnlyReason: String? { subagentContext?.readOnlyReason }

 /// Bottom capsule state for the parent (main) session detail.
    var subagentCapsule: SubagentCapsuleState {
        SubagentCapsuleState.resolve(catalogCount: subagentCatalog.count, runtimes: Array(subagentRuntimes.values))
    }

    init(
        address: SessionFollowAddress,
        subagentContext: SubagentSessionContext? = nil,
        windowCache: SessionWindowCacheStore = SessionWindowCacheStore()
    ) {
 // M2b-2c: t0 for the detail in-app metric (init entry = first in-app work
 // after the tap). E2E-gated; no product behavior.
        DetailMetrics.begin(sessionId: address.sessionId)
 // L3e：加载时间线的同口径 t0（不受 E2E 门限制，纯记录）。
        historyLoadTimeline.markDetailEnter()
        self.address = address
        self.sessionId = address.sessionId
        self.subagentContext = subagentContext
        self.windowCache = windowCache
 // Phone-sized first window; the full history is filled automatically in the
 // background (the manual "load earlier" feature is gone).
        self.firstWindowMessages = SessionWindowPolicy.deviceFirstWindowMessages
        DetailMetrics.setFirstWindow(self.firstWindowMessages)
 // R2 (design 2.4): restore the persisted draft (a back-navigation or app
 // backgrounding used to silently drop what the user had typed), then
 // persist edits on a 500 ms debounce; flushDraft() covers disappear and
 // scene backgrounding, submitDraft() deletes on send.
        draft = DraftStore.shared.text(for: address.sessionId) ?? ""
        startDraftPersistence(sessionId: address.sessionId)
 // The first-paint cache is read/decoded off-main after init: the route switch
 // and the first render must never wait for disk IO / JSON decoding (user bug:
 // tapping a session froze ~1s before the detail appeared). The cached chunks
 // are applied when they arrive; the live follow snapshot supersedes the tail.
        startFirstPaintCacheRestore()
    }

 /// Plain-session shorthand (APNs deep links know only the session id).
    convenience init(sessionId: String) {
        self.init(address: .session(sessionId: sessionId))
    }

 // MARK: - 会话流排障日志（DSHM_DEBUG_STREAM=1 时才有输出）

    private static let debugStreamLogging =
        ProcessInfo.processInfo.environment["DSHM_DEBUG_STREAM"] == "1"

    private func dbg(_ message: @autoclosure () -> String) {
        guard Self.debugStreamLogging else { return }
        NSLog("[STREAMDBG] %@", message())
    }

 /// 真机闪回取证的轻量日志（仅 `DSHM_SCROLLDBG=1`；不做编码/无额外 UI 影响）。
    private static let scrollDbgLogging =
        ProcessInfo.processInfo.environment["DSHM_SCROLLDBG"] == "1"

    private func scrollDbg(_ message: @autoclosure () -> String) {
        guard Self.scrollDbgLogging else { return }
        NSLog("[SCROLLDBG] %@", message())
    }

 // MARK: - First-paint cache (newest up-to-300 messages, chunked)

 /// Kicks off the off-main cache read. Called from init: it must never block the
 /// first render, so the disk read + JSON decode + synthetic snapshot build all
 /// happen away from the main thread.
    private func startFirstPaintCacheRestore() {
        guard firstPaintCacheTask == nil else { return }
        let store = windowCache
        let targetSessionId = sessionId
        firstPaintCacheTask = Task { [weak self] in
            let started = Date()
            let loaded = await Task.detached(priority: .userInitiated) {
                store.load(sessionId: targetSessionId)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.firstPaintCacheFinished = true
            self.cacheLoadMilliseconds = Date().timeIntervalSince(started) * 1000
            guard let loaded else {
                self.dbg("first-paint cache miss")
                return
            }
 // task-2：缓存 payload 已在手，第一页 session/page 只依赖它的
 // cursor/oldestSeq。先发请求、让出主线程一拍（让请求真正上线），再应用缓存
 // 与重建 rows —— 网络与本地恢复并行，补齐第一页提前一段本地恢复时间
 // 。
            self.startFirstFillPagePrefetch(loaded.payload)
            await Task.yield()
 // 让出期间 live 快照可能先到：journal 前沿已不是 payload 的 oldestSeq，
 // 预取结果不会被消费——立即取消，避免白拉一页大 payload。
            if !self.journal.events.isEmpty { self.cancelFillPagePrefetch() }
            self.applyFirstPaintCache(loaded)
        }
    }

 /// Test seam: wait for the off-main first-paint cache restore (hit or miss).
    func awaitFirstPaintCacheForTesting() async {
        await firstPaintCacheTask?.value
    }

 // MARK: - 首屏缓存恢复期间的历史页预取
 // MARK: - 页间流水线预取

 /// 缓存 payload 一读回来就发第一页 session/page（不等待 journal 应用/rows 重建）。
 /// 只在 payload 确实还有更早历史时调用；结果由 fetchHistoryPage 按 beforeSeq 消费。
    private func startFirstFillPagePrefetch(_ payload: SessionWindowCachePayload) {
        guard FillPagePrefetchPolicy.shouldPrefetch(
            payloadOldestSeq: payload.oldestSeq,
            payloadHasMore: payload.hasMore,
            journalIsEmpty: journal.events.isEmpty,
            detailOnScreen: detailOnScreen,
            transportAvailable: historyFillTransportAvailable()
        ) else { return }
        guard let beforeSeq = payload.oldestSeq else { return }
 // journal 此时还是空的（cursor=-1）：首页预取的 throughSeq 必须用 payload.cursor。
        startFillPagePrefetch(beforeSeq: beforeSeq, throughSeq: payload.cursor)
    }

 /// 发一页 session/page 预取进单槽：首页缓存预取（task-2）与页间流水线
 /// （task-3 L3c：页 N 的 JSONValue 到手即发页 N+1）共用。槽位被占
 /// （在途/未消费）时跳过——流水深度恒为 1；取消/暂停路径由
 /// cancelFillPagePrefetch 统一清理。失败语义不变：槽内 value=nil，
 /// 消费方按正常网络路径重取。
 /// `throughSeq` 缺省用当前 journal.cursor；首页缓存预取时 journal 还空，
 /// 必须显式传 payload.cursor（翻旧页只受 beforeSeq 上界约束，throughSeq
 /// 的新旧不影响页内容——见 SessionJournal.prepend 的语义注释）。
    private func startFillPagePrefetch(beforeSeq: Int, throughSeq: Int? = nil) {
 // 协议 v1：投影路径逐帧消费，整页 JSON 预取没有收益（反而
 // 强制整页缓冲）；投影走 projectedHistoryFillEnabled 时跳过预取流水线。
        guard !projectedHistoryFillEnabled else { return }
        guard fillPagePrefetchTask == nil, fillPagePrefetch == nil else { return }
        guard historyFillTransportAvailable() else { return }
        let args = Self.historyPageRequestArgs(
            address: address,
            throughSeq: throughSeq ?? journal.cursor,
            beforeSeq: beforeSeq,
            maxMessages: historyPageMessages
        )
        let loader = historyPageLoader
        let link = link
        fillPagePrefetchInFlightBeforeSeq = beforeSeq
        fillPagePrefetchTask = Task { [weak self] in
            #if DEBUG
            let started = CACurrentMediaTime()
            #endif
            var prefetched: JSONValue?
            do {
                if let loader {
 // L3e：请求真正发出的时刻才是 firstPageRequest 锚点。
                    self?.markPageRequestIssued(beforeSeq: beforeSeq, source: "prefetch")
                    prefetched = try await loader(args)
                } else if let link, link.phase.isConnected {
                    self?.markPageRequestIssued(beforeSeq: beforeSeq, source: "prefetch")
                    prefetched = try await link.unary("session/page", args: args)
                }
            } catch {
                prefetched = nil
            }
            #if DEBUG
            PerfProbe.shared.record("pageNetwork", ms: (CACurrentMediaTime() - started) * 1000)
            #endif
            guard let self, !Task.isCancelled else { return }
            self.fillPagePrefetch = FillPagePrefetch(beforeSeq: beforeSeq, value: prefetched)
            self.fillPagePrefetchTask = nil
            self.fillPagePrefetchInFlightBeforeSeq = nil
        }
    }

 /// L3e：session/page 请求发出的统一时间线锚点。
 /// 首页只记一次（AC-05 硬线段的终点）；之后的发出只进 ScrollHitchProbe
 /// （帧归因用，env 门控零开销）。
    private func markPageRequestIssued(beforeSeq: Int, source: String) {
        let isFirst = !historyLoadTimeline.hasFirstPageRequest
        historyLoadTimeline.markFirstPageRequest()
        if isFirst {
            ScrollHitchProbe.mark("fillFirstPageRequest", ["beforeSeq": beforeSeq, "source": source])
        } else {
            ScrollHitchProbe.mark("fillPageRequest", ["beforeSeq": beforeSeq, "source": source])
        }
    }

 /// 消费与本次请求 beforeSeq 匹配的预取页；失败/不匹配时返回 nil，由正常网络路径重取。
 ///
 /// task-3（L3c）：槽里可能是「在途」的下页预取——循环处理完页 N 的
 /// 解码/合入时，页 N+1 的请求通常还在路上。beforeSeq 匹配时等它落地再消费
 /// （等价于循环自己发出的那条请求，不重复发）；失败（槽内 value=nil）与
 /// 不匹配照旧返回 nil 走正常网络路径，退避/重试语义不变。
    private func takePrefetchedHistoryPage(beforeSeq: Int) async -> JSONValue? {
        if let prefetch = fillPagePrefetch {
            fillPagePrefetch = nil
            guard FillPagePrefetchPolicy.shouldConsume(
                prefetchedBeforeSeq: prefetch.beforeSeq,
                requestedBeforeSeq: beforeSeq
            ) else { return nil }
            return prefetch.value
        }
        guard let task = fillPagePrefetchTask,
              let inFlightBeforeSeq = fillPagePrefetchInFlightBeforeSeq,
              FillPagePrefetchPolicy.shouldConsume(
                  prefetchedBeforeSeq: inFlightBeforeSeq,
                  requestedBeforeSeq: beforeSeq
              ) else { return nil }
        await task.value
        guard let prefetch = fillPagePrefetch else { return nil }
        fillPagePrefetch = nil
        return prefetch.value
    }

    private func cancelFillPagePrefetch() {
        fillPagePrefetchTask?.cancel()
        fillPagePrefetchTask = nil
        fillPagePrefetch = nil
        fillPagePrefetchInFlightBeforeSeq = nil
    }

    private func applyFirstPaintCache(_ loaded: SessionWindowCacheStore.Loaded) {
        let payload = loaded.payload
        guard !payload.chunks.isEmpty else { return }
        didRestoreFirstPaintCache = true
 // fix(autoload): the cache read/decode runs off-main, so on a hot
 // cache + fast link the live `session/follow` snapshot can land *before* this
 // restore finishes. The snapshot frame clears `isShowingCachedWindow`
 // (see `applyJournalUpdate`), so setting it here afterwards would re-arm the
 // 「显示本地缓存，正在同步…」banner/spinner with no further snapshot to clear it
 // (real-device manual repro: still visible after 65s on an idle session).
 // Only advertise the cached window when no live snapshot has been applied.
        if !hasLiveSnapshot {
            isShowingCachedWindow = true
            cachedWindowIsStale = loaded.isStale
        }
        DetailMetrics.setCacheHit(true)
        DetailMetrics.markCacheRestored(milliseconds: cacheLoadMilliseconds)
        #if DEBUG
        PerfProbe.shared.measure("cacheRestoreApply", ["chunks": payload.chunks.count]) {
            if journal.events.isEmpty {
                applyCachedSyntheticSnapshot(payload)
            } else {
                mergeCachedOlderEvents(payload: payload, olderThan: journal.oldestSeq ?? Int.max)
            }
        }
        #else
        if journal.events.isEmpty {
            applyCachedSyntheticSnapshot(payload)
        } else {
            mergeCachedOlderEvents(payload: payload, olderThan: journal.oldestSeq ?? Int.max)
        }
        #endif
        isLoading = false
        syncFillDiagnostics()
 // （缓存深度 300 条）：整个缓存窗口在上面用一次 journal update 合并
 // 完；journal update 会排一个 40ms 防抖 rebuild，这里取消它，让恢复只 rebuild
 // rows 一次。 真机闪回的根因正是逐 chunk prepend：每块都重建 rows 并
 // 触发滚底，表现为「内容出现后 1–2 秒内整页快速闪两次 + 视口上跳再回底」
 // （热缓存每次打开必现）。现在缓存一次性上屏，更早历史交给后台补齐引擎
 // （HistoryFiller），内容一致且没有中途插入抖动。
        rebuildTask?.cancel()
        rebuildTask = nil
        pendingRebuild = false
        rebuildRows()
        maybeMarkDetailFirstFrame()
        startHistoryFillIfPossible()
    }

 /// Applies the whole cached window (newest 300 messages) as ONE synthetic
 /// snapshot: header/projections plus the contiguous cached records. The live
 /// follow snapshot replaces the tail later and the journal keeps the (contiguous)
 /// cached prefix — one journal update, one rows rebuild.
    private func applyCachedSyntheticSnapshot(_ payload: SessionWindowCachePayload) {
 // chunks are newest-first and each chunk is seq-ascending: flatten to one
 // chronological list. Keep only the newest gap-free run (defensive: a corrupt
 // or mixed payload must never punch a hole into the journal — a hole hides
 // whole turns and cannot be repaired by paging).
        let cached = payload.chunks.reversed().flatMap { $0 }.sorted { $0.seq < $1.seq }
        let records = SessionJournal.contiguousSuffix(of: cached)
            .map { SnapshotRecord(type: "event", event: $0, seq: $0.seq) }
        guard !records.isEmpty else { return }
        let header = payload.header ?? SessionHeader(
            version: nil, id: sessionId, createdAt: nil, cwd: nil, isSeeded: nil, agentPreset: nil
        )
        let snapshot = SessionSnapshot(
            type: "snapshot",
            header: header,
            cursor: payload.cursor,
            records: records,
            hasMore: payload.hasMore ?? true,
            projections: payload.projections,
            assistantStream: nil
        )
        let update = journal.apply(snapshot: snapshot)
        applyJournalUpdate(update)
        contextPressure = journal.contextPressure
    }

 /// Merges the cached window older than the current journal front in ONE prepend
 /// (contiguous suffix only) when the live snapshot beat the cache restore.
    private func mergeCachedOlderEvents(payload: SessionWindowCachePayload, olderThan: Int) {
        let cached = payload.chunks.reversed().flatMap { $0 }.sorted { $0.seq < $1.seq }
        let older = cached.filter { $0.seq < olderThan }
        guard let front = journal.oldestSeq, !older.isEmpty else { return }
 // Only a gap-free suffix that touches the current front can be merged; a
 // stale payload that does not reach front-1 is rejected and refetched by the
 // filler (no hidden holes).
        let kept = SessionJournal.contiguousSuffix(of: older).filter { $0.seq < front }
        guard kept.last?.seq == front - 1 else { return }
        let update = journal.prepend(events: kept, hasMoreOlder: true)
        applyJournalUpdate(update)
    }

 /// E2E follow probe: counts
 /// the follow lifecycle so a test can tell an opened-but-ended stream from
 /// a live one. Format: opened/snap/events/ended/err/sent.
    @Published private(set) var followProbeValue = "opened=0;snap=0;events=0;ended=0;err=-;sent=0"
    private var followOpenedCount = 0
    private var followSnapshotCount = 0
    private var followEventCount = 0
    private var followEndedCount = 0
    private var followErrorCode = "-"
    private var followSentCount = 0

    private func refreshFollowProbe() {
        followProbeValue = "opened=\(followOpenedCount);snap=\(followSnapshotCount);events=\(followEventCount);ended=\(followEndedCount);err=\(followErrorCode);sent=\(followSentCount)"
    }

    private var followProbeCoalesceTask: Task<Void, Never>?

 /// Burst path (event/snapshot frames). Republishing @Published on every
 /// frame invalidated the detail body hundreds of times during a large
 /// session's initial load and pushed first-row materialization past the
 /// first post-switch sample (push-switch blank-viewport E2E regression,
 /// branch failed rowsImmediate>0 while main passed; flow rows
 /// appeared ~0.1-0.2s later, 2s count was healthy). Coalesce to one publish
 /// per 250ms trailing-edge; lifecycle transitions (open/end/error/sent)
 /// stay immediate. E2E polls the probe at 2s granularity, so this is
 /// test-equivalent.
    private func refreshFollowProbeCoalesced() {
        guard followProbeCoalesceTask == nil else { return }
        followProbeCoalesceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            self.followProbeCoalesceTask = nil
            self.refreshFollowProbe()
        }
    }

 /// Test seam: apply one raw session/follow item value (snapshot/event/...).
 /// 测试 seam：**同步**应用一帧。生产路径走后台解码流水线（handleItem），
 /// 但单测需要在一次调用内看到效果，因此这里保持同步解码 + 同步处理。
    func applyStreamValue(_ value: JSONValue?) {
        guard let value else { return }
        lastEventAt = Date()
        do {
            processFrame(try SessionStreamFrame.decode(value))
        } catch {
            let detail = FrameDecodeFailure.describe(error, frame: value)
            dbg("frame decode failed: " + detail)
            streamErrorText = L10n.f("帧解析失败: %@", detail)
        }
    }

 /// Test seam: sequence numbers currently in the journal window.
    var eventSeqs: [Int] { journal.events.map(\.seq) }

 /// Debounced window write so a running turn does not write on every frame.
    private func scheduleCacheSave() {
        cacheSaveTask?.cancel()
        cacheSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.cacheSaveTask = nil
            self.saveWindowCacheNow()
        }
    }

 /// Persists the newest up-to-300-message window (chunked first-paint cache).
 /// Only after a live snapshot: a cache restored without a network round-trip
 /// must keep its original savedAt (it may be stale).
    func saveWindowCacheNow() {
        guard hasLiveSnapshot, !journal.events.isEmpty else { return }
        let projections = ProjectionValues(
            asOfSeq: journal.projectionsAsOfSeq,
            values: journal.projections
        )
        #if DEBUG
        PerfProbe.shared.measure("cacheSave", [
            "events": journal.events.count,
            "cursor": journal.cursor,
        ]) {
            writeWindowCache(projections: projections)
        }
        #else
        writeWindowCache(projections: projections)
        #endif
    }

    private func writeWindowCache(projections: ProjectionValues) {
 // Cache depth: the newest 300 messages, split into ~20-message (one screen)
 // chunks. Older history is never persisted.
        windowCache.saveAsync(
            sessionId: sessionId,
            cursor: journal.cursor,
            hasMore: journal.hasMore,
            header: journal.header,
            projections: projections,
            events: journal.events,
            windowMessages: firstWindowMessages,
            messagesPerScreen: SessionWindowPolicy.cachedChunkMessages,
            screens: SessionWindowPolicy.cachedScreens
        )
    }

 // MARK: - M2b-2c detail in-app timing

 /// Called from the detail view's onAppear: marks the shell frame (header /
 /// composer / message skeleton on screen, content not required yet).
    func markDetailShellFrame() {
        DetailMetrics.markShellFrame()
        publishDetailMetricsValue()
    }

 /// Called from the detail view when the first message content is painted.
    func markDetailFirstContent() {
        DetailMetrics.markFirstContent()
        detailFirstFrameMarked = true
        publishDetailMetricsValue()
    }

 /// Publishes the legacy detail metrics plus the autoload key group
 /// (tapMs / shellMs / contentMs / fillMs / fillPages / fillOldest).
    private func publishDetailMetricsValue() {
        guard let base = DetailMetrics.valueString else {
            detailMetricsValue = nil
            return
        }
        if let extra = DetailMetrics.autoloadValueString {
            detailMetricsValue = base + ";" + extra
        } else {
            detailMetricsValue = base
        }
    }

 /// Called from the detail view's onAppear: marks the detail's first content once
 /// the header title and/or the first message rows are available. Idempotent.
    func markDetailViewAppeared() {
        detailViewVisible = true
        maybeMarkDetailFirstFrame()
    }

    private func maybeMarkDetailFirstFrame() {
        guard detailViewVisible, !detailFirstFrameMarked else { return }
        guard title != nil || !rows.isEmpty else { return }
        detailFirstFrameMarked = true
        DetailMetrics.markFirstContent()
        publishDetailMetricsValue()
    }

    private func markDetailNetworkApplied() {
        DetailMetrics.markNetworkApplied()
        publishDetailMetricsValue()
    }

 /// Called from SessionDetailView once the running/turn indicator is on screen
 /// after a send (E2E in-app metric; no product behavior).
    func markSendTurnVisible() {
        SendMetrics.markTurnVisible()
        sendMetricsValue = SendMetrics.valueString
    }

 // MARK: - Lifecycle

    func attach(link: LinkService) {
        self.link = link
 // G1 (task-6): merge live $events user-question waterfalls into the published
 // cards — on current builds the projection is always empty.
        pendingUserQuestionsCancellable = link.$pendingUserQuestions
            .receive(on: RunLoop.main)
            .sink { [weak self] waterfalls in
                self?.applyPendingUserQuestionWaterfalls(waterfalls)
            }
 // Prompts typed while the transport is reconnecting are queued locally and
 // flushed on reconnect; the automatic history filler pauses/resumes with the
 // link phase as well.
        phaseCancellable = link.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
 // P0 detail-open fallback: a stream deferred while the link was
 // down must be opened the moment the link is ready. Doing it on
 // `phase` (not only `generation`) also covers silent dsh-m/2
 // resumes, which keep the generation on purpose.
                self.handleLinkPhaseChange(phase)
                if phase.isConnected {
 // 7 段埋点 connect：链路在本次详情时间线内才就绪时补记（同一
 // 时间轴，保证 connect ≤ firstByte）。
                    self.recordProjV1ConnectIfNeeded()
                    self.maybeFlushQueued()
                    self.resumeHistoryFillAfterReconnect()
                } else {
                    self.pauseHistoryFillForOffline()
                }
            }
 // 多 Mac（AC-09）：档案切换后清空旧 Mac 的指标，再在新连接上重读（DD-05）。
        headerProfileCancellable = link.$boundProfileId
            .receive(on: RunLoop.main)
            .sink { [weak self] profileId in
                self?.refreshHeaderMetricsOnProfileChange(profileId)
            }
    }

    func start() {
        guard let link else { return }
        observedGeneration = link.generation
 // task-2: (re)entering the detail re-arms the exact file-change fetch; a
 // 404/transient failure from a previous visit must not pin the fallback.
        lastFileChangeLinkConnected = link.phase.isConnected
        lastFileChangeNetworkGeneration = NetworkPathMonitor.shared.changeGeneration
        installFileChangeForegroundObserver()
        installHistoryFillForegroundObserver()
        resetFileChangesExactFetch(reason: "detail-open")
 // Restore the live half immediately: the Combine sink only re-fires on
 // changes, and a stop()/start() cycle clears the local cache.
        applyPendingUserQuestionWaterfalls(link.pendingUserQuestionWaterfalls(forSession: sessionId))
        detailOnScreen = true
 // 头部指标（AC-01～AC-05）：打开详情先用快照/缓存投影播种，落到屏幕后再补读一次。
        observedHeaderProfileId = link.boundProfileId
        lastHeaderLinkConnected = link.phase.isConnected
        seedHeaderSpeedFromJournal()
        refreshHeaderMetrics(reason: "detail-open")
 // task-2：打开详情 = 用户可见的恢复入口。链路正在退避等待
 // （.reconnecting /.disconnected）时立即重连，否则首窗与历史补齐要等下一次
 // 退避（0.5–10 s），用户看到的就是「进详情后很多秒进度条才开始加载」。
 // 只对等待中的链路生效：.connecting 不重启（会把正要成功的握手取消），
 // .connected 复用（P0-5 reuse-first）。判定见 DetailOpenReconnectPolicy。
        if DetailOpenReconnectPolicy.shouldReconnectNow(link.phase) {
            link.reconnectNow()
        }
        openStream()
        startHistoryFillIfPossible()
        checkHistoryFillWatchdog()
 // DD-05: 重新进入详情：旧 Host 兜底重读的判定重新开始。
        startModelRefollowIfNeeded()
    }

    func stop() {
        detailOnScreen = false
        stopModelRefollow()
        lastModelSelectionEventAt = nil
        resetUserInteractingState()
        restartTask?.cancel()
        rebuildTask?.cancel()
        subagentDebounceTask?.cancel()
        historyFillTask?.cancel()
        historyFillTask = nil
        cachedChunksTask?.cancel()
        cachedChunksTask = nil
        firstPaintCacheTask?.cancel()
        firstPaintCacheTask = nil
        cancelFillPagePrefetch()
        pendingHistoryBatch = false
 // P0: leaving the screen retires the deferred-open wait; a late phase flip
 // must not open a stream for a detail that is gone.
        clearDeferredStreamOpen()
        liveTextThrottleTask?.cancel()
        liveTextThrottleTask = nil
        stream?.cancel()
        stream = nil
 // Flush a pending debounced window write before leaving the screen.
        cacheSaveTask?.cancel()
        cacheSaveTask = nil
        saveWindowCacheNow()
        liveUserQuestionWaterfalls = []
        rebuildActiveUserQuestions()
 // task-2: no background retries for a detail that is gone; the next
 // start() resets the bookkeeping and re-fetches.
        cancelFileChangeFetchTasks()
        removeFileChangeForegroundObserver()
        removeHistoryFillForegroundObserver()
        stopHistoryFillProgress()
        historyFillWatchdogTask?.cancel()
        historyFillWatchdogTask = nil
        lastHistoryFillWatchdogAt = nil
 // 协议 v1：隐藏埋点元素只属于本次详情会话；离开即清空（gate 外本就是 nil）。
        projV1MetricsValue = nil
        projV1HistoryProgressValue = nil
        lazyFullFetchInFlight.removeAll()
        lazyFullFetched.removeAll()
        cancelHeaderMetricsTasks()
    }

    // MARK: - 头部指标（AC-01～AC-11，DD-01/DD-03/DD-05）

    /// 头部第二行尾段的速度（`42 tok/s`）；nil = 无数据整段不占位（AC-04）。
    @Published private(set) var headerSpeedText: String?
    /// 头部第二行尾段的充值钱包（`¥12.34`），按宿主顺序；空 = 隐藏余额（AC-08）。
    @Published private(set) var headerBalanceSegments: [String] = []
    /// 「速度 · 余额…」（不含 Mac 名与首个分隔符）；nil = 这一行只剩 Mac 名。
    var headerMetricsDetailText: String? {
        SessionHeaderMetrics.detailText(speedSegment: headerSpeedText, balanceSegments: headerBalanceSegments)
    }

    private var headerStatsRefreshTask: Task<Void, Never>?
    private var headerAccountRefreshTask: Task<Void, Never>?
    private var lastHeaderStatsRequestAt: Date?
    private var observedHeaderProfileId: UUID?
    private var lastHeaderLinkConnected = false
    private var headerProfileCancellable: AnyCancellable?

    /// 会改变 `sessionStats` 投影的事件（DD-03）：step 结算 / 回合结算 /
    /// 助手消息落地。只在这些边界落一次节流刷新，不做高频轮询。
    private static let headerStatsEventTypes: Set<String> = [
        "step/end", "turn/end", "assistant/message",
    ]

    /// 详情打开、回前台、重连、切 Mac 后的统一刷新入口（AC-05/AC-10）：
    /// 速度强制补读一次投影；余额重查账号（未登录/失败按 AC-08 隐藏）。
    func refreshHeaderMetrics(reason: String) {
        guard detailOnScreen else { return }
        dbg("header metrics refresh: " + reason)
        scheduleHeaderStatsRefresh(force: true)
        refreshHeaderAccountBalance()
    }

    /// 打开详情播种：follow 快照（或首屏缓存快照）已带 `sessionStats`。
    private func seedHeaderSpeedFromJournal() {
        headerSpeedText = SessionHeaderMetrics.speedSegment(fromSessionStats: journal.projection("sessionStats"))
    }

    private func noteHeaderStatsEvent(_ type: String) {
        guard Self.headerStatsEventTypes.contains(type) else { return }
        scheduleHeaderStatsRefresh(force: false)
    }

    /// ≥2 秒节流（DD-03）：立即落一次或排到窗口末尾；事件连续时只保留最后一次。
    private func scheduleHeaderStatsRefresh(force: Bool) {
        guard detailOnScreen, let link, link.phase.isConnected else { return }
        let now = Date()
        let elapsed = lastHeaderStatsRequestAt.map { now.timeIntervalSince($0) } ?? Double.greatestFiniteMagnitude
        let delay = force ? 0 : max(0, 2 - elapsed)
        headerStatsRefreshTask?.cancel()
        headerStatsRefreshTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self, self.detailOnScreen else { return }
            await self.fetchHeaderProjections()
        }
    }

    /// 一元 `session/projections`（`SessionProjectionsRequest = { sessionId }`）。
    /// 失败/断线保留最后一次已知值（AC-10），不清空。
    private func fetchHeaderProjections() async {
        guard let link, link.phase.isConnected else { return }
        let generation = link.generation
        let profileId = link.boundProfileId
        lastHeaderStatsRequestAt = Date()
        do {
            let value = try await link.unary(
                "session/projections",
                args: ["request": .object(["sessionId": .string(sessionId)])]
            )
            guard !Task.isCancelled, isCurrentHeaderContext(generation: generation, profileId: profileId) else { return }
            applyHeaderProjections(value)
        } catch {
            dbg("header session/projections failed: " + NetworkErrorInterpreter.message(for: error))
        }
    }

    /// 投影返回值：`{kind, asOfSeq, values}`（sequenced / migration-required 都有 values）。
    private func applyHeaderProjections(_ value: JSONValue?) {
        guard let object = value?.objectValue,
              let stats = object["values"]?["sessionStats"] else { return }
        headerSpeedText = SessionHeaderMetrics.speedSegment(fromSessionStats: stats)
    }

    /// 对当前 Mac 重查账号状态与充值钱包（DD-02）。
    private func refreshHeaderAccountBalance() {
        guard detailOnScreen, let link, link.phase.isConnected else { return }
        let generation = link.generation
        let profileId = link.boundProfileId
        headerAccountRefreshTask?.cancel()
        headerAccountRefreshTask = Task { [weak self] in
            await self?.fetchHeaderAccountBalance(generation: generation, profileId: profileId)
        }
    }

    private func fetchHeaderAccountBalance(generation: Int, profileId: UUID?) async {
        guard let link else { return }
        do {
            let state = try await link.unary("account/getState")
            guard !Task.isCancelled,
                  isCurrentHeaderContext(generation: generation, profileId: profileId) else { return }
            guard SessionHeaderMetrics.accountHasStoredCredential(state) else {
                // API Key / 未登录：整段隐藏，不显示 ¥0.00（AC-08）。
                headerBalanceSegments = []
                return
            }
            let client = SessionHeaderMetrics.accountClientMetadata(
                version: Self.clientBundleVersion,
                locale: L10n.effectiveLanguage.locale?.identifier ?? Locale.current.identifier,
                timeZone: .current
            )
            let balance = try await link.unary("account/getBalance", args: ["client": .object(client)])
            guard !Task.isCancelled,
                  isCurrentHeaderContext(generation: generation, profileId: profileId) else { return }
            headerBalanceSegments = SessionHeaderMetrics.balanceSegments(fromBalance: balance)
        } catch {
            // 在线查询失败 → 隐藏（AC-08）；链路已断则保留最后一次已知值（AC-10）。
            guard !Task.isCancelled,
                  link.phase.isConnected,
                  isCurrentHeaderContext(generation: generation, profileId: profileId) else { return }
            dbg("header account balance failed: " + NetworkErrorInterpreter.message(for: error))
            headerBalanceSegments = []
        }
    }

    /// 慢响应写回前的上下文校验：重连 / 切 Mac 后的旧结果必须丢弃（DD-05）。
    private func isCurrentHeaderContext(generation: Int, profileId: UUID?) -> Bool {
        guard let link else { return false }
        return link.generation == generation && link.boundProfileId == profileId
    }

    private func refreshHeaderMetricsOnProfileChange(_ profileId: UUID?) {
        guard profileId != observedHeaderProfileId else { return }
        observedHeaderProfileId = profileId
        headerSpeedText = nil
        headerBalanceSegments = []
        lastHeaderStatsRequestAt = nil
        guard profileId != nil, let link, link.phase.isConnected else { return }
        refreshHeaderMetrics(reason: "mac-switch")
    }

    private func cancelHeaderMetricsTasks() {
        headerStatsRefreshTask?.cancel()
        headerStatsRefreshTask = nil
        headerAccountRefreshTask?.cancel()
        headerAccountRefreshTask = nil
        lastHeaderStatsRequestAt = nil
    }

    /// `AccountClientMetadata.version`：客户端构建版本（宿主只透传成请求头）。
    private static var clientBundleVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let version, !version.isEmpty else { return "0" }
        return version
    }

 /// Called when the link generation changed (reconnect): rebuild from snapshot.
    func handleGenerationChange(_ generation: Int) {
        guard generation != observedGeneration else { return }
        observedGeneration = generation
        if generation > 0 {
            reopenStream()
 // DD-05：连接重建后重新评估「旧 Host 模型跟随兜底」（断线期间可能错过
 // `model/selection` 事件）。
            lastModelSelectionEventAt = nil
            startModelRefollowIfNeeded()
 // AC-10：重连后补读余额；速度由新 follow 快照的 projections 覆盖。
            refreshHeaderAccountBalance()
        }
        maybeFlushQueued()
        resetFileChangesExactFetch(reason: "generation-change")
        checkHistoryFillWatchdog()
    }

    private func reopenStream() {
        restartTask?.cancel()
        historyFillTask?.cancel()
        historyFillTask = nil
 // Allow the filler to restart for the new window: the in-flight page keyed
 // on the old front is cancelled, and the next snapshot/front will re-arm it.
        historyFillState = .idle
 // A reopen is itself a recovery attempt: keep the watchdog from beating the
 // snapshot restart, but still self-heal if that snapshot never arrives.
        lastHistoryFillWatchdogAt = Date()
        cancelFillPagePrefetch()
        pendingHistoryBatch = false
 // An explicit reopen supersedes any pending deferred open; `openStream()`
 // re-arms the wait when the link is still down.
        clearDeferredStreamOpen()
        stream?.cancel()
        stream = nil
        openStream()
        checkHistoryFillWatchdog()
    }

    func retry() {
        streamErrorText = nil
        reopenStream()
    }

 /// M4 §4: a background (silent) push asked for fresh data while this detail is
 /// open. Reopens session/follow so the snapshot replaces the cached rows.
    func refreshFromSilentPush() {
        guard let link, link.phase.isConnected else { return }
        reopenStream()
 // 账号余额可能在后台变化；速度由新快照覆盖。
        refreshHeaderAccountBalance()
    }

    private func openStream() {
        guard let link else { return }
        guard link.phase.isConnected else {
            dbg("openStream deferred: phase=" + String(describing: link.phase) + " busy=" + String(link.phase.isBusy) + " sections=" + String(rows.count))
 // P0: never drop the open silently — arm a phase-driven retry plus a
 // bounded deadline (see DeferredStreamOpenPolicy).
            armDeferredStreamOpen()
            isLoading = rows.isEmpty
            streamErrorText = link.phase.isBusy ? nil : L10n.t("连接未就绪")
            return
        }
        let messages = firstWindowMessages
        isLoading = rows.isEmpty
        do {
            let turnWindow = SessionWindowPolicy.firstWindowTurnWindow(messages: messages)
            let args: [String: JSONValue] = [
                "request": .object([
                    "address": address.jsonValue,
                    "assistantStream": .bool(true),
                    "maxMessages": .int(Int64(messages)),
                    "turnWindow": turnWindow.jsonValue,
                ]),
            ]
            dbg("session/follow send: messages=" + String(messages) + " sections=" + String(rows.count) + " cache=" + String(didRestoreFirstPaintCache) + " hasLive=" + String(hasLiveSnapshot))
            followOpenedCount += 1
            refreshFollowProbe()
            stream = try link.openStream(
                endpoint: "session/follow",
                args: args,
                onItem: { [weak self] value in
                    self?.handleItem(value)
                },
                onEnd: { [weak self] in
                    self?.dbg("session/follow ended by host")
                self?.followEndedCount += 1
                self?.refreshFollowProbe()
                    self?.streamErrorText = L10n.t("会话流已结束")
                },
                onError: { [weak self] error in
                    self?.dbg("session/follow error: " + error.code + " " + error.message)
                    self?.followErrorCode = error.code
                    self?.refreshFollowProbe()
                    self?.streamErrorText = error.message.isEmpty ? error.code : error.message
                    self?.isLoading = false
                },
                onClose: { [weak self] _, _ in
 // Transport lost: LinkService reconnects and bumps generation,
 // the view calls handleGenerationChange then.
 // DEF-001：句柄必须一起失效。旧实现只把 loading 置 false，`stream` 仍是一个
 // 已死的句柄；P1 silent resume 不递增 generation，既不会走 reopenStream，
 // `hasOpenStream` 又把补开挡住 → 会话流永远不重建，历史与进度条不加载。
                    self?.stream = nil
                    self?.isLoading = false
                }
            )
 // P0: the open succeeded; retire any pending deferred-open wait.
            clearDeferredStreamOpen()
        } catch {
 // DEF-010: a silent resume keeps `phase == .connected` for ~1s while no
 // transport is usable, and re-publishes `.connected` once the resume
 // completes. That transient state must not surface as a hard error (the
 // notification-tap entry lands exactly here): wait for the phase like a
 // cold open does, bounded by the same deferred-open deadline.
            if link.phase.isConnected, let linkError = error as? LinkError, case .notConnected = linkError {
                armDeferredStreamOpen()
                isLoading = rows.isEmpty
                streamErrorText = nil
                return
            }
            clearDeferredStreamOpen()
            streamErrorText = NetworkErrorInterpreter.message(for: error)
            isLoading = false
        }
    }

 // MARK: - P0: deferred stream open (detail spinner)

 /// Phase observer shared by the Combine sink (`attach`) and the view's
 /// `.onChange(of: app.link.phase)` fallback. Idempotent by construction:
 /// opening a second stream would replace the live handle and drop frames.
    func handleLinkPhaseChange(_ phase: LinkService.Phase) {
 // task-2: a reconnect (phase flips back to connected) re-arms the exact
 // file-change fetch; the fallback must not survive a transport recovery.
        if phase.isConnected, !lastFileChangeLinkConnected {
            resetFileChangesExactFetch(reason: "reconnect")
        }
        lastFileChangeLinkConnected = phase.isConnected
        switch DeferredStreamOpenPolicy.action(
            phaseIsConnected: phase.isConnected,
            wantsStream: detailOnScreen,
            hasOpenStream: stream != nil,
            deadlineElapsed: false
        ) {
        case .open:
            dbg("deferred open resumed: phase=" + String(describing: phase) + " sections=" + String(rows.count))
            openStream()
        case .idle, .wait, .fail:
            break
        }
        if phase.isConnected {
 // Self-heal entry: a reconnect must also revive a fill stuck in
 // failed/loading-with-no-task, not only the pausedOffline case.
            checkHistoryFillWatchdog()
 // DD-05: 链路恢复后重新评估旧 Host 的模型跟随兜底。
            startModelRefollowIfNeeded()
 // DEF-002：通知进详情时首帧目录加载可能早于链路恢复，恢复后补一次。
            retryModelCatalogIfNeeded(reason: "link-connected")
 // AC-10：断线期间保留最后值；恢复瞬间补读速度与余额（silent resume 不重发快照）。
            if !lastHeaderLinkConnected {
                refreshHeaderMetrics(reason: "link-connected")
            }
            lastHeaderLinkConnected = true
        } else {
 // DD-05: 断开时停止兜底重读（重连后由上面的分支或 generation 变化重启）。
            stopModelRefollow()
 // AC-10：断线期间速度与余额保留最后一次已知值，不在这里清空。
            lastHeaderLinkConnected = false
        }
    }

    private func armDeferredStreamOpen() {
        streamOpenDeferred = true
        guard deferredStreamOpenDeadlineTask == nil else { return }
        deferredStreamOpenDeadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.deferredStreamOpenTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.handleDeferredOpenDeadline()
        }
    }

 /// Deadline for the deferred open: a link that came up meanwhile still opens
 /// (and retires the wait); one that did not surfaces a retryable error so the
 /// detail never sits on an unbounded spinner.
    private func handleDeferredOpenDeadline() {
 // This task is the one currently armed: clear the handle so a re-armed
 // wait (link came up but the open attempt itself failed transiently) can
 // schedule a fresh deadline instead of believing one is still pending.
        deferredStreamOpenDeadlineTask = nil
        if let link, link.phase.isConnected {
            handleLinkPhaseChange(link.phase)
            return
        }
        guard DeferredStreamOpenPolicy.action(
            phaseIsConnected: false,
            wantsStream: detailOnScreen,
            hasOpenStream: stream != nil,
            deadlineElapsed: true
        ) == .fail else { return }
        clearDeferredStreamOpen()
        isLoading = false
        streamErrorText = L10n.f("连接未就绪（已等待 %lld 秒）", Int(Self.deferredStreamOpenTimeout))
        dbg("deferred open timed out; surfacing retry entry")
    }

    private func clearDeferredStreamOpen() {
        streamOpenDeferred = false
        deferredStreamOpenDeadlineTask?.cancel()
        deferredStreamOpenDeadlineTask = nil
    }

 // MARK: - Automatic full-history filler (no UI)

 /// Test seam (unit tests have no socket): replaces the session/page unary.
    var historyPageLoader: (([String: JSONValue]) async throws -> JSONValue)?
 /// Test seam（无 socket）：lazy-fetch 的窄页 `session/page` 取数（契约 §7）。
 /// nil = 生产路径 `link.unary`。
    var eventFullPageLoader: (([String: JSONValue]) async throws -> JSONValue)?

 /// session/page wire request (same key names the old manual pager used).
    nonisolated static func historyPageRequestArgs(
        address: SessionFollowAddress,
        throughSeq: Int,
        beforeSeq: Int,
        maxMessages: Int
    ) -> [String: JSONValue] {
        [
            "request": .object([
                "address": address.jsonValue,
                "throughSeq": .int(Int64(throughSeq)),
                "beforeSeq": .int(Int64(beforeSeq)),
                "maxMessages": .int(Int64(maxMessages)),
            ]),
        ]
    }

 /// L3c：从页 N 的原始 JSONValue 里读「下页前沿」——
 /// 页 N 到手即发页 N+1 预取的 beforeSeq。纯函数（单测覆盖）。
 ///
 /// 与 `SessionJournal.prepend` 的合并语义严格一致：journal 只收
 /// `type=="event"` 且带 event 的记录、窗口前沿取最小事件 seq，所以这里
 /// 扫到第一条能产出事件的记录就停（非 event 记录/缺 event 的记录跳过，
 /// 与 prepend 的 compactMap 同口径）。
 ///
 /// 返回 nil（不发多余请求）的三种情况：
 /// - `hasMore!= true`：Host 说没有更早历史（最后一页）；
 /// - 页里没有可产出事件的记录（空页/形状不明）：循环按原退避语义处理；
 /// - 前沿已到 seq 0：再往前没有事件（journal 侧 markReachedOldestIfNeeded
 /// 同样会把 hasMoreOlder 钉死为 false）。
    nonisolated static func nextFillPageCursor(_ value: JSONValue) -> Int? {
        guard let object = value.objectValue,
              object["hasMore"]?.boolValue == true,
              let records = object["records"]?.arrayValue else { return nil }
        for record in records {
            guard let recordObject = record.objectValue,
                  recordObject["type"]?.stringValue == "event",
                  let event = recordObject["event"], event != .null,
                  let eventObject = event.objectValue,
                  let seq = eventObject["seq"]?.intValue else { continue }
            guard seq > 0 else { return nil }
            return Int(seq)
        }
        return nil
    }

    private var historyPageMessages: Int {
        #if DEBUG
 // 自动化真机取证：允许把页调小，让补齐插入分成更多批次（只影响测试节奏）。
        if let raw = ProcessInfo.processInfo.environment["DSHM_FILL_PAGE_MESSAGES"],
           let value = Int(raw), value > 0 {
            return value
        }
        #endif
        return SessionWindowPolicy.historyPageMessages(isRelay: NetworkPathMonitor.shared.prefersRelay)
    }

 /// Starts the automatic fill when the prerequisites are met. Safe to call from
 /// every trigger (start / cache restore / snapshot / reconnect): idempotent.
    func startHistoryFillIfPossible() {
 // DEF-010: loaded history was discarded after this fill completed (a
 // non-adjacent snapshot or a hole repair). `.completed` then describes a
 // window that no longer exists: void it and pull the dropped history again.
 // The progress tracker restarts with the new window as well.
        if historyFillState == .completed, historyFillCompletedUnloadCount != journal.olderHistoryUnloadCount {
            historyFillState = .idle
            fillProgressTracker.reset()
        }
        guard detailOnScreen, historyFillTask == nil else { return }
        guard historyFillState != .completed, historyFillState != .failed else { return }
        guard journal.cursor >= 0, journal.oldestSeq != nil, !journal.events.isEmpty else { return }
        if !journal.hasMoreOlder {
            markHistoryFillCompleted()
            return
        }
        guard historyPageLoader != nil || (link?.phase.isConnected ?? false) else {
            pauseHistoryFillForOffline()
            return
        }
        if historyFillStartedAt == nil { historyFillStartedAt = Date() }
        historyFillState = .loading
 // 协议 v1：本次补齐开始即初始化 7 段埋点（mode 等首帧到达后再刷新）。
 // `beginProjV1MetricsTimelineIfNeeded` 同时把 connect 段定初值：进入动作
 // 时链路已就绪 → 0；否则等 phase 变 connected 时补记。
        beginProjV1MetricsTimelineIfNeeded()
        refreshProjV1Metrics()
        syncFillDiagnostics()
        historyFillTask = Task { [weak self] in
            await self?.runHistoryFillLoop()
        }
    }

    private enum HistoryPageOutcome {
        case progress
        case terminal
        case retryStalePage
 /// Host answered an empty page while it still claims older history: retry
 /// with 1/2/4s backoff (bounded) before treating the fill as complete.
        case retryEmptyPage
 /// Transport/link failure: retry with capped backoff instead of failing the
 /// whole fill (the requirement is unconditional full history).
        case retryTransient
        case failed
        case cancelled
    }

 /// Pulls pages backwards until the session's first event is loaded. Silent: no
 /// spinner, no error banner; offline pauses and reconnects resume automatically.
    private func runHistoryFillLoop() async {
        defer {
            historyFillTask = nil
 // 真机：任务结束后若仍处于停滞态（failed / idle 被 reopen
 // 重置 / loading 但无 task），这里排一次冷却后的 watchdog 重试；不在
 // defer 内联重启，避免失败路径热循环。
            armHistoryFillWatchdogIfStalled()
        }
        var retriedStalePage = false
        while !Task.isCancelled {
            guard detailOnScreen else { return }
            guard journal.hasMoreOlder else {
                markHistoryFillCompleted()
                return
            }
            guard journal.cursor >= 0, let oldest = journal.oldestSeq else {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            guard historyPageLoader != nil || (link?.phase.isConnected ?? false) else {
                pauseHistoryFillForOffline()
                return
            }
            let outcome = await fetchHistoryPage(beforeSeq: oldest)
            switch outcome {
            case .progress:
                retriedStalePage = false
                fillProgressTracker.notePageLoaded()
                historyFillFailures = 0
                historyFillTransientRetries = 0
                historyFillEmptyPages = 0
                historyFillLastProgressAt = Date()
 // v0.2.6 滚动修复：逐批发布（不再延迟）。视口稳定性由视图侧的
 // scrollPosition(id:anchor:) 锚定保证，插入本身不改变可见内容。
                rebuildNowForHistoryBatch()
                syncFillDiagnostics()
 // 冻结修复（用户真机）：补齐批次之间让出主线程一拍。
 // 页与页之间本来没有任何间隔，解码/重建/发布挤成一条连续的主线程
 // 占空比 → pan 帧与 header 返回按钮的触摸投递被饿死，表现为「进度
 // 条走完之前整页卡住」。yield 保证 queued 的触摸事件与 SwiftUI 提交
 // 在批与批之间拿到执行机会（不引入人为延时，不改变补齐总量）。
                await Task.yield()
 // 卡顿修复：补齐期间不再逐批写窗口缓存。
 // 单次写盘要编码 ~4MB JSON（实测每批 ~59ms），即便挪到后台也会和滑动抢 CPU；
 // 最终状态由 markHistoryFillCompleted() 统一写，中途被杀最多重拉一次历史。
 // DEBUG 取证：拉长页间隔，让自动化场景跨越多个插入批次（生产 0）。
                if Self.jitterFillPaceSeconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(Self.jitterFillPaceSeconds * 1_000_000_000))
                }
            case .terminal:
                markHistoryFillCompleted()
                return
            case .retryEmptyPage:
 // Host 瞬时回空页不应把补齐钉死在 completed：按 1/2/4s 退避重试，
 // 连续空页有上限（3 次）后仍空才认为到底。
                historyFillEmptyPages += 1
                if historyFillEmptyPages > Self.historyFillEmptyPageRetryLimit {
                    markHistoryFillCompleted()
                    return
                }
                await sleepEmptyPageBackoff()
            case .retryStalePage:
                if retriedStalePage {
                    historyFillFailures += 1
                    await sleepToBackoffIfNeeded()
                } else {
                    retriedStalePage = true
                }
            case .retryTransient:
 // Offline: park the fill and let the reconnect path resume it.
                guard historyPageLoader != nil || (link?.phase.isConnected ?? false) else {
                    pauseHistoryFillForOffline()
                    return
                }
                historyFillTransientRetries += 1
                if historyFillTransientRetries > Self.historyFillTransientRetryLimit {
 // 真机：旧的.failed 终态无人重试，补齐永久停住。
 // 预算耗尽后退回 idle，交给 watchdog 冷却后开新周期。
                    historyFillState = .idle
                    syncFillDiagnostics()
                    return
                }
                await sleepTransientBackoff()
            case .failed:
                historyFillFailures += 1
                if historyFillFailures > 5 {
                    historyFillState = .failed
                    syncFillDiagnostics()
                    return
                }
                await sleepToBackoffIfNeeded()
            case .cancelled:
                return
            }
        }
    }

    private func sleepToBackoffIfNeeded() async {
        let exponent = max(0, min(historyFillFailures - 1, 3))
        await sleepHistoryFill(seconds: pow(2.0, Double(exponent)))
    }

 /// Backoff for transient transport failures: 1s, 2s, then 4s cap (never 8s):
 /// a 5G/relay hiccup should recover quickly instead of freezing the fill for
 /// long stretches; the retry budget bounds the total.
    private func sleepTransientBackoff() async {
        let exponent = max(0, min(historyFillTransientRetries - 1, 2))
        await sleepHistoryFill(seconds: min(pow(2.0, Double(exponent)), 4.0))
    }

 /// 1s → 2s → 4s for empty `session/page` replies (bounded by
 /// `historyFillEmptyPageRetryLimit`).
    private func sleepEmptyPageBackoff() async {
        let exponent = max(0, min(historyFillEmptyPages - 1, 2))
        await sleepHistoryFill(seconds: min(pow(2.0, Double(exponent)), 4.0))
    }

 /// All filler backoff sleeps go through here so unit tests can collapse them
 /// (`historyFillBackoffScale == 0`) and drive multi-round sequences instantly.
    private func sleepHistoryFill(seconds: Double) async {
        let scaled = max(0, seconds * historyFillBackoffScale)
        guard scaled > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(scaled * 1_000_000_000))
    }

 // MARK: - 历史页解码

 /// 直接由页面 JSONValue 构造 `SessionPage`（跳过 JSONValue → JSON 编码 →
 /// JSONDecoder 的第二次全量解析/序列化）。
 ///
 /// 用户报障「进度条加载速度太慢」。真实长会话（4053 事件 / ~12 MB journal）在
 /// LAN 上单页可含 1400+ 事件、3.5–4.9 MB JSON；relay 上约 500 事件/页、1.4 MB。
 /// 旧路径 `decodeOffMain` 先 `JSONEncoder` 把整棵 JSONValue 树重新序列化，再
 /// `JSONDecoder` 解成 `SessionPage`——每页固定多一次全量 encode + parse，是补齐
 /// 串行链上一段纯开销（不改变任何数据/协议）。
 ///
 /// 容错口径与旧的 Decodable 解码一致：`records` / `hasMore` / 每条 `event` 的
 /// `type`+`seq` 缺失都视为整页解码失败（保持「坏页不 merge」的旧语义）；
 /// 其余字段沿用 SessionEvent 的宽容解码（不认识就置 nil，绝不因一个字段丢整页）。
    nonisolated static func sessionPage(from value: JSONValue) -> SessionPage? {
        guard let object = value.objectValue,
              let hasMore = object["hasMore"]?.boolValue,
              let rawRecords = object["records"]?.arrayValue else {
            return nil
        }
        var records: [SnapshotRecord] = []
        records.reserveCapacity(rawRecords.count)
        for raw in rawRecords {
            guard let recordObject = raw.objectValue,
                  let type = recordObject["type"]?.stringValue else {
                return nil
            }
            var event: SessionEvent?
            if let rawEvent = recordObject["event"], rawEvent != .null {
                guard let eventObject = rawEvent.objectValue,
                      let eventType = eventObject["type"]?.stringValue,
                      let eventSeq = eventObject["seq"]?.intValue else {
                    return nil
                }
                event = SessionEvent(
                    type: eventType,
                    seq: Int(eventSeq),
                    time: eventObject["time"]?.intValue,
                    data: eventObject["data"],
                    surfaceOp: eventObject["surfaceOp"],
                    sourceEventSeqs: eventObject["sourceEventSeqs"]?.arrayValue?
                        .compactMap { $0.intValue.map(Int.init) }
                )
            }
            records.append(SnapshotRecord(
                type: type,
                event: event,
                seq: recordObject["seq"]?.intValue.map(Int.init)
            ))
        }
        return SessionPage(records: records, hasMore: hasMore)
    }

 /// 在后台队列执行上面的直接构造（大页构造仍需数组/字符串分配，放主线程会拖住
 /// 补齐批次间让出的那一拍）。DEBUG 下沿用 `pageDecodeBG` 探针名，便于和旧路径
 /// 的 double-conversion 耗时直接对比。
    private nonisolated static func historyPageOffMain(_ value: JSONValue) async -> SessionPage? {
        #if DEBUG
        let started = CACurrentMediaTime()
        #endif
        let page: SessionPage? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.sessionPage(from: value))
            }
        }
        #if DEBUG
        PerfProbe.shared.record("pageDecodeBG", ms: (CACurrentMediaTime() - started) * 1000)
        #endif
        return page
    }

 /// 历史页取数分派：投影协商成功 → `0x02` 分帧流式路径；否则既有 JSON 页路径。
 ///
 /// 契约 §6 兼容矩阵：legacy 通道 / 旧插件 / 插件 feature off / 客户端开关关闭
 /// 全部落回 JSON（字节级等价旧行为）。
    private func fetchHistoryPage(beforeSeq: Int) async -> HistoryPageOutcome {
        if projectedHistoryFillEnabled {
            return await fetchProjectedHistoryPage(beforeSeq: beforeSeq)
        }
        return await fetchHistoryPageJSON(beforeSeq: beforeSeq)
    }

    private func fetchHistoryPageJSON(beforeSeq: Int) async -> HistoryPageOutcome {
        #if DEBUG
        let pageMainThreadStart = CACurrentMediaTime()
        #endif
        ScrollHitchProbe.mark("pageFetchBegin", ["beforeSeq": beforeSeq])
        let args = Self.historyPageRequestArgs(
            address: address,
            throughSeq: journal.cursor,
            beforeSeq: beforeSeq,
            maxMessages: historyPageMessages
        )
        let value: JSONValue
        if let prefetched = await takePrefetchedHistoryPage(beforeSeq: beforeSeq) {
 // task-2：缓存恢复期间并行预取的第一页已到，跳过第二次网络请求。
 // task-3（L3c）：take 现在也会等待「在途且 beforeSeq 匹配」的
 // 下页预取（循环处理完页 N 时，页 N+1 的请求通常还在路上）——不重复发请求。
            if Task.isCancelled { return .cancelled }
            value = prefetched
        } else {
            #if DEBUG
            let fetchStart = CACurrentMediaTime()
            #endif
            do {
                if let historyPageLoader {
                    markPageRequestIssued(beforeSeq: beforeSeq, source: "loop")
                    value = try await historyPageLoader(args)
                } else if let link {
                    markPageRequestIssued(beforeSeq: beforeSeq, source: "loop")
                    value = try await link.unary("session/page", args: args)
                } else {
                    return .failed
                }
            } catch {
                if Task.isCancelled { return .cancelled }
                dbg("history page fetch failed: " + NetworkErrorInterpreter.message(for: error))
 // Real link failures are transient (5G/relay hiccups); retrying with a
 // bounded budget is what makes "unconditional full history" hold. The
 // test-only loader keeps the old semantics (count as terminal failure)
 // so the filler unit tests can still drive the failure path deterministically.
                return historyPageLoader == nil ? .retryTransient : .failed
            }
            if Task.isCancelled { return .cancelled }
            #if DEBUG
            PerfProbe.shared.record("pageNetwork", ms: (CACurrentMediaTime() - fetchStart) * 1000)
            #endif
        }
 // L3c：页 N 的原始 JSONValue 到手，解码/合入还没开始。
 // 立即算出下页前沿并发起页 N+1 预取——下一页的网络往返与当前页的
 // 解码/合入/重建并行（流水深度 1）。hasMore=false、空页、形状不明或已到
 // seq 0 时不发（nextFillPageCursor 返回 nil）；预取失败＝槽内 nil，循环照
 // 原语义重取，退避/预算/watchdog 全部不变。
        historyLoadTimeline.markPageArrive()
        ScrollHitchProbe.mark("fillPageArrive", ["beforeSeq": beforeSeq])
        #if DEBUG
        historyFillPageArrivedAtForTesting.append(CACurrentMediaTime())
        #endif
        if let nextBeforeSeq = Self.nextFillPageCursor(value) {
            historyLoadTimeline.markNextPageRequest()
            ScrollHitchProbe.mark("fillNextPageRequest", ["beforeSeq": nextBeforeSeq])
            startFillPagePrefetch(beforeSeq: nextBeforeSeq)
        }
 // task-2：直接由 JSONValue 构造页面，跳过
 // JSONEncoder(JSONValue)+JSONDecoder 的双重转换（多 MB 页的整页二次
 // 序列化/解析是补齐串行链上的纯开销）。坏页语义不变：形状不符整页失败。
        guard let page = await Self.historyPageOffMain(value) else {
            dbg("history page decode failed: unexpected payload shape")
            return .failed
        }
        let encodedBytes: Int? = (Self.e2eFillDiagnosticsEnabled || Self.e2eFillDiagnosticsTestOverride)
            ? CacheIO.encode(value)?.count
            : nil
        #if DEBUG
        return applyDecodedHistoryPage(page, pageMainThreadStart: pageMainThreadStart, encodedBytes: encodedBytes)
        #else
        return applyDecodedHistoryPage(page, pageMainThreadStart: 0, encodedBytes: encodedBytes)
        #endif
    }

 /// 合并一页已解码的历史页（JSON 路径与「插件整页回退」共用；语义与旧实现一致）。
    private func applyDecodedHistoryPage(
        _ page: SessionPage,
        pageMainThreadStart: CFTimeInterval,
        encodedBytes: Int?
    ) -> HistoryPageOutcome {
        ScrollHitchProbe.mark("pageDecoded", ["records": page.records.count])
 // 真机：Host 偶发回空页（瞬时）时，旧代码直接 terminal →
 // completed，补齐永久停在 hasMoreOlder=1。空页绝不能进 journal.prepend
 // （它会把空页当「到底」并把 hasMoreOlder 置 false），交给退避重试；
 // 连续空页有上限，仍空才 completed。
        if page.records.isEmpty, journal.hasMoreOlder {
            dbg("history page empty while hasMoreOlder; retrying")
            return .retryEmptyPage
        }
        let oldestBefore = journal.oldestSeq
        #if DEBUG
        let prependStart = CACurrentMediaTime()
        let update = journal.prepend(page: page)
        PerfProbe.shared.record("pagePrepend", ms: (CACurrentMediaTime() - prependStart) * 1000)
        let applyStart2 = CACurrentMediaTime()
        applyJournalUpdate(update)
        PerfProbe.shared.record("pageApplyJournal", ms: (CACurrentMediaTime() - applyStart2) * 1000)
        #else
        let update = journal.prepend(page: page)
        applyJournalUpdate(update)
        #endif
        let oldestAfter = journal.oldestSeq
        #if DEBUG
        PerfProbe.shared.record(
            "historyBatchMain",
            ms: (CACurrentMediaTime() - pageMainThreadStart) * 1000,
            ["records": page.records.count, "pages": historyFillPages]
        )
        #endif
        ScrollHitchProbe.mark("pageApplied", [
            "records": page.records.count,
            "oldest": oldestAfter ?? -1,
            "pages": historyFillPages,
        ])
        let merged: Bool = {
            guard let before = oldestBefore, let after = oldestAfter else { return false }
            return after < before
        }()
 // Count the page even when it is also the terminal one (a short session
 // that fits in one page used to report pages=0).
        if merged {
            historyFillPages += 1
            #if DEBUG
            historyFillPageMergedAtForTesting.append(CACurrentMediaTime())
            #endif
            if let encodedBytes {
                historyFillBytes += encodedBytes
            }
        }
        if page.records.isEmpty || !journal.hasMoreOlder {
            return .terminal
        }
        guard merged else { return .retryStalePage }
        dbg("history page merged: pages=" + String(historyFillPages)
            + " oldest=" + String(journal.oldestSeq ?? -1)
            + " rows=" + String(rows.count))
        return .progress
    }

 // MARK: - 协议 v1：投影分帧历史页（契约 §4/§5）

 /// 投影分帧历史页：帧序 = seq **降序**（帧 0 是页面 seq 最高的一段，与已加载
 /// 窗口前沿相邻；末帧是页面最老的一段）。
 ///
 /// 渐进语义（契约修订 v1.1 第 1/2 条）：
 /// - 每帧到达即 `journal.prepend(events:hasMoreOlder:)` 并排一次派生重建
 /// （复用既有 `.olderPrepended` 防抖批次；**首帧立即重建** = firstPixel）；
 /// - `hasMoreOlder = 非末帧? true: header.hasMore`：只有 `f == frames-1`
 /// 那一帧允许提交页面 hasMore；帧未收齐前绝不置 hasReachedOldest /
 /// markHistoryFillCompleted；
 /// - 未收齐就断线/超时 = 失败（不得把半页当成功），已前插的帧保留为有效
 /// 历史，返回 `.retryTransient` 由补齐循环按新的 beforeSeq 续传（重复由
 /// journal 去重）；
 /// - 降序中间态允许「tool/result 先于 tool/call」的临时孤儿行：页末的
 /// rebuild 走 renderState.prepend/resolveOrphanResults 自愈（契约 v1.1 第 3 条）。
    private func fetchProjectedHistoryPage(beforeSeq: Int) async -> HistoryPageOutcome {
        guard let link else { return .failed }
        let args = Self.historyPageRequestArgs(
            address: address,
            throughSeq: journal.cursor,
            beforeSeq: beforeSeq,
            maxMessages: historyPageMessages
        )
        markPageRequestIssued(beforeSeq: beforeSeq, source: "loop")
        #if DEBUG
        let pageMainThreadStart = CACurrentMediaTime()
        #endif
        ScrollHitchProbe.mark("pageFetchBegin", ["beforeSeq": beforeSeq, "proj": 1])
        let stream: P1ProjectedStream
        do {
            guard let created = try link.projectedSessionPageStream(args: args, timeout: 10) else {
 // 协商态在请求发出前失效（断线回退）：本页回落旧 JSON 路径。
                return await fetchHistoryPageJSON(beforeSeq: beforeSeq)
            }
            stream = created
        } catch {
            dbg("projected history page request failed: " + NetworkErrorInterpreter.message(for: error))
            return .retryTransient
        }
        var mergedRecords = 0
        var framesSeen = 0
        var firstFrameArrived = false
        var totalFrames: Int?
        var pageHasMore: Bool?
        var pageMinSeq: Int?
        var fallbackValue: JSONValue?
        var sawFirstPixel = false
        do {
            for try await event in stream.events {
                if Task.isCancelled {
                    stream.cancel()
                    return .cancelled
                }
                switch event {
                case .frame(let header, let rows):
                    if !firstFrameArrived {
                        firstFrameArrived = true
                        totalFrames = header.frames
                        pageHasMore = header.hasMore
                        recordProjectedFirstFrame()
                        historyLoadTimeline.markPageArrive()
                        ScrollHitchProbe.mark("fillPageArrive", ["beforeSeq": beforeSeq, "proj": 1])
                        #if DEBUG
                        historyFillPageArrivedAtForTesting.append(CACurrentMediaTime())
                        #endif
                    }
                    framesSeen += 1
                    projV1FrameCount += 1
                    do {
                        let events = try ProjV1RowMapping.events(from: rows)
                        let isLast = header.isLastFrame(totalFrames: totalFrames)
 // 契约修订 v1.1：只有末帧允许提交页面 hasMore；末帧自带
 // hasMore 时优先用它（首帧值作为兜底/对账在 transport 做过）。
                        let pageHasMoreOlder = isLast ? (header.hasMore ?? pageHasMore ?? true) : true
                        let update = journal.prepend(events: events, hasMoreOlder: pageHasMoreOlder)
                        var inserted = 0
                        if case .olderPrepended(let seqs) = update {
                            inserted = seqs.count
                        }
                        applyJournalUpdate(update)
                        if inserted > 0 {
                            mergedRecords += inserted
                            pageMinSeq = journal.oldestSeq
                            if !sawFirstPixel {
                                sawFirstPixel = true
 // 首帧即可渲染：取消防抖、立即重建（每页首帧都立即重建，
 // 保持契约「降序帧逐帧前插、首帧即可渲染」的渐进可见性）。
                                rebuildNowForHistoryBatch()
                                if projV1FirstPixelMs == nil {
 // AC-02 口径 = 整次补齐**首个**成功合入帧 + 重建时刻。
 // 旧实现只挡 page-local 的 sawFirstPixel，导致第二页的首插入
 // 覆盖第一页的值（真机实测变成 ~4.2s 的末页时刻，与设计
 // 「首帧到达即 prepend 并触发重建」不符）。仅此处首次记录。
                                    ensureProjV1MetricsStarted()
                                    projV1FirstPixelMs = projectedElapsedMs()
                                }
                            }
                            syncFillDiagnostics()
                            refreshProjV1Metrics()
 // 让出主线程一拍：每帧都插行/重建时触摸投递不被饿死
 // 。
                            await Task.yield()
                        }
                    } catch {
                        dbg("projected history frame rejected: " + String(describing: error))
                        stream.cancel()
                        return .failed
                    }
                case .textResult(let result):
 // 插件整页回退旧 JSON（契约 §6）：本页按旧路径解码合入。
                    fallbackValue = try? P1UnaryMapping.jsonValue(from: result)
                case .completed(let frames, let records, let hasMore):
                    totalFrames = frames
                    pageHasMore = hasMore
                    _ = records
                }
            }
        } catch let failure as P1Failure {
            dbg("projected history page interrupted: " + failure.userMessage)
            if Task.isCancelled { return .cancelled }
 // 未收齐的页按失败处理（不得当成功）；已前插帧保留，续传去重。
 // 契约 §9：帧间超时（DD-11 `min(10s, unary 超时)`）与「未收齐即重取」
 // 都是必须可观测的失败诊断计数。
            noteProjectedPageFailure(failure)
            return .retryTransient
        } catch {
            dbg("projected history page failed: " + NetworkErrorInterpreter.message(for: error))
 // 解码/未知错误导致页未收齐 → 同样计入半页重取。
            noteProjectedPageInterrupted()
            return .retryTransient
        }
 // MARK: 流正常结束（收齐全部帧或 header-only 空页）
        if let fallbackValue {
            projV1FallbackPages += 1
            refreshProjV1Metrics()
            guard let page = await Self.historyPageOffMain(fallbackValue) else { return .failed }
            let encodedBytes: Int? = (Self.e2eFillDiagnosticsEnabled || Self.e2eFillDiagnosticsTestOverride)
                ? CacheIO.encode(fallbackValue)?.count
                : nil
            return applyDecodedHistoryPage(page, pageMainThreadStart: 0, encodedBytes: encodedBytes)
        }
        ensureProjV1MetricsStarted()
        projV1PageCount += 1
        projV1LastFrameMs = projectedElapsedMs()
        if let minSeq = pageMinSeq {
            projV1PageMinSeq = minSeq
            let next = Self.projectedNextFillPageCursor(minSeq: minSeq, hasMore: pageHasMore ?? false)
            ScrollHitchProbe.mark("projNextFillCursor", ["minSeq": minSeq, "next": next ?? -1])
        }
        ScrollHitchProbe.mark("pageApplied", [
            "records": mergedRecords,
            "oldest": journal.oldestSeq ?? -1,
            "pages": historyFillPages,
            "proj": 1,
            "frames": framesSeen,
        ])
        if framesSeen == 0 {
 // 0 记录页（header-only 帧）：契约 §4。hasMore=true 时按既有「瞬时
 // 空页」退避重试，不把补齐钉死为 completed。
            refreshProjV1Metrics()
            if pageHasMore == true, journal.hasMoreOlder {
                dbg("projected history page empty while hasMoreOlder; retrying")
                return .retryEmptyPage
            }
            return .terminal
        }
        if mergedRecords > 0 {
            historyFillPages += 1
            #if DEBUG
            historyFillPageMergedAtForTesting.append(CACurrentMediaTime())
            PerfProbe.shared.record(
                "historyBatchMain",
                ms: (CACurrentMediaTime() - pageMainThreadStart) * 1000,
                ["records": mergedRecords, "frames": framesSeen, "proj": 1]
            )
            #endif
        }
        refreshProjV1Metrics()
 // 全量收齐后才有资格判 terminal（`hasMoreOlder` 已由末帧写入）。
        if !journal.hasMoreOlder { return .terminal }
        guard mergedRecords > 0 else { return .retryStalePage }
        dbg("projected history page merged: pages=" + String(historyFillPages)
            + " frames=" + String(framesSeen)
            + " oldest=" + String(journal.oldestSeq ?? -1)
            + " rows=" + String(rows.count))
        return .progress
    }

 /// 契约 §5：投影页的 next cursor = 页内最小 seq（升序第一行 `s`）+ header.hasMore。
 /// 纯函数（单测覆盖）：`hasMore!= true` / 已到 seq 0 / 空页 → nil（不再请求）。
    nonisolated static func projectedNextFillPageCursor(minSeq: Int?, hasMore: Bool) -> Int? {
        guard hasMore, let minSeq, minSeq > 0 else { return nil }
        return minSeq
    }

 /// 投影页首帧时刻（7 段埋点 firstByte/firstChunkDecoded；本架构中帧回调前
 /// 已完成 off-main 解码，两段同刻记录——设备侧差异由 transport 的
 /// `p1ProjFrameDecodeBG` 探针单独取证）。
    private func recordProjectedFirstFrame() {
 // 段赋值前先确保时间线已开始（首次发布时 `ensureProjV1MetricsStarted`
 // 会清空各段，顺序错了会把刚记下的段清掉）。
        ensureProjV1MetricsStarted()
        let ms = projectedElapsedMs()
        if projV1FirstByteMs == nil { projV1FirstByteMs = ms }
        if projV1FirstChunkDecodedMs == nil { projV1FirstChunkDecodedMs = ms }
    }

 /// 相对本次补齐起点的毫秒（未开始补齐时 = 0）。
    private func projectedElapsedMs() -> Int {
        guard let started = historyFillStartedAt else { return 0 }
        return max(0, Int(Date().timeIntervalSince(started) * 1000))
    }

 // MARK: - 协议 v1：lazy-fetch（契约 §7）

 /// 单事件窄页取全文（lazy-fetch）。
 ///
 /// 真实 Host 实测语义：
 /// - `session/page` args = `{request:{address, throughSeq: seq+1, beforeSeq:
 /// seq+1, maxMessages: 1}}`（含 `request` 包裹）；
 /// - `maxMessages` 计的是**消息窗口**不是原始事件 → 返回小页可能 1–28 条，
 /// 必须在返回记录里按 `event.seq == seq` 精确挑；
 /// - 小页不含目标（Host 语义漂移）→ 重试一次 `maxMessages = 10`，仍失败则
 /// 降级（保持截断内容 + debug log，不阻塞会话）；
 /// - 该响应同样走 projV1（投影后 1 帧）；统一经 `link.unary` 的整页装配读回
 /// JSON 信封，所以投影/JSON 两种响应都解；
 /// - **绝不**用这个小页的 `hasMore` 改 `journal.hasMoreOlder`。
 ///
 /// 成功后 `journal.replaceEventData` 就地换 data 并强制一次全量派生重建
 /// （窗口 seq 范围没变，增量分支会误判 "unchanged"）。失败返回 false，UI
 /// 保持截断内容可重试。
    @discardableResult
    func fetchEventFull(seq: Int) async -> Bool {
        guard seq >= 0 else { return false }
        if lazyFullFetched.contains(seq) { return true }
        guard !lazyFullFetchInFlight.contains(seq) else { return false }
        if eventFullPageLoader == nil, link == nil { return false }
        lazyFullFetchInFlight.insert(seq)
        defer { lazyFullFetchInFlight.remove(seq) }
        for maxMessages in [1, 10] {
            if Task.isCancelled { return false }
            let args = Self.historyPageRequestArgs(
                address: address,
                throughSeq: seq + 1,
                beforeSeq: seq + 1,
                maxMessages: maxMessages
            )
            do {
                let value: JSONValue
                if let loader = eventFullPageLoader {
                    value = try await loader(args)
                } else if let link {
                    value = try await link.unary("session/page", args: args, timeout: 15)
                } else {
                    return false
                }
                guard let page = Self.sessionPage(from: value),
                      let event = page.records.compactMap(\.event).first(where: { $0.seq == seq }),
                      let data = event.data else {
                    dbg("lazy-fetch: small page has no target event seq=\(seq) (maxMessages=\(maxMessages))")
                    continue
                }
 // 契约修订 v1.1 §7：窄页也受投影影响——若插件对窄页照常截断，
 // 返回的仍是截断内容（带 tr）。此时绝不能写回 journal（会把已取
 // 全文退回截断态），按「未拿到全文」处理（重试/降级）。
                if data["tr"]?.arrayValue?.isEmpty == false {
                    dbg("lazy-fetch: narrow page still carries tr (plugin did not disable truncation for narrow pages), seq=\(seq), maxMessages=\(maxMessages)")
                    continue
                }
                let update = journal.replaceEventData(seq: seq, data: data)
                applyJournalUpdate(update)
                lazyFullFetched.insert(seq)
                rebuildNowForHistoryBatch()
                dbg("lazy-fetch: seq=\(seq) full text loaded (maxMessages=\(maxMessages))")
                return true
            } catch {
                dbg("lazy-fetch failed seq=\(seq) (maxMessages=\(maxMessages)): "
                    + NetworkErrorInterpreter.message(for: error))
            }
        }
 // 降级：保持截断内容 + 可重试，不阻塞会话。
        return false
    }

 /// 测试/视图：某 seq 是否正在 lazy-fetch（按钮 loading 态）。
    func isLazyFullFetchInFlight(seq: Int) -> Bool {
        lazyFullFetchInFlight.contains(seq)
    }

 /// 7 段埋点刷新（gate 外零成本；gate 内单行 JSON）。
    private func refreshProjV1Metrics() {
        guard Self.projV1MetricsEnabled else { return }
        ensureProjV1MetricsStarted()
        publishProjV1Metrics()
    }

 /// 组装并发布 `proj-v1-metrics` 单行 JSON / `proj-v1-history-progress`。
 ///
 /// **不**重置计数（重置只在 `ensureProjV1MetricsStarted()` 里、且只对尚未发布
 /// 的时间线生效）——先记计数再发布时必须走这里，否则 refresh 内部的首次
 /// ensure 会把刚记下的值清掉（失败诊断计数就在这种路径上）。
    private func publishProjV1Metrics() {
        var fields: [String] = []
        fields.append("\"mode\":\"\(projV1FrameCount > 0 ? "projv1" : "json")\"")
        fields.append("\"action\":0")
 // 7 段：connect = 连接完成在本时间轴上的位置（进入动作前已连接 → 0），
 // 保证 action ≤ connect ≤ firstByte。轮次耗时单独给 connectMs（AC-03 证据，
 // 口径同 `ConnectionMetrics`），两者不可混用——用轮次耗时会让「App 先连上、
 // 再进详情」的常见路径出现 connect > firstByte 的假逆序。
        if let connect = projV1ConnectMs { fields.append("\"connect\":\(connect)") }
        if let connectMs = ConnectionMetrics.lastConnectMilliseconds {
            fields.append("\"connectMs\":\(connectMs)")
        }
        if let value = projV1FirstByteMs { fields.append("\"firstByte\":\(value)") }
        if let value = projV1FirstChunkDecodedMs { fields.append("\"firstChunkDecoded\":\(value)") }
        if let value = projV1FirstPixelMs { fields.append("\"firstPixel\":\(value)") }
        if let value = projV1FullHistoryMs { fields.append("\"fullHistory\":\(value)") }
        if let value = projV1LastFrameMs { fields.append("\"lastFrame\":\(value)") }
        fields.append("\"pages\":\(projV1PageCount)")
        fields.append("\"frames\":\(projV1FrameCount)")
        fields.append("\"fallbacks\":\(projV1FallbackPages)")
        fields.append("\"events\":\(journal.events.count)")
        fields.append("\"oldestSeq\":\(journal.oldestSeq ?? -1)")
        fields.append("\"rows\":\(flow.rows.count)")
 // 契约 §9 失败诊断计数（追加字段；既有字段名/顺序不动）。
        fields.append("\"projFrameTimeouts\":\(projV1FrameTimeouts)")
        fields.append("\"projPartialPageRetries\":\(projV1PartialPageRetries)")
        projV1MetricsValue = "{" + fields.joined(separator: ",") + "}"
 // 跨段约定（W3 E2E 读取）：oldestSeq/hasMoreOlder/full。
        projV1HistoryProgressValue = "oldestSeq=\(journal.oldestSeq ?? -1)"
            + ";hasMoreOlder=\(journal.hasMoreOlder ? 1 : 0)"
            + ";full=\(historyFillState == .completed ? 1 : 0)"
    }

 /// 一次详情加载的 7 段计数在首次发布时从零开始（进入动作 = 此刻）。
 ///
 /// 注意调用顺序：它会在「尚未发布」时清空各段，所以**任何段赋值之前**必须
 /// 先调用（`refreshProjV1Metrics` / `beginProjV1MetricsTimelineIfNeeded` /
 /// 各段记录函数入口都有调用）——否则首次发布会把刚记下的段清掉。
    private func ensureProjV1MetricsStarted() {
        if projV1MetricsValue == nil {
            projV1PageCount = 0
            projV1FrameCount = 0
            projV1FallbackPages = 0
            projV1FrameTimeouts = 0
            projV1PartialPageRetries = 0
            projV1ConnectMs = nil
            projV1FirstByteMs = nil
            projV1FirstChunkDecodedMs = nil
            projV1FirstPixelMs = nil
            projV1LastFrameMs = nil
            projV1FullHistoryMs = nil
        }
    }

 /// 投影页失败诊断计数（契约 §9 / DD-11）：`frameTimeouts` 只对帧间空闲超时
 /// 自增；`partialPageRetries` 对「页未收齐即按新 beforeSeq 重取」自增（超时导致
 /// 的半页重取两者都加——这是 DD-11 的典型失败路径）。
    private func noteProjectedPageFailure(_ failure: P1Failure) {
        recordProjV1PageFailure(
            frameTimeout: Self.isFrameTimeout(failure),
            partialPageRetry: true
        )
    }

 /// 非 `P1Failure` 的中断（解码/未知错误）：同样属于「页未收齐即重取」。
    private func noteProjectedPageInterrupted() {
        recordProjV1PageFailure(frameTimeout: false, partialPageRetry: true)
    }

    private func recordProjV1PageFailure(frameTimeout: Bool, partialPageRetry: Bool) {
        guard Self.projV1MetricsEnabled else { return }
 // 顺序：先确保时间线已开始（首次会清零），再记计数，最后发布——发布走
 // `publishProjV1Metrics()`（不重置），否则 refresh 内的 ensure 会清掉刚记的值。
        ensureProjV1MetricsStarted()
        if frameTimeout { projV1FrameTimeouts += 1 }
        if partialPageRetry { projV1PartialPageRetries += 1 }
        publishProjV1Metrics()
    }

 /// 纯函数（单测覆盖）：帧间超时判定——`P1Failure.timeout` 即
 /// `P1ProjectedRequest` 的帧空闲超时（`P1Transport.armProjectedTimeout`）。
    nonisolated static func isFrameTimeout(_ failure: P1Failure) -> Bool {
        if case .timeout = failure { return true }
        return false
    }

    #if DEBUG
 /// 单测 seam：注入一次「投影页失败」，验证契约 §9 失败诊断计数确实进入
 /// `proj-v1-metrics` JSON（hosted 单测造真实 10s 帧超时太慢）。
    func noteProjectedPageFailureForTesting(_ failure: P1Failure) {
        noteProjectedPageFailure(failure)
    }

 /// 单测 seam：注入一次非 `P1Failure` 的页中断（半页重取计数）。
    func noteProjectedPageInterruptedForTesting() {
        noteProjectedPageInterrupted()
    }
    #endif

 /// 时间线起点（= 进入动作）：初始化 7 段并记录 connect 的初值。
 /// 进入动作时链路已就绪 → connect = 0（连接在本轮之前完成）；否则留空，
 /// 等 `recordProjV1ConnectIfNeeded()` 在 phase 变为 connected 时补（缺就缺，
 /// 不伪造）。
    private func beginProjV1MetricsTimelineIfNeeded() {
        guard Self.projV1MetricsEnabled else { return }
        ensureProjV1MetricsStarted()
        guard projV1ConnectMs == nil, link?.phase.isConnected == true else { return }
        projV1ConnectMs = 0
    }

 /// 链路就绪时补记 connect 段（同一时间轴）。只在本次详情时间线已开始后记录。
    private func recordProjV1ConnectIfNeeded() {
        guard Self.projV1MetricsEnabled, projV1MetricsValue != nil else { return }
        guard projV1ConnectMs == nil, link?.phase.isConnected == true else { return }
        projV1ConnectMs = projectedElapsedMs()
        refreshProjV1Metrics()
    }

    private func markHistoryFillCompleted() {
        guard historyFillState != .completed else { return }
        historyFillState = .completed
        historyFillCompletedAt = Date()
        historyFillCompletedUnloadCount = journal.olderHistoryUnloadCount
 // 7 段时间线：先确保时间线已开始（首次发布的 reset 不得吃掉紧接着要写的
 // 段；无更早历史的路径会直接走到这里，跳过 `startHistoryFillIfPossible`
 // 的初始化）。
        beginProjV1MetricsTimelineIfNeeded()
        if let started = historyFillStartedAt {
            let milliseconds = Date().timeIntervalSince(started) * 1000
            DetailMetrics.markHistoryFillCompleted(
                milliseconds: milliseconds,
                pages: historyFillPages,
                oldestSeq: journal.oldestSeq ?? -1
            )
        }
 // L3e：补齐完成时间线（总耗时 + 页数；与既有 fillMs/
 // fillPages 并存——这里从 detailEnter 起算，覆盖缓存恢复段）。
        historyLoadTimeline.markFillComplete(pages: historyFillPages)
        ScrollHitchProbe.mark("fillComplete", [
            "pages": historyFillPages,
            "oldest": journal.oldestSeq ?? -1,
        ])
 // 协议 v1 7 段埋点：fullHistory = 全量历史完成时刻（相对补齐起点）。
 // 强制 lastFrame ≤ fullHistory（AC-10）：同一单调钟下本该自然成立，显式夹紧
 // 防「末帧段取点晚于完成判定」的取值错误。
        projV1FullHistoryMs = max(projectedElapsedMs(), projV1LastFrameMs ?? 0)
        refreshProjV1Metrics()
        historyFillTask?.cancel()
        historyFillTask = nil
        cancelFillPagePrefetch()
        historyFillWatchdogTask?.cancel()
        historyFillWatchdogTask = nil
        syncFillDiagnostics()
        saveWindowCacheNow()
        publishDetailMetricsValue()
    }

    private func pauseHistoryFillForOffline() {
 // From idle too: a cold open while offline must show pausedOffline so the
 // reconnect resumes it (a plain idle would look like "nothing to load").
        guard historyFillState == .loading || historyFillState == .idle else { return }
        historyFillTask?.cancel()
        historyFillTask = nil
 // task-3（L3c）：暂停时清掉在途页预取（单槽）；恢复后由循环按
 // 原语义从当前前沿重取，离线期间那条请求本来也不可能成功。
        cancelFillPagePrefetch()
 // Offline: the reconnect path resumes; a watchdog timer would only re-check
 // a transport that is known to be down.
        historyFillWatchdogTask?.cancel()
        historyFillWatchdogTask = nil
        historyFillState = .pausedOffline
        syncFillDiagnostics()
    }

    private func resumeHistoryFillAfterReconnect() {
        guard historyFillState == .pausedOffline || historyFillState == .failed else { return }
        historyFillState = .idle
        startHistoryFillIfPossible()
    }

    private static let e2eFillDiagnosticsEnabled =
        ProcessInfo.processInfo.environment["DSHM_E2E"] == "1"
        || ProcessInfo.processInfo.environment["DSHM_DEBUG_STREAM"] == "1"
 /// Unit-test seam: the simulator test runner has no E2E env.
    static var e2eFillDiagnosticsTestOverride = false

 /// E2E-only filler probe (e2e-history-fill hidden element).
    private func syncFillDiagnostics() {
 // 被上一层详情覆盖（不可见）时暂停进度/诊断发布：省掉父页在被子会话
 // 覆盖期间的无谓 body 重算；恢复 topmost 时由 setDetailCovered 补发。
        if detailCovered {
            fillDiagnosticsDirty = true
            return
        }
 // First: deterministic 2pt bar state (design r2). Must run for every user
 // independent of the E2E-only diagnostics gate below.
        refreshHistoryFillProgress()
        guard Self.e2eFillDiagnosticsEnabled || Self.e2eFillDiagnosticsTestOverride else { return }
        let elapsedMs: Int
        if let started = historyFillStartedAt {
            elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        } else {
            elapsedMs = -1
        }
        let holes = journal.isWindowContiguous ? 0 : 1
        let lastProgressMilliseconds: Int
        if let start = historyFillStartedAt, let progress = historyFillLastProgressAt {
            lastProgressMilliseconds = Int(progress.timeIntervalSince(start) * 1000)
        } else {
            lastProgressMilliseconds = -1
        }
        historyFillProbeValue = "state=" + historyFillState.rawValue
            + ";pages=" + String(historyFillPages)
            + ";oldest=" + String(journal.oldestSeq ?? -1)
            + ";bytes=" + String(historyFillBytes)
            + ";ms=" + String(elapsedMs)
            + ";rows=" + String(rows.count)
            + ";holes=" + String(holes)
            + ";hasMore=" + (journal.hasMoreOlder ? "1" : "0")
            + ";failures=" + String(historyFillFailures)
            + ";retries=" + String(historyFillTransientRetries)
            + ";gen=" + String(link?.generation ?? -1)
            + ";lastProgressAt=" + String(lastProgressMilliseconds)
            + ";watchdogRestarts=" + String(historyFillWatchdogRestarts)
 // L3e：AC-05/AC-06 分段取证（DEC-07 口径；未发生
 // 的段记 -1）。firstReqMs=进入→首页请求；cursorToFirstMs=cursor 到达→
 // 首页请求（冷入口硬线段）；enterToCursorMs=进入→cursor（物理段，只记录）；
 // pageToNextMs=页到手→下页预取（流水线决策开销）；fillDoneMs=进入→补齐完成。
            + ";firstReqMs=" + Self.timelineMsString(historyLoadTimeline.detailEnterToFirstPageRequestMs)
            + ";cursorToFirstMs=" + Self.timelineMsString(historyLoadTimeline.cursorArriveToFirstPageRequestMs)
            + ";enterToCursorMs=" + Self.timelineMsString(historyLoadTimeline.detailEnterToCursorArriveMs)
            + ";pageToNextMs=" + Self.timelineMsString(historyLoadTimeline.pageArriveToNextPageRequestMs)
            + ";fillDoneMs=" + Self.timelineMsString(historyLoadTimeline.detailEnterToFillCompleteMs)
    }

 /// L3e：时间线分段读数的 probe 串格式（nil 段 = -1，与上面的整型字段一致）。
    private static func timelineMsString(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "-1"
    }

 // MARK: - History fill progress (design: r2)

 /// DEBUG kill switch (design §10): `DSHM_FILL_PROGRESS=0` restores the old
 /// behaviour (no bar at all), so a visual regression can be isolated cheaply.
    private static let historyFillProgressEnabled: Bool = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DSHM_FILL_PROGRESS"] == "0" { return false }
        #endif
        return true
    }()
 /// Reveal delay：设计稿 §5 的默认 300ms 防闪；
 /// 长会话（预计补齐页数 ≥ 2，见 HistoryFillRevealPolicy）缩短到 120ms，
 /// 因为这种会话还要补多页，不存在「条闪一下就没」的风险（Lead 已批准）。
    private var fillProgressRevealDelay: TimeInterval = HistoryFillRevealPolicy.standardDelay
    private var fillProgressRevealDelayResolved = false
 /// Completion linger (200 ms at 100% + 250 ms fade) before the view is removed.
    private static let historyFillProgressCompletionLinger: TimeInterval = 0.6
 /// A bar that completed almost immediately after appearing gets a quick fade.
    private static let historyFillProgressMinVisible: TimeInterval = 0.3

 /// Single refresh point; driven by `syncFillDiagnostics()`, which already runs
 /// after cache restore / snapshot / each merged history batch / pause / complete.
    private func refreshHistoryFillProgress() {
        guard Self.historyFillProgressEnabled else { return }
        if !fillProgressTracker.isArmed, firstPaintCacheFinished || hasLiveSnapshot {
            fillProgressTracker.armIfNeeded(
                oldestSeq: journal.oldestSeq,
                hasMoreOlder: journal.hasMoreOlder
            )
        }
 // task-2：O0 确定后算一次本次进入的 reveal 延迟（长会话 120ms / 短会话 300ms）。
        if fillProgressTracker.isArmed, !fillProgressRevealDelayResolved {
            fillProgressRevealDelayResolved = true
            fillProgressRevealDelay = HistoryFillRevealPolicy.revealDelay(
                originSeq: journal.oldestSeq,
                loadedEvents: journal.events.count,
                loadedMessages: Self.messageCount(in: journal.events),
                pageMessages: historyPageMessages
            )
        }
 // Slow cache restore landing after the live snapshot: widen the denominator
 // once (only valid while no filler page has been merged).
        if didRestoreFirstPaintCache, !fillProgressSawCacheRestore {
            fillProgressSawCacheRestore = true
            fillProgressTracker.widenOrigin(to: journal.oldestSeq)
        }
        fillProgressTracker.note(
            oldestSeq: journal.oldestSeq,
            hasMoreOlder: journal.hasMoreOlder
        )
        let activePhase: HistoryFillProgress.Phase = historyFillState == .loading ? .loading : .paused
        guard let candidate = fillProgressTracker.progress(activePhase: activePhase) else {
            clearHistoryFillProgress()
            return
        }
        switch candidate.phase {
        case .loading, .paused:
            fillProgressHideTask?.cancel()
            fillProgressHideTask = nil
            if fillProgressRevealed {
                if historyFillProgress != candidate { historyFillProgress = candidate }
            } else {
                scheduleHistoryFillProgressReveal()
            }
        case .completed:
            guard fillProgressRevealed else {
 // Finished inside the reveal window: per design the bar never shows.
                clearHistoryFillProgress()
                return
            }
            if historyFillProgress != candidate { historyFillProgress = candidate }
            scheduleHistoryFillProgressHide()
        }
    }

    private func clearHistoryFillProgress() {
        fillProgressRevealTask?.cancel()
        fillProgressRevealTask = nil
        fillProgressHideTask?.cancel()
        fillProgressHideTask = nil
        if historyFillProgress != nil { historyFillProgress = nil }
    }

 /// 窗口里 user/assistant 消息条数（reveal 延迟的密度估计用，纯计数）。
    nonisolated static func messageCount(in events: [SessionEvent]) -> Int {
        events.reduce(into: 0) { count, event in
            if event.type == "user/message" || event.type == "assistant/message" {
                count += 1
            }
        }
    }

    private func scheduleHistoryFillProgressReveal() {
        guard fillProgressRevealTask == nil else { return }
        let delay = fillProgressRevealDelay
        fillProgressRevealTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.fillProgressRevealTask = nil
            self.fillProgressRevealed = true
            self.fillProgressRevealedAt = Date()
            DetailMetrics.markHistoryFillProgressVisible()
            self.refreshHistoryFillProgress()
        }
    }

    private func scheduleHistoryFillProgressHide() {
        guard fillProgressHideTask == nil else { return }
        let visibleFor = fillProgressRevealedAt.map { Date().timeIntervalSince($0) }
            ?? TimeInterval.greatestFiniteMagnitude
        let linger = visibleFor < Self.historyFillProgressMinVisible
            ? fillProgressRevealDelay
            : Self.historyFillProgressCompletionLinger
        fillProgressHideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(linger * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.fillProgressHideTask = nil
            self.fillProgressRevealed = false
            self.fillProgressRevealedAt = nil
            self.historyFillProgress = nil
        }
    }

 /// Stops publishing progress (detail left the screen) and forgets this visit.
    private func stopHistoryFillProgress() {
        fillProgressRevealTask?.cancel()
        fillProgressRevealTask = nil
        fillProgressHideTask?.cancel()
        fillProgressHideTask = nil
        fillProgressRevealed = false
        fillProgressRevealedAt = nil
        fillProgressSawCacheRestore = false
        fillProgressRevealDelay = HistoryFillRevealPolicy.standardDelay
        fillProgressRevealDelayResolved = false
        fillProgressTracker.reset()
        historyFillProgress = nil
    }

 // MARK: - History filler watchdog (self-heal)

 /// Whether a transport can serve a history page right now. The unit-test
 /// loader stands in for the link, mirroring the guards in
 /// `startHistoryFillIfPossible`.
    private func historyFillTransportAvailable() -> Bool {
        historyPageLoader != nil || (link?.phase.isConnected ?? false)
    }

 /// 真机 gap：补齐在以下「没人再启动」的状态下会永久停住：
 /// - `.failed`：旧的失败终态，只有 reconnect 会清；
 /// - `.loading` 但 `historyFillTask == nil`：任务被 cancel（reopenStream /
 /// 推送重开流）后没有后续 snapshot 调用 start；
 /// - `.pausedOffline` 但链路已经恢复；
 /// - `.idle` 但补齐开始过且无 task：reopenStream 的 cancel + idle 竞态会留下
 /// 这个组合，之后没有任何调用方再启动 filler。
    private func isHistoryFillStalled() -> Bool {
        switch historyFillState {
        case .failed, .pausedOffline:
            return true
        case .loading:
            return historyFillTask == nil
        case .idle:
            return historyFillTask == nil && historyFillStartedAt != nil
        case .completed:
            return false
        }
    }

 /// Watchdog entry: restart a stalled fill after a cooldown. Called from every
 /// state funnel that already exists (snapshot/event rebuild, detail start, link
 /// phase / generation change, foreground) so a cancelled or failed fill always
 /// gets a second chance without requiring the user to scroll.
    private func checkHistoryFillWatchdog() {
        guard detailOnScreen,
              journal.hasMoreOlder,
              historyFillTransportAvailable(),
              isHistoryFillStalled() else { return }
        let now = Date()
        if let last = lastHistoryFillWatchdogAt,
           now.timeIntervalSince(last) < historyFillWatchdogCooldown {
            armHistoryFillWatchdogRetry(
                after: historyFillWatchdogCooldown - now.timeIntervalSince(last)
            )
            return
        }
        restartHistoryFillFromWatchdog()
    }

    private func restartHistoryFillFromWatchdog() {
        historyFillWatchdogTask?.cancel()
        historyFillWatchdogTask = nil
        lastHistoryFillWatchdogAt = Date()
        historyFillWatchdogRestarts += 1
 // Fresh cycle: the previous budget is what got us here; keeping it would
 // make the restarted fill fail again immediately.
        historyFillFailures = 0
        historyFillEmptyPages = 0
        historyFillTransientRetries = 0
        historyFillState = .idle
        syncFillDiagnostics()
        dbg("history fill watchdog restart: pages=" + String(historyFillPages)
            + " oldest=" + String(journal.oldestSeq ?? -1)
            + " restarts=" + String(historyFillWatchdogRestarts))
        startHistoryFillIfPossible()
    }

 /// Arm a one-shot watchdog re-check. Kept separate from
 /// `checkHistoryFillWatchdog()` so the fill loop's `defer` never restarts
 /// inline (a hot failure loop would otherwise spin before the cooldown).
    private func armHistoryFillWatchdogRetry(after seconds: TimeInterval) {
        guard detailOnScreen, historyFillWatchdogTask == nil else { return }
        let delay = max(0, seconds)
        historyFillWatchdogTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            self.historyFillWatchdogTask = nil
            self.checkHistoryFillWatchdog()
        }
    }

 /// Called when the fill task ends: schedules (never runs inline) the watchdog
 /// so the common "fill finished its last page" path cannot spin.
    private func armHistoryFillWatchdogIfStalled() {
        guard detailOnScreen,
              journal.hasMoreOlder,
              historyFillTransportAvailable(),
              isHistoryFillStalled() else { return }
        armHistoryFillWatchdogRetry(after: historyFillWatchdogCooldown)
    }

 /// 前台恢复是补齐自愈的重要入口：OS 挂起期间链路/任务可能被系统打断，
 /// 回前台时补一次检查（冷却约束下最多一次重启）。
    private func installHistoryFillForegroundObserver() {
        #if canImport(UIKit)
        guard historyFillForegroundObserver == nil else { return }
        historyFillForegroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkHistoryFillWatchdog()
            }
        }
        #endif
    }

    private func removeHistoryFillForegroundObserver() {
        if let observer = historyFillForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        historyFillForegroundObserver = nil
    }

 /// Test seam: run the filler until it completes / fails / has nothing to do.
 /// Sets the on-screen gate so unit tests can drive the state machine without a
 /// real view/link.
    func runHistoryFillForTesting() async {
        detailOnScreen = true
        startHistoryFillIfPossible()
        await historyFillTask?.value
    }

 /// Test seam（task-3）：生产里由视图 start() 设置的「详情在屏」标记——单测
 /// 没有 link，start() 会在设置它之前早退。进入即取的时序测试需要在快照/
 /// 缓存 payload 落地之前就把它置位（对应真机上 onAppear 先于网络首帧到达）。
    func setDetailOnScreenForTesting() {
        detailOnScreen = true
    }

 /// Test seam（task-3）：等待在途的历史页预取任务结束（断言「请求已发出/
 /// 已落地」用；无在途预取时立即返回）。
    func awaitFillPagePrefetchForTesting() async {
        await fillPagePrefetchTask?.value
    }

 /// Test seam: run the watchdog self-heal check and await a restart it triggers.
    func runHistoryFillWatchdogForTesting() async {
        detailOnScreen = true
        checkHistoryFillWatchdog()
        await historyFillTask?.value
    }

 // MARK: - Frame handling

 /// 待解码的 stream frame（保证顺序：单飞 + FIFO）。
    private var pendingFrameValues: [JSONValue] = []
    private var frameDecodeInFlight = false

 /// JSONValue.decode 内部是「JSONValue → JSON 编码 → 目标类型解码」的双重转换，
 /// 大会话的 snapshot / 大 tool result 事件在 main actor 解码会造成数百毫秒卡顿。
 /// 这里把解码放到后台串行队列，按 FIFO 回主线程处理，顺序与原来一致。
    private func handleItem(_ value: JSONValue?) {
        guard let value else { return }
        lastEventAt = Date()
        followEventCount += 1
        refreshFollowProbeCoalesced()
        pendingFrameValues.append(value)
        drainFrameDecodeIfNeeded()
    }

    private func drainFrameDecodeIfNeeded() {
        guard !frameDecodeInFlight, !pendingFrameValues.isEmpty else { return }
        let value = pendingFrameValues.removeFirst()
        frameDecodeInFlight = true
        let started = CACurrentMediaTime()
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<SessionStreamFrame, Error> = Result {
                try SessionStreamFrame.decode(value)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                #if DEBUG
                PerfProbe.shared.record("frameDecodeBG", ms: (CACurrentMediaTime() - started) * 1000)
                #endif
                self.frameDecodeInFlight = false
                switch result {
                case .success(let frame):
                    self.processFrame(frame)
                case .failure(let error):
 // Include the frame type and the failing coding path: the bare
 // Foundation text ("The data couldn't be read…") names nothing.
                    let detail = FrameDecodeFailure.describe(error, frame: value)
                    self.dbg("frame decode failed: " + detail)
                    self.streamErrorText = L10n.f("帧解析失败: %@", detail)
                }
                self.drainFrameDecodeIfNeeded()
            }
        }
    }


    private func processFrame(_ frame: SessionStreamFrame) {
        switch frame {
            case .snapshot(let snapshot):
                followSnapshotCount += 1
                refreshFollowProbeCoalesced()
                dbg("snapshot: records=" + String(snapshot.records.count) + " cursor=" + String(snapshot.cursor) + " hasMore=" + String(describing: snapshot.hasMore))
                #if DEBUG
                let update = PerfProbe.shared.measure("snapshotJournalApply", ["records": snapshot.records.count]) {
                    journal.apply(snapshot: snapshot)
                }
                PerfProbe.shared.measure("snapshotApplyJournalUpdate") {
                    applyJournalUpdate(update)
                }
                #else
                let update = journal.apply(snapshot: snapshot)
                applyJournalUpdate(update)
                #endif
 // v5.5 §14.5 first frame: seed the context window from the
 // snapshot projections (M1 gets no incremental projection pushes).
                contextPressure = journal.contextPressure
                isLoading = false
                streamErrorText = nil
                hasLiveSnapshot = true
                isShowingCachedWindow = false
                cachedWindowIsStale = false
                scheduleCacheSave()
 // DEF-002：首帧快照到达说明会话流已恢复；目录若在链路就绪前失败过，此刻补载。
                retryModelCatalogIfNeeded(reason: "live-snapshot")
 // M2b-2c: live snapshot network cost (detail in-app metric).
                markDetailNetworkApplied()
 // L3d/L3e：冷入口「进入即取」。
 // cursor/front 已随上面的 journal.apply 落地——时间线锚点记在这里，
 // 补齐也在这一刻启动：不等首帧渲染（rebuildNow 在下）、不等 reveal
 // 定时器；剩余的只有物理必要 guard（cursor/front/在屏/transport，
 // 全部保留在 startHistoryFillIfPossible 里）。User decision
 // 「进入详情即开始全量补齐」的语义不变，只是不再排在首帧重建之后。
                historyLoadTimeline.markCursorArrive()
                ScrollHitchProbe.mark("fillCursorArrive", ["cursor": snapshot.cursor])
                startHistoryFillIfPossible()
                if !detailFirstFrameMarked {
 // First content: paint without the 40ms rebuild debounce.
                    rebuildNowForHistoryBatch()
                }
            case .event(let event):
                dbg("event: " + event.type + " seq=" + String(event.seq))
 // DD-05: 收到 `model/selection` 说明该 Host 会推送实时选择，
 // 停掉「旧 Host 模型跟随兜底」的 30s 重读。
                if event.type == "model/selection" {
                    noteModelSelectionEvent()
                }
                #if DEBUG
                let eventApplyStart = CACurrentMediaTime()
                let update = journal.apply(event: event)
                PerfProbe.shared.record(
                    "journalApply",
                    ms: (CACurrentMediaTime() - eventApplyStart) * 1000,
                    ["type": event.type]
                )
                applyJournalUpdate(update)
                #else
                let update = journal.apply(event: event)
                applyJournalUpdate(update)
                #endif
 // task-5: 状态图标的「上一轮失败」派生只依赖 turn 边界事件；
 // 其它事件不动它（避免每个事件都重扫窗口）。
                if event.type == "turn/start" || event.type == "turn/end" {
                    if case .eventsApplied = update {
                        refreshLastTurnFailedFromWindow()
                    }
                }
 // Window cache: debounced write of the newest 4 screens (only events
 // the journal actually appended keep the payload contiguous).
                if case .eventsApplied = update {
                    scheduleCacheSave()
                }
 // v5.4 task-13 / v5.5 §14.5: relay, turn and assistant-attempt
 // activity refresh session-list-derived state (child runtime
 // metadata + the context window). Debounced ≥2s so this never
 // becomes a high-frequency poll.
                if event.type == "turn/start" || event.type == "turn/end"
                    || event.type == "assistant/attempt"
                    || event.type.hasPrefix("agent-message")
                    || event.type.hasPrefix("agent/") {
                    scheduleSubagentRefreshFromActivity()
                }
 // AC-05：统计相关事件之后 ≥2 秒节流补读 `session/projections`。
                noteHeaderStatsEvent(event.type)
            case .assistantStream(let frame):
                #if DEBUG
                let streamApplyStart = CACurrentMediaTime()
                let update = journal.apply(assistantStream: frame)
                PerfProbe.shared.record(
                    "journalApplyStream",
                    ms: (CACurrentMediaTime() - streamApplyStart) * 1000
                )
                applyJournalUpdate(update)
                #else
                let update = journal.apply(assistantStream: frame)
                applyJournalUpdate(update)
                #endif
        case .unknown:
            break
        }
    }

    private func applyJournalUpdate(_ update: SessionJournal.Update) {
 // task-2: a network-path change (Wi-Fi ⇄ cellular) invalidates the exact
 // fetch that failed on the old path; reset + refetch on the new one.
        checkFileChangeNetworkGeneration()
        ScrollHitchProbe.mark("journalUpdate")
        switch update {
        case .snapshotReplaced:
            ScrollHitchProbe.mark("journalSnapshotReplaced")
            scrollDbg("journal snapshotReplaced")
 // task-5: 新窗口是权威，按窗口重算「上一轮失败」派生。
            refreshLastTurnFailedFromWindow()
 // AC-02/AC-04：follow 快照（或首屏缓存快照）已带 `sessionStats` 投影，先播种。
            seedHeaderSpeedFromJournal()
 // AC-10：每次快照落地（打开/重连/silent resume/静默推送重开）都重读一次账号，
 // 断线期间保留旧值，恢复后自然覆盖。
            refreshHeaderAccountBalance()
            pendingRebuild = true
            scheduleRebuild()
        case .eventsApplied:
            ScrollHitchProbe.mark("journalEventsApplied")
            scrollDbg("journal eventsApplied")
 // 读历史（视图侧尾部新行本来就被冻结）：把「尾部 live 更新」的派生重建
 // 推迟到用户回到底部，**journal/补齐/网络加载全部继续**。
 // 继续 250ms 一次的整表重建只会和滚动抢主线程（实测滚动长帧与
 // messageItems 重建同现）。回贴底时 setReadingHistory(false) 立即补发。
            if readingHistory {
                pendingRebuild = true
                deferredTailPublish = true
                break
            }
            pendingRebuild = true
            scheduleRebuild()
        case .olderPrepended(let seqs):
 // Front merge: the rows above the current position changed, the newest
 // end did not. An empty result (defensive) has nothing to re-render.
            ScrollHitchProbe.mark("journalOlderPrepended", ["n": seqs.count])
            scrollDbg("journal olderPrepended n=\(seqs.count) fillState=\(historyFillState.rawValue)")
            if seqs.isEmpty {
                publishLiveStreamText()
            } else {
                pendingHistoryBatch = true
                pendingRebuild = true
                scheduleRebuild()
            }
        case .eventContentReplaced(let seq):
 // lazy-fetch（协议 v1 §7）：data 变了但窗口 seq 范围没变，增量分支会
 // 误判 "unchanged"——强制一次全量派生重建（一次性用户动作，可接受）。
            ScrollHitchProbe.mark("journalEventContentReplaced", ["seq": seq])
            forceFullRebuild = true
            pendingRebuild = true
            scheduleRebuild()
        case .duplicate, .ignored, .assistantStreamProgress:
            if readingHistory {
 // 读历史时尾部 live 预览不可见：先记一笔，回贴底时 flush。
                deferredTailPublish = true
                break
            }
            publishLiveStreamText()
        case .gap, .assistantRevisionGap:
 // MVP policy: discard the local window and rebuild from a new
 // snapshot (session/page hole patching is M2, protocol §4.3).
            reopenStream()
        }
 // 事件应用后也检查一次（debounced rebuild 可能被推迟，自愈不该等它）。
        checkHistoryFillWatchdog()
    }

 /// task-5: 三路实时预览（文本 / 思考 / 工具参数）共用 4Hz 节流发布；
 /// `flush` 用于 turn 结束/重建，立即同步到最新值。
 /// DD-02: 列表滚动交互期间冻结尾部（`force` = 0.6s 上限/交互结束的强制补齐）。
    private func publishLiveStreamText(flush: Bool = false, force: Bool = false) {
        if isUserInteracting, !force {
 // DD-02：手指在列表上（拖拽/惯性）时不发布尾部 —— 数据仍在 journal
 // 里增长，交互结束或 0.6s 上限到达时一次补齐。
 // 例外：live 预览已被结算清空（持久 `assistant/message`/`turn/end` 落地）
 // 时放行这次 flush —— 不清掉旧预览会与持久行重复显示，且这不是尾部增长。
            let isSettlingLiveText = flush
                && journal.liveAssistantText.isEmpty
                && !liveAssistantText.isEmpty
            if !isSettlingLiveText {
                deferredTailPublish = true
                return
            }
        }
        if flush {
            liveTextThrottleTask?.cancel()
            liveTextThrottleTask = nil
            deferredTailPublish = false
            syncLiveStreamValues()
            return
        }
        if readingHistory {
 // 读历史：尾部 live 预览在视图侧被冻结，发布只会制造整表重算。
 // 数据仍在 journal 里增长，回贴底后一次 flush 补上。
            deferredTailPublish = true
            return
        }
        if liveTextThrottleTask != nil { return }
        syncLiveStreamValues()
 // 测试注入（0）：同步发布，不排队 trailing-edge 任务，后续帧也不会被合并
 // 窗口拦住——`applyStreamValue` 返回时 @Published 即最新值。生产默认
 // 250ms，走下方合并；冻结/读历史/覆盖降频逻辑完全不变。
        guard livePublishIntervalNanoseconds > 0 else { return }
 // DD-02：贴底发布间隔 100ms → 250ms（4Hz，授权「成段」观感）。
 // 被覆盖（不可见）时 1s 合并一次；数据不丢，交互结束后立即 flush。
        let throttle: UInt64 = detailCovered ? 1_000_000_000 : livePublishIntervalNanoseconds
        liveTextThrottleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: throttle)
            guard let self, !Task.isCancelled else { return }
            self.liveTextThrottleTask = nil
            guard !self.isUserInteracting else {
 // 节流窗口内开始了拖动/惯性：冻结，等交互结束或 0.6s 上限补齐。
                self.deferredTailPublish = true
                return
            }
            self.syncLiveStreamValues()
        }
    }

 /// 三路预览共用一次发布：任一值真的变了才写 @Published（不触发无意义重绘）。
    private func syncLiveStreamValues() {
        var changed = false
        let latestText = journal.liveAssistantText
        if liveAssistantText != latestText {
            liveAssistantText = latestText
            changed = true
        }
        let latestReasoning = journal.liveReasoningText
        if liveReasoningText != latestReasoning {
            liveReasoningText = latestReasoning
            changed = true
        }
        let latestPreparations = journal.liveToolPreparations
        if liveToolPreparations != latestPreparations {
            liveToolPreparations = latestPreparations
            changed = true
        }
        if changed {
            ScrollHitchProbe.mark("liveStreamPublish", [
                "text": liveAssistantText.count,
                "reasoning": liveReasoningText.count,
                "preps": liveToolPreparations.count,
            ])
        }
    }

 /// task-5: 按窗口内最后一条 turn 边界重算 `lastTurnFailed`。
 /// 增量事件只可能在 turn/start / turn/end 处变化（调用方只在边界事件时触发）；
 /// snapshot 重建（重连/窗口替换）后按窗口重算，避免把旧窗口的失败状态带进来。
    private func refreshLastTurnFailedFromWindow() {
        for event in journal.events.reversed() {
            switch event.type {
            case "turn/end":
                let kind = event.data?["reason"]?["kind"]?.stringValue
                lastTurnFailed = kind == "interrupted" || kind == "blocked" || kind == "error"
                return
            case "turn/start":
                lastTurnFailed = false
                return
            default:
                continue
            }
        }
        lastTurnFailed = false
    }

 /// Drops a pending debounced rebuild and rebuilds now. Used for the first
 /// content paint and for history batches (the view anchors on the token).
    private func rebuildNowForHistoryBatch() {
        ScrollHitchProbe.mark("rebuildBatch", ["events": journal.events.count])
        rebuildTask?.cancel()
        rebuildTask = nil
        pendingRebuild = false
        #if DEBUG
        PerfProbe.shared.measure("rebuildHistoryBatch", [
            "events": journal.events.count,
        ]) {
            rebuildRows()
        }
        #else
        rebuildRows()
        #endif
    }

 /// 用户正在读历史（视口不贴底）：此时尾部新内容在视图侧被冻结，展示不需要
 /// 40ms 级实时性。把「派生行发布」的防抖拉长，可把流式期间的整表重建频率降一个
 /// 数量级——**数据加载（journal/fill/网络页）完全不受影响**，只是 UI 发布节奏
 /// 变缓（回到贴底后立刻恢复 40ms，并会立即补一次发布）。
    private var readingHistory = false

 /// 详情页是否被上一层（子会话）覆盖、不在导航栈顶。
 /// 被覆盖时页面不可见：暂停派生行重建/进度条发布（纯开销），**数据加载与
 /// journal/stream 订阅完全不动**；重新成为 topmost 时立即补一次发布。
    private var detailCovered = false
 /// 覆盖期间被压下的进度条发布（恢复 topmost 时补发）。
    private var fillDiagnosticsDirty = false

 /// 导航栈可视性变化时调用（RootView 的 sessionDetailIsTopmost 环境值）。
    func setDetailCovered(_ value: Bool) {
        guard detailCovered != value else { return }
        detailCovered = value
        if !value {
            if pendingRebuild {
                scheduleRebuild()
            }
            if fillDiagnosticsDirty {
                fillDiagnosticsDirty = false
                syncFillDiagnostics()
            }
 // DD-05: 重新可见 → 未收到 `model/selection` 的旧 Host 恢复兜底重读。
            startModelRefollowIfNeeded()
        } else {
 // DD-05: 被子会话覆盖（不可见）→ 暂停 30s 兜底重读。
            stopModelRefollow()
        }
    }

 /// 读历史期间被推迟的尾部 live 发布（数据在 journal 里，回贴底补发）。
    private var deferredTailPublish = false

 /// Test seam（DD-02 发布合并窗口）：生产默认 250ms；单测设 0 表示同步发布
 /// （`applyStreamValue` 之后立即能读到最后一次写入的 @Published 值）。
 /// 只影响实时预览的发布节奏，journal 写入/读历史冻结/重建防抖都不变。
    var livePublishIntervalNanoseconds: UInt64 = 250_000_000

 /// DD-02: 列表滚动交互态（手指拖拽 / 惯性）。为真时尾部 live 预览冻结
 /// （数据仍写 journal），交互结束或 0.6s 兜底 deadline 到达时一次补齐。
    private var isUserInteracting = false
 /// DD-04/DD-05: 交互冻结的兜底 deadline。滚动活动只把它往后推（O(1) 写时间戳），
 /// 兜底任务只创建一个、按 deadline 判断（原实现每帧 cancel + 新建 1s Task）。
    private var interactionDeadline: Date = .distantPast
 /// DD-02: 交互冻结的 0.6s 上限兜底（交互结束回调丢失时仍能补齐）。
    private var interactionFlushDeadlineTask: Task<Void, Never>?

 /// DD-04/DD-05: 交互冻结兜底时长。取 0.6s：AC-07 要求停手 ≤1s 追平，这里给
 /// flush + 列表结束 apply 留 0.4s 余量。
    private static let interactionFlushDelay: TimeInterval = 0.6

 /// DD-02: 列表交互开始/结束（来自列表的 `scrollViewWillBeginDragging` /
 /// `scrollViewDidEndDragging(willDecelerate:false)` / `scrollViewDidEndDecelerating`）。
 /// 只影响 UI 发布节奏，journal/历史补齐/网络加载完全不动。
    func setUserInteracting(_ value: Bool) {
        if value {
 // DD-05: 滚动活动帧只续期 deadline；兜底任务只在缺失时创建一次。
            isUserInteracting = true
            interactionDeadline = Date().addingTimeInterval(Self.interactionFlushDelay)
            startInteractionFlushDeadlineTaskIfNeeded()
            return
        }
        guard isUserInteracting else { return }
        isUserInteracting = false
        interactionDeadline = .distantPast
        interactionFlushDeadlineTask?.cancel()
        interactionFlushDeadlineTask = nil
        flushLiveTailAfterInteraction()
    }

 /// DD-05: 单任务按 `interactionDeadline` 判断是否到点；滚动活动只推 deadline，
 /// 不重建任务。到点说明结束回调丢失 → 收尾交互态并强制 flush 一次。
    private func startInteractionFlushDeadlineTaskIfNeeded() {
        guard interactionFlushDeadlineTask == nil else { return }
        interactionFlushDeadlineTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = self.interactionDeadline.timeIntervalSinceNow
                if remaining <= 0 {
                    self.interactionFlushDeadlineTask = nil
                    self.isUserInteracting = false
                    self.interactionDeadline = .distantPast
                    self.flushLiveTailAfterInteraction()
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
            }
        }
    }

 /// 页面销毁时清掉交互冻结态（手势中断不会再有结束回调）。
    private func resetUserInteractingState() {
        interactionFlushDeadlineTask?.cancel()
        interactionFlushDeadlineTask = nil
        interactionDeadline = .distantPast
        isUserInteracting = false
    }

 /// 交互结束/上限到达：把交互期间冻结的尾部一次补齐。
 /// DD-04: 读历史时同样追平——停手后尾部文本必须与 journal 一致（AC-07）；
 /// 可见位置由列表侧结束 apply 的锚点补偿保持，此处不做整表重建。
    private func flushLiveTailAfterInteraction() {
        guard deferredTailPublish else { return }
        publishLiveStreamText(flush: true, force: true)
    }

 /// 视图侧贴底状态变化时调用（onNearBottomChange 链路）。只影响发布节奏，不暂停加载。
    func setReadingHistory(_ value: Bool) {
        guard readingHistory != value else { return }
        readingHistory = value
        if !value {
 // 回到底部：立即补一次派生重建 + live 预览（不等下一个防抖窗口）。
            if pendingRebuild || deferredTailPublish {
                deferredTailPublish = false
                rebuildNowForHistoryBatch()
                if isUserInteracting {
 // DD-02：手指仍在列表上 → 尾部继续冻结，交互结束时再补齐。
                    deferredTailPublish = true
                } else {
                    publishLiveStreamText(flush: true)
                }
            }
        }
    }

 /// 派生行发布防抖（秒）：贴底跟随用 40ms（流式实时感），读历史时 250ms。
    private var rebuildDebounceNanoseconds: UInt64 {
 // 被子会话覆盖（不可见）：1s 级合并；读历史：250ms；贴底跟随：40ms。
        if detailCovered { return 1_000_000_000 }
        return readingHistory ? 250_000_000 : 40_000_000
    }

    private func scheduleRebuild() {
        guard pendingRebuild else { return }
        guard rebuildTask == nil else { return }
        let debounce = rebuildDebounceNanoseconds
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounce)
            guard let self, !Task.isCancelled else { return }
            self.rebuildTask = nil
            guard self.pendingRebuild else { return }
            self.pendingRebuild = false
            self.rebuildRows()
        }
    }

    private func rebuildRows() {
        #if DEBUG
        rebuildRowsCountForTesting += 1
        PerfProbe.shared.measure("rebuildRows", ["events": journal.events.count]) {
            rebuildRowsImpl()
        }
        #else
        rebuildRowsImpl()
        #endif
    }

    private func rebuildRowsImpl() {
 // Optimistic echoes (round2 §3): retire the ones whose durable
 // `user/message` arrived (matched by `data.source.rpcId`), then paint
 // the rest at the tail of the flow. Sitting outside the journal means a
 // rebuild / pagination recompute never drops the user's own message.
        let echoCountBefore = pendingUserEchoes.count
        pendingUserEchoes.reconcile(events: journal.events)
        let retiredEchoes = echoCountBefore - pendingUserEchoes.count
        let events = journal.events
        let nowMs = Self.epochMilliseconds()
        var branch = "none"
 // Incremental render: the journal window only changes at the
 // tail (live events), at the front (history pages) or wholesale (snapshot /
 // reconnect reset). Auto-detect which one happened so a running session with
 // the full history loaded does not re-fold thousands of events per frame.
        if forceFullRebuild {
 // lazy-fetch 原地换 data：窗口范围可能未变，必须无视增量判定全量重建。
            forceFullRebuild = false
            branch = "reset"
            renderState.reset(events: events, pendingUserEchoes: pendingUserEchoes.echoes, nowMs: nowMs)
        } else if let range = renderState.loadedSeqRange,
           let first = events.first?.seq,
           let last = events.last?.seq {
            if first == range.lowerBound, last == range.upperBound {
 // Window unchanged (derived refresh only): keep the folded rows.
                branch = "unchanged"
            } else if first == range.lowerBound, last > range.upperBound {
                branch = "append"
                let appended = events.filter { $0.seq > range.upperBound }
                renderState.append(events: appended, pendingUserEchoes: pendingUserEchoes.echoes, nowMs: nowMs)
            } else if last == range.upperBound, first < range.lowerBound {
                branch = "prepend"
                let prepended = events.filter { $0.seq < range.lowerBound }
                renderState.prepend(events: prepended, pendingUserEchoes: pendingUserEchoes.echoes, nowMs: nowMs)
            } else {
                branch = "reset"
                renderState.reset(events: events, pendingUserEchoes: pendingUserEchoes.echoes, nowMs: nowMs)
            }
        } else {
            branch = "initial-reset"
            renderState.reset(events: events, pendingUserEchoes: pendingUserEchoes.echoes, nowMs: nowMs)
        }
        flow = renderState.flow
        flowGroups = renderState.groups
        ScrollHitchProbe.mark("rebuildRows", [
            "branch": branch,
            "events": events.count,
            "rows": flow.rows.count,
            "groups": renderState.groups.count,
        ])
        scrollDbg("rebuild branch=\(branch) events=\(events.count) rows=\(flow.rows.count) oldest=\(journal.oldestSeq ?? -1) hasMore=\(journal.hasMoreOlder ? 1 : 0)")
        dbg("rebuild: events=" + String(events.count) + " rows=" + String(flow.rows.count) + " hasMoreOlder=" + String(journal.hasMoreOlder) + " oldest=" + String(journal.oldestSeq ?? -1) + " pendingEchoes=" + String(pendingUserEchoes.count) + (retiredEchoes > 0 ? " retired=" + String(retiredEchoes) : "") + (flow.isRunning ? " running" : " idle"))
        syncFillDiagnostics()
        title = journal.title
        permissionsValue = journal.permissionsValue
        todos = journal.todos
        planActive = journal.plan?["active"]?.boolValue ?? false
        let wasRunning = lastKnownRunning
        isRunning = flow.isRunning
        lastKnownRunning = isRunning
        publishLiveStreamText(flush: true)
        approvalPolicy = journal.events.last(where: { $0.type == "approval/policy" })?.data?["policy"]?.stringValue
        sandboxMode = journal.events.last(where: { $0.type == "sandbox/mode" })?.data?["mode"]?.stringValue
 // One parse feeds both surfaces: the strip/catalog display the durable
 // intent (`next`), and the permission sheet shows the same model id (it
 // used to read the lagging `lastUsed` only).
        let liveModelSelection = ModelSelection(projection: journal.modelSelection)
        modelSelection = liveModelSelection
        modelSelectionText = liveModelSelection?.model
        refreshModelCatalogForLiveSelectionIfNeeded()
        applyUserQuestionProjection(journal.userQuestions)
        projectionSubagents = (journal.subagentCatalog ?? []).compactMap(SubagentCatalogEntry.init(json:))
        subagentCatalog = SubagentCatalogMerge.merge(
            projection: projectionSubagents,
            discovered: discoveredSubagents
        )
        let catalogIds = subagentCatalog.map(\.id)
        if subagentContext == nil, !catalogIds.isEmpty, catalogIds != lastSubagentCatalogIds {
            lastSubagentCatalogIds = catalogIds
            Task { [weak self] in
                await self?.refreshSubagentRuntime()
            }
        }
 // #1/#2: exact 取数只在空闲态发起（方法内部 guard!isRunning）。running
 // 期间的每次 publish 都不发请求；turn/end 后的重建（wasRunning →!isRunning）
 // 是第一次放行点，卡片也只在此时开始存在。reset hooks 负责空闲态重试。
        requestFileChangeSummariesIfNeeded()
 // v5.4 queue: a finished turn automatically releases the oldest queued
 // prompt with mode=queue; the rest keep waiting for the next turn/end.
        if SessionQueuePolicy.shouldFlush(wasRunning: wasRunning, isRunning: isRunning, queuedCount: queuedPrompts.count) {
            flushNextQueuedPrompt()
        }
        if pendingHistoryBatch {
            pendingHistoryBatch = false
            historyBatchToken &+= 1
        }
        syncFillDiagnostics()
 // 自愈入口：每次 derived 发布（snapshot / 事件 / 历史批）都检查一次，
 // 冷却约束保证不会演变成高频重启。
        checkHistoryFillWatchdog()
 // 协议 v1 7 段埋点：rows/events/oldestSeq 随派生发布刷新（gate 外零成本）。
        refreshProjV1Metrics()
 // M2b-2c: if the detail is already on screen (cache or live snapshot), this
 // is the first visible content.
        maybeMarkDetailFirstFrame()
    }

 // MARK: - Session-list derived refresh (v5.4 task-13 / v5.5 §14.5)

 /// One `session/list` read that refreshes everything derived from the list:
 /// - v5.5 §14.5: the context window of **this** session (normal detail or
 /// subagent detail — a subagent child is listed under its own child id, so
 /// `sessionId` matches both);
 /// - v5.4 task-13: child `subagentRuntimes` for a parent detail with a catalog.
 ///
 /// Callers must debounce/poll: the activity trigger is a trailing ≥2s debounce
 /// and the detail view's tick is 8s, so this is never a per-frame request.
 /// A refresh that cannot read the list keeps the last known value.
    func refreshSessionListDerived(pendingApprovalAgentIds: Set<String> = []) async {
        guard let link else {
            subagentRuntimes = [:]
            return
        }
        guard let sessions = try? await link.listSessions() else { return }
        contextPressure = ContextPressureResolver.refreshValue(
            current: contextPressure,
            sessionId: sessionId,
            sessions: sessions
        )
        guard subagentContext == nil else {
            subagentRuntimes = [:]
            return
        }
 // v0.2.0 live discovery: the `subagentCatalog` projection only ships with a
 // journal snapshot, so a child that starts while this detail is open would
 // otherwise stay invisible until a reopen. `session/list` (already fetched)
 // carries the same children — merge them in so the capsule/beam follows
 // reality within one activity debounce.
        let discovered = SubagentCatalogMerge.discovered(
            sessions: sessions,
            parentSessionId: sessionId
        )
        if discovered != discoveredSubagents {
            discoveredSubagents = discovered
            let merged = SubagentCatalogMerge.merge(
                projection: projectionSubagents,
                discovered: discovered
            )
            if merged != subagentCatalog {
                subagentCatalog = merged
            }
        }
        guard !subagentCatalog.isEmpty else {
            subagentRuntimes = [:]
            return
        }
        subagentRuntimes = SubagentRuntimeBuilder.make(
            catalog: subagentCatalog,
            sessions: sessions,
            pendingApprovalAgentIds: pendingApprovalAgentIds
        )
    }

 /// v5.4 compatibility wrapper: existing call sites keep their signature and
 /// the legacy gating (only a parent detail with a catalog issues the request;
 /// the detail view's 8s tick therefore stays network-free for other sessions).
 /// The v5.5 context window for those sessions arrives through the activity
 /// debounce below, whose first frame already comes from the snapshot.
    func refreshSubagentRuntime(pendingApprovalAgentIds: Set<String> = []) async {
        guard subagentContext == nil, !subagentCatalog.isEmpty else {
            subagentRuntimes = [:]
            return
        }
        await refreshSessionListDerived(pendingApprovalAgentIds: pendingApprovalAgentIds)
    }

 /// Trailing ≥2s debounced refresh after relay / turn / assistant-attempt
 /// activity. v5.5: no longer gated on having a subagent catalog, so subagent
 /// details and plain main sessions refresh their context window too.
    private func scheduleSubagentRefreshFromActivity() {
        subagentDebounceTask?.cancel()
        subagentDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.refreshSessionListDerived()
        }
    }

 // MARK: - Intents

 /// Unified composer send (v5.4): while a turn runs the message joins the
 /// client-side queue; when idle it is sent immediately with `mode=queue`.
 ///
 /// R2 (design 2.4): the 500 ms debounce behind the draft store. A failed
 /// write keeps the in-memory state (the store retries on the next save) —
 /// typing is never blocked by disk IO (failure mode matrix).
    private func startDraftPersistence(sessionId: String) {
        draftPersistCancellable = $draft
            .dropFirst()
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self else { return }
                DraftStore.shared.save(text, for: sessionId)
                self.onDraftPersisted?()
            }
    }

 /// Called after a debounced draft save so surfaces (workspace list blank
 /// card) can refresh their preview lazily.
    var onDraftPersisted: (() -> Void)?

 /// R2 (design 2.4): immediate persist (session view disappear, scene
 /// backgrounding). Empty text removes the draft file entirely.
    func flushDraft() {
        DraftStore.shared.save(draft, for: sessionId)
    }

 /// M2a fix: never dead-end on transport state. If the link is reconnecting or
 /// offline the prompt is queued locally (with feedback) and flushed as soon as
 /// the next connected phase arrives — the button used to be disabled/greyed
 /// out in that window, which users read as "无法发送".
    func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        draft = ""
 // R2 (design 2.4): sent (or queued — the send intent is final) means the
 // draft is gone; delete immediately instead of waiting for the debounce.
        DraftStore.shared.remove(for: sessionId)
        SendMetrics.begin()
        let connected = link?.phase.isConnected ?? false
        followSentCount += 1
        refreshFollowProbe()
        if isRunning || !connected {
            queuedPrompts.enqueue(text: text)
            SendMetrics.markQueued()
            sendMetricsValue = SendMetrics.valueString
 // M2a UX: make the "queued" outcome perceptible (the user used to read
 // the silent queue / grey button as a send failure).
            #if canImport(UIKit)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            maybeFlushQueued()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let sent = await sendPrompt(text: text, mode: "queue")
            if !sent {
 // Transport hiccup: keep the text (queue + offline banner) instead
 // of silently dropping it.
                queuedPrompts.enqueue(text: text)
            }
        }
    }

 /// Send queued prompts automatically once the link is connected and idle
 /// (offline queue after a reconnect, or the running -> idle turn transition).
    private func maybeFlushQueued() {
        guard let link, link.phase.isConnected, !isRunning, !sending, !queuedPrompts.isEmpty else { return }
        flushNextQueuedPrompt()
    }

 /// Queue bar tap: release the oldest queued prompt immediately as `steer`.
    func steerFirstQueued() {
        guard let link, link.phase.isConnected, !sending, let prompt = queuedPrompts.takeFirst() else { return }
        Task { [weak self] in
            guard let self else { return }
            let sent = await self.sendPrompt(text: prompt.text, mode: "steer")
            if !sent { self.queuedPrompts.restore(prompt) }
        }
    }

 /// Turn/end flush: send the oldest queued prompt with `mode=queue`.
    private func flushNextQueuedPrompt() {
        guard !sending, let prompt = queuedPrompts.takeFirst() else { return }
        Task { [weak self] in
            guard let self else { return }
            let sent = await self.sendPrompt(text: prompt.text, mode: "queue")
            if !sent { self.queuedPrompts.restore(prompt) }
        }
    }

    @discardableResult
    private func sendPrompt(text: String, mode: String) async -> Bool {
        guard let link else { return false }
 // The prompt RPC id doubles as the optimistic-echo key: the host records
 // it on the durable message as `data.source.rpcId` (kind "user").
        let requestId = UUID().uuidString.lowercased()
        sending = true
        actionErrorText = nil
        defer { sending = false }
        do {
            if let context = subagentContext {
 // v5.4 task-13: continuable subagents accept subagents/prompt;
 // one-shot / external children are read-only from the phone.
                guard context.mode.isContinuable else {
                    actionErrorText = context.readOnlyReason ?? L10n.t("该子代理只读")
                    return false
                }
                _ = try await link.subagentsPrompt(
                    parentSessionId: context.parentSessionId,
                    childSessionId: context.childSessionId,
                    delivery: mode == "steer" ? "steer" : "queue",
                    text: text
                )
            } else {
                _ = try await link.unary("session/prompt", args: [
                    "request": .object([
                        "requestId": .string(requestId),
                        "sessionId": .string(sessionId),
                        "mode": .string(mode),
                        "content": .array([
                            .object(["type": .string("text"), "text": .string(text)]),
                        ]),
                        "clientTimeZone": .string(TimeZone.current.identifier),
                    ]),
                ])
            }
            isRunning = true
            lastKnownRunning = true
 // Round2 §3: the host accepted the prompt, but `user/message` is only
 // durable once the running turn claims its inbox (steer: next step).
 // Paint the bubble now; `rebuildRows` retires it by rpcId later.
            if subagentContext == nil {
                recordPendingUserEcho(requestId: requestId, text: text, mode: mode)
            }
            SendMetrics.markAccepted()
            sendMetricsValue = SendMetrics.valueString
            return true
        } catch {
            SendMetrics.markFailed()
            sendMetricsValue = SendMetrics.valueString
            actionErrorText = NetworkErrorInterpreter.message(for: error)
            return false
        }
    }

 // MARK: - Optimistic user echo (round2 §3, task-2)

 /// Paints a prompt immediately instead of waiting for the host's durable
 /// `user/message`. Failure paths never record (the caller keeps the existing
 /// error toast / queue restore), so a failed send leaves no ghost bubble.
    private func recordPendingUserEcho(requestId: String, text: String, mode: String) {
        let now = Self.epochMilliseconds()
        pendingUserEchoes.record(SessionRowBuilder.PendingUserEcho(
            requestId: requestId,
            text: text,
            images: [],
            sentAt: now,
            mode: mode
        ))
        dbg("pending echo recorded: " + requestId + " mode=" + mode)
 // Race guard: a fast idle followup can materialize the durable event before
 // this response is processed — retire the echo before it is ever painted.
        pendingUserEchoes.reconcile(events: journal.events)
        repaintPendingUserEchoes()
        schedulePendingEchoStaleRefresh()
    }

 /// Repaint the optimistic tail rows in place. Deliberately NOT a full
 /// `rebuildRows()`: that would recompute `isRunning` from the journal and
 /// could briefly report idle between `session/prompt` and `turn/start`
 /// (queue-flush side effects). A pending row only ever needs appending.
    private func repaintPendingUserEchoes() {
 // Repaint only the optimistic tail rows through the incremental state so
 // flowGroups stays in sync with flow.rows (the view reads flowGroups).
        renderState.repaintPendingEchoes(
            pendingUserEchoes.echoes,
            nowMs: Self.epochMilliseconds()
        )
        flow = renderState.flow
        flowGroups = renderState.groups
    }

 /// `mode:"steer"` can legitimately wait minutes for the running turn's next
 /// step. The bubble is kept until the durable event retires it, but the
 /// "发送中…" marker must not hang forever: this one-shot wakeup repaints the
 /// rows when the oldest echo's indicator expires (works with no event traffic).
    private func schedulePendingEchoStaleRefresh() {
        pendingEchoStaleTask?.cancel()
        let now = Self.epochMilliseconds()
        guard let deadline = pendingUserEchoes.nextSendingIndicatorDeadline(nowMs: now) else {
            pendingEchoStaleTask = nil
            return
        }
        let delayMs = max(0, deadline - now)
        pendingEchoStaleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingEchoStaleTask = nil
            guard !self.pendingUserEchoes.isEmpty else { return }
            self.dbg("pending echo indicator expired; repaint")
            self.repaintPendingUserEchoes()
 // Later echoes may still be inside their own window.
            self.schedulePendingEchoStaleRefresh()
        }
    }

    private static func epochMilliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    func abort() async {
        guard let link else { return }
        actionErrorText = nil
        do {
            if let context = subagentContext {
 // v5.4 task-13: interrupt a child session from its parent.
                _ = try await link.subagentsInterruptByParent(
                    parentSessionId: context.parentSessionId,
                    childSessionId: context.childSessionId
                )
            } else {
                _ = try await link.unary("session/cancel", args: [
                    "request": .object(["sessionId": .string(sessionId)]),
                ])
            }
 // T10: the aborted turn's pending live question can no longer be
 // answered; clear the card without waiting for a $events cancel frame.
            dismissLiveUserQuestionsForAbortedTurn()
        } catch {
            actionErrorText = NetworkErrorInterpreter.message(for: error)
        }
    }

    func respond(approval: ApprovalWaterfall, outcome: ApprovalOutcome) async {
        guard let link else { return }
        actionErrorText = nil
        do {
            try await link.respondApproval(approval, outcome: outcome)
        } catch {
            actionErrorText = NetworkErrorInterpreter.message(for: error)
        }
    }

 // MARK: - Session permission preset (M5)

 /// Lazily loads the selectable preset catalog. Called when the permission sheet
 /// opens; `force` re-fetches after a failure (the sheet's retry affordance).
 /// A successful load is cached for the lifetime of this detail; a failure is
 /// not, so re-opening the sheet retries.
    func loadPermissionCatalogIfNeeded(force: Bool = false) async {
        if !force, permissionCatalogLoaded { return }
        guard !permissionCatalogLoading else { return }
        permissionCatalogLoading = true
        defer { permissionCatalogLoading = false }
        do {
            let catalog = try await fetchPermissionCatalog()
            presetOptions = catalog.options
            if let defaultPreset = catalog.defaultPreset, !defaultPreset.isEmpty {
                presetDefault = defaultPreset
            }
            permissionCatalogLoaded = true
            permissionSwitchError = nil
        } catch {
            permissionCatalogLoaded = false
            permissionSwitchError = PermissionSwitchErrorText.message(for: error)
        }
    }

 /// Selects `value` as this session's permission preset.
 ///
 /// Success updates `permissionsValue` optimistically; the host then emits
 /// `permission/preset`, `approval/policy` and `sandbox/mode`, which
 /// `rebuildRows` re-syncs from the journal — so the strip and the sheet agree
 /// even when another client changes the preset meanwhile. Failure only fills
 /// `permissionSwitchError`; the previous preset stays selected.
    func switchPermissionPreset(_ value: String) async {
        guard !permissionSwitching else { return }
        permissionSwitching = true
        permissionSwitchError = nil
        defer { permissionSwitching = false }
        do {
            let update = try await submitPermission(preset: value)
            permissionsValue = update.preset.isEmpty ? value : update.preset
            if !update.catalog.options.isEmpty {
                presetOptions = update.catalog.options
                if let defaultPreset = update.catalog.defaultPreset, !defaultPreset.isEmpty {
                    presetDefault = defaultPreset
                }
                permissionCatalogLoaded = true
            }
        } catch {
            permissionSwitchError = PermissionSwitchErrorText.message(for: error)
        }
    }

 /// True when `value` is the selected preset: the session's current value, or
 /// the host default while `permissions.currentValue` has not landed yet.
    func isPermissionPresetSelected(_ value: String) -> Bool {
        (permissionsValue ?? presetDefault) == value
    }

    private func fetchPermissionCatalog() async throws -> PermissionPresetCatalog {
        if let permissionCatalogLoader { return try await permissionCatalogLoader() }
        guard let link else { throw LinkError.notConnected }
        return try await link.permissionPresetCatalog()
    }

    private func submitPermission(preset: String) async throws -> SessionPermissionUpdate {
        if let permissionSwitcher { return try await permissionSwitcher(preset) }
        guard let link else { throw LinkError.notConnected }
        return try await link.setSessionPermission(sessionId: sessionId, preset: preset)
    }

 // MARK: - Model selection (v0.2.0)

 /// Loads `session/modelCatalog` once per detail (failure keeps the entry
 /// retryable). Subagent sessions never load it.
    func loadModelCatalogIfNeeded(force: Bool = false) async {
        guard !isSubagentSession else { return }
        if !force, modelCatalogLoaded { return }
        guard !modelCatalogLoading else { return }
        modelCatalogLoadAttempted = true
        modelCatalogLoading = true
        defer { modelCatalogLoading = false }
        do {
            let catalog = try await fetchModelCatalog()
            modelCatalog = catalog
            modelCatalogLoaded = true
            modelCatalogErrorText = nil
        } catch {
            modelCatalogLoaded = false
            modelCatalogErrorText = NetworkErrorInterpreter.message(for: error)
        }
    }

 /// DEF-002：通知进详情时详情首帧可能早于链路恢复（锁屏恢复 / 冷启动 / 切网），
 /// 首载失败后没有重试，状态条只能显示「请选择模型」。链路恢复、回前台、首帧快照
 /// 到达时各补一次；`modelCatalogLoadAttempted`/`modelCatalogLoaded`/
 /// `modelCatalogLoading` 三重 guard 保证只补载失败过的目录，不会抢占正常入口。
    func retryModelCatalogIfNeeded(reason: String) {
        guard !isSubagentSession,
              modelCatalogLoadAttempted,
              !modelCatalogLoaded,
              !modelCatalogLoading else { return }
        dbg("model catalog retry: " + reason)
        Task { [weak self] in
            await self?.loadModelCatalogIfNeeded()
        }
    }

 /// A model switch made on the desktop arrives live as a `model/selection`
 /// event (patched into the projection by `SessionJournal`). When the cached
 /// catalog cannot name that route yet — a provider/model added after this
 /// detail loaded its catalog — the strip would fall back to "请选择模型", so
 /// refresh the catalog once per unknown selection. `modelCatalogUnknownSelection`
 /// makes that idempotent: repeated rebuilds for the same selection do not
 /// re-fetch, and a failing refresh cannot loop.
    private func refreshModelCatalogForLiveSelectionIfNeeded() {
        guard !isSubagentSession, modelCatalogLoaded, let selection = modelSelection else { return }
        guard let catalog = modelCatalog,
              catalog.model(provider: selection.provider, id: selection.model) == nil else {
            modelCatalogUnknownSelection = nil
            return
        }
        guard modelCatalogUnknownSelection != selection else { return }
        modelCatalogUnknownSelection = selection
        Task { [weak self] in
            await self?.loadModelCatalogIfNeeded(force: true)
        }
    }

 // MARK: - DD-05: 模型跟随兜底（旧 Host 不投递 `model/selection`）

 /// `model/selection` 事件处理：该 Host 会推送实时选择，记时间并停掉兜底重读。
    private func noteModelSelectionEvent() {
        lastModelSelectionEventAt = Date()
        stopModelRefollow()
    }

 /// 详情页可见且从未收到 `model/selection` 时，每 30s 重开一次 `session/follow`
 /// （首帧 snapshot 带回 `modelSelection` 投影），覆盖「停留在详情页、桌面端切换
 /// 模型」的旧 Host。收到首个事件 / 页面消失 / 链路断开即停。
    private func startModelRefollowIfNeeded() {
        guard modelRefollowTimer == nil, !isSubagentSession,
              lastModelSelectionEventAt == nil, detailOnScreen, !detailCovered,
              let link, link.phase.isConnected else { return }
        modelRefollowTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.detailOnScreen, !self.detailCovered,
                      self.lastModelSelectionEventAt == nil,
                      let link = self.link, link.phase.isConnected else {
                    self.stopModelRefollow()
                    return
                }
                self.reopenFollowForModelRefollow()
            }
        }
    }

    private func stopModelRefollow() {
        modelRefollowTimer?.cancel()
        modelRefollowTimer = nil
    }

 /// 兜底重读：用重连同一条路径（`reopenStream()`）重开 `session/follow`——先取消
 /// 旧流与在飞历史补齐，再打开新订阅；快照到达后走既有 snapshot 替换路径。
    private func reopenFollowForModelRefollow() {
        guard detailOnScreen, !detailCovered, let link, link.phase.isConnected else {
            stopModelRefollow()
            return
        }
 // 空会话（骨架/空态由 isLoading 决定）保持原态，避免一次 loading 闪烁。
        let wasLoading = isLoading
        reopenStream()
        if rows.isEmpty, isLoading != wasLoading {
            isLoading = wasLoading
        }
    }

 /// Applies one model selection. The Host installs it for the next request
 /// boundary; a running step keeps its model (desktop parity). On success the
 /// local selection updates immediately so the strip/sheet agree; on failure
 /// the sheet stays open with the error and the previous selection survives.
    func selectModel(_ selection: ModelSelection) async {
        guard !isSubagentSession, !modelSelecting else { return }
        modelSelecting = true
        modelSelectionPending = selection
        modelSelectionErrorText = nil
        defer {
            modelSelecting = false
            modelSelectionPending = nil
        }
        do {
            let selected = try await submitModelSelection(selection)
            modelSelection = selected
            modelCatalogErrorText = nil
        } catch {
            modelSelectionErrorText = NetworkErrorInterpreter.message(for: error)
        }
    }

 /// Clears the sheet-local selection error (called when the sheet opens).
    func clearModelSelectionError() {
        modelSelectionErrorText = nil
    }

    private func fetchModelCatalog() async throws -> ModelCatalog {
        if let modelCatalogLoader { return try await modelCatalogLoader() }
        guard let link else { throw LinkError.notConnected }
        return try await link.modelCatalog()
    }

    private func submitModelSelection(_ selection: ModelSelection) async throws -> ModelSelection {
        if let modelSelector { return try await modelSelector(selection) }
        guard let link else { throw LinkError.notConnected }
        return try await link.selectModel(sessionId: sessionId, selection: selection)
    }

    #if DEBUG
 /// E2E screenshot hook: deterministic context-window percentage without a
 /// Host .
    func installE2EContextPreview(percent: Int) {
        let window = 1_000_000
        contextPressure = ContextPressureValue(
            projectedTokens: window * max(0, percent) / 100,
            contextWindow: window
        )
    }

 /// E2E screenshot hook: deterministic catalog/selection without a Host.
 /// Gated by `DSHM_E2E=1` + `DSHM_E2E_MODEL=1` in SessionDetailView; no
 /// product behavior.
    func installE2EModelPreview() {
        guard !isSubagentSession else { return }
        modelCatalog = ModelCatalog(
            defaultSelection: .init(provider: "deepseek-official", model: "deepseek-flash", reasoningEffort: "high"),
            routableProviders: ["deepseek-official"],
            groups: [
                .init(id: "deepseek-account", name: L10n.t("DeepSeek 账号"), models: [
                    .init(id: "deepseek-v3", name: "deepseek-v3", description: nil, reasoning: .init(
                        efforts: [
                            .init(id: "medium", name: "medium", description: nil),
                            .init(id: "high", name: "high", description: nil),
                        ],
                        defaultEffort: "high"
                    )),
                ]),
                .init(id: "deepseek-official", name: "DeepSeek", models: [
                    .init(id: "deepseek-flash", name: "deepseek-flash", description: nil, reasoning: .init(
                        efforts: [
                            .init(id: "low", name: "low", description: nil),
                            .init(id: "high", name: "high", description: nil),
                            .init(id: "max", name: "max", description: nil),
                        ],
                        defaultEffort: "high"
                    )),
                    .init(id: "deepseek-pro", name: "deepseek-pro", description: nil, reasoning: .init(
                        efforts: [
                            .init(id: "medium", name: "medium", description: nil),
                            .init(id: "high", name: "high", description: nil),
                        ],
                        defaultEffort: "medium"
                    )),
                ]),
            ],
            failures: []
        )
        modelCatalogLoaded = true
        modelCatalogLoading = false
        modelCatalogErrorText = nil
        modelSelectionErrorText = nil
        modelSelection = ModelSelection(
            provider: "deepseek-official",
            model: "deepseek-flash",
            reasoningEffort: "high"
        )
    }

 // MARK: - task-4 DEBUG-only E2E seam: 跨端「本轮文件变更」口径

 /// E2E seam：注入一份 exact `/api/changes.summary`，让真机/模拟器在不依赖
 /// 「Host 仍持有该轮 summary」的情况下验证跨端口径——卡片标题用 Host 的
 /// `total`(50)，sheet 列表用 `files.length`(18)，二者刻意不等。
 ///
 /// 三重门（Release 不编译、无产品行为）：
 /// - DEBUG 编译；
 /// - `DSHM_E2E=1`（SessionDetailView 只在 `app.isE2EMode` 时调用本方法，
 /// 方法内再校验一次，避免误触发）；
 /// - `DSHM_E2E_CHANGES_SUMMARY` = `ChangesSummaryValue` JSON，例如
 /// `{"files":[{"path":"a.swift"},…],"total":50,"added":123,"deleted":45}`。
 ///
 /// 与真实 exact fetch 共用 `TurnFileChanges.exact`，所以 title/added/deleted
 /// 口径与线上完全一致。
 /// The injected summary (not the mapped value): the card is read on every
 /// render, so mapping it lazily lets the seq follow the flow once the Host
 /// snapshot lands (the seam runs before the snapshot on launch).
    private var e2eFileChangesSummary: ChangesSummaryValue?

    func installE2EChangesSummaryPreviewIfRequested() {
        guard ProcessInfo.processInfo.environment["DSHM_E2E"] == "1" else { return }
        guard let raw = ProcessInfo.processInfo.environment["DSHM_E2E_CHANGES_SUMMARY"] else { return }
        installE2EChangesSummaryPreview(json: raw)
    }

 /// Same injection path as installE2EChangesSummaryPreviewIfRequested, without
 /// the env gate so unit tests can prove the parsed summary drives the card
 /// (total!= files.count) without a launch environment.
    func installE2EChangesSummaryPreview(json: String) {
        guard e2eFileChangesSummary == nil else { return }
        let raw = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let summary = try? JSONDecoder().decode(ChangesSummaryValue.self, from: Data(raw.utf8)),
              !summary.files.isEmpty else { return }
        e2eFileChangesSummary = summary
    }

 /// E2E 合成 seq：`DSHM_E2E_CHANGES_SUMMARY` 在样本会话没有
 /// `latestFileChangeSeq`（idle 且窗口无 workspace/changes）时使用。
 /// 取值远大于任何真实 seq，只用于 DEBUG E2E 的卡片/弹层/文件对比展示。
    static let e2eSyntheticChangesSeq = Int.max / 4

 /// E2E seam：注入 `/api/changes.diff` 的返回值，供模拟器验证
 /// sheet → 文件对比（GitHub 风格 diff）链路，不依赖真实 Host 内存。
 ///
 /// 三重门（Release 不编译、无产品行为）：
 /// - DEBUG 编译；
 /// - `DSHM_E2E=1`（SessionDetailView 只在 `app.isE2EMode` 时调用本方法）；
 /// - `DSHM_E2E_CHANGES_DIFF` = 单个 `ChangesDiffValue` JSON（所有 index 同一份）
 /// 或 `ChangesDiffValue` 数组（按 file index 取，越界返回 nil）。
    private var e2eFileDiffs: [ChangesDiffValue]?
 /// 非数组形态：单个 diff 对所有 index 生效。
    private var e2eFileDiffForAllIndices: ChangesDiffValue?

    func installE2EChangesDiffPreviewIfRequested() {
        guard ProcessInfo.processInfo.environment["DSHM_E2E"] == "1" else { return }
        guard let raw = ProcessInfo.processInfo.environment["DSHM_E2E_CHANGES_DIFF"] else { return }
        installE2EChangesDiffPreview(json: raw)
    }

 /// Same injection path without the env gate so unit tests can prove the diff
 /// loader returns injected hunks (the sheet itself is UI-only).
    func installE2EChangesDiffPreview(json: String) {
        guard e2eFileDiffs == nil, e2eFileDiffForAllIndices == nil else { return }
        let raw = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return }
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([ChangesDiffValue].self, from: data) {
            guard !array.isEmpty else { return }
            e2eFileDiffs = array
        } else if let single = try? decoder.decode(ChangesDiffValue.self, from: data) {
            e2eFileDiffForAllIndices = single
        }
    }

 /// DEBUG E2E：`loadFileDiff` 的注入路径（数组按 index，单对象所有 index）。
    private func e2eInjectedFileDiff(index: Int) -> ChangesDiffValue? {
        if let e2eFileDiffs, e2eFileDiffs.indices.contains(index) {
            return e2eFileDiffs[index]
        }
        return e2eFileDiffForAllIndices
    }
    #endif

 // MARK: - User questions (task-2 / tech-design §14)

 /// Applies `projections.values.userQuestions` to the published state.
 /// Called from `rebuildRows` (snapshot) and testable in isolation.
    func applyUserQuestionProjection(_ value: JSONValue?) {
        projectionUserQuestions = UserQuestionsProjection.parse(value).active
        rebuildActiveUserQuestions()
    }

 /// True when `callId` was answered by this client and must stay hidden even
 /// if a stale snapshot/event replay or a stale `session/list` read brings it
 /// back (P0-1 / P1-1).
    func isUserQuestionAnsweredLocally(_ callId: String) -> Bool {
        locallyAnsweredCallIds.contains(callId)
    }

 /// Applies the live `$events` pending waterfalls (Combine subscription on
 /// `link.$pendingUserQuestions`). Live calls are the only source on builds
 /// whose projection stays empty (legacy/blocking ask_user_question schema);
 /// on the same `callId` the projection wins.
    func applyPendingUserQuestionWaterfalls(_ waterfalls: [UserQuestionWaterfall]) {
        liveUserQuestionWaterfalls = waterfalls.filter {
            $0.agentId == nil || $0.agentId == sessionId
        }
        rebuildActiveUserQuestions()
    }

 /// Merges the projection half and the live half into `activeUserQuestions`.
 /// A live call without `wait.callId` uses its `eventId` as stable identity.
    private func rebuildActiveUserQuestions() {
 // A call without usable questions cannot be answered (it would render an
 // empty card and submit an empty batch); hide it like an unparsable
 // entry, mirroring the P1-4 guard on live waterfalls.
        let projectionCalls = projectionUserQuestions.filter { !$0.questions.isEmpty }
        var seen = Set(projectionCalls.map(\.callId))
        var merged = projectionCalls
        for waterfall in liveUserQuestionWaterfalls
        where !dismissedLiveWaterfallEventIds.contains(waterfall.eventId) {
            let callId = waterfall.callId ?? waterfall.eventId
            guard !seen.contains(callId) else { continue }
            seen.insert(callId)
            merged.append(UserQuestionCall(callId: callId, state: .open, questions: waterfall.questions))
        }
        if !locallyAnsweredCallIds.isEmpty {
            merged.removeAll { locallyAnsweredCallIds.contains($0.callId) }
        }
        activeUserQuestions = merged
    }

 /// Path that `submitUserQuestionAnswers(callId:)` will take; internal so the
 /// open/live routing stays unit-testable without networking.
    func userQuestionSubmitPath(callId: String) -> UserQuestionSubmitPath {
        UserQuestionSubmitPlanner.path(
            for: activeUserQuestions.first { $0.callId == callId },
            pending: pendingUserQuestionWaterfallsForSubmit()
        )
    }

 /// Union of the cached live half and the link's authoritative pending list
 /// (deduplicated by `eventId`).
    private func pendingUserQuestionWaterfallsForSubmit() -> [UserQuestionWaterfall] {
        var result = liveUserQuestionWaterfalls
        if let link {
            for waterfall in link.pendingUserQuestionWaterfalls(forSession: sessionId)
            where !result.contains(where: { $0.eventId == waterfall.eventId }) {
                result.append(waterfall)
            }
        }
        return result
    }

 /// Re-reads this session's `userQuestions.active` from `session/list`
 /// (lighter than reopening `session/follow`) and republishes it.
 ///
 /// When `callId` is given, retries briefly until the answered call is gone
 /// from the refreshed projection (guards against a stale list read).
    func refreshUserQuestions(afterAnswering callId: String? = nil) async {
        guard let link else { return }
        var attempt = 0
        while attempt < 3 {
            guard let sessions = try? await link.listSessions() else { return }
            guard let item = sessions.first(where: { $0.sessionId == sessionId }) else { return }
            projectionUserQuestions = item.activeUserQuestions
            rebuildActiveUserQuestions()
            guard let callId, activeUserQuestions.contains(where: { $0.callId == callId }) else { return }
            attempt += 1
            if attempt < 3 { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
    }

 /// Answers one pending user-question call. Path selection depends on the
 /// projection state: `continued` → unary `userQuestions/answer`;
 /// `open` → live `$events/result` waterfall (only if this client holds the
 /// live request), otherwise `UserQuestionSubmitError.noLiveRequest`.
 ///
 /// The answer always refreshes `activeUserQuestions` so the card disappears
 /// (write-back), and `REPLY_QUEUED` is reported as `.queued` instead of an
 /// error. Other errors are thrown to the UI (show NetworkErrorInterpreter).
    @discardableResult
    func submitUserQuestionAnswers(
        callId: String,
        answers: [UserQuestionAnswer]
    ) async throws -> UserQuestionSubmitOutcome {
 // Duplicate/concurrent guard (T10): reject a second submit for the same
 // call while the first is in flight instead of sending twice.
        guard userQuestionSubmitGate.begin(callId) else {
            throw UserQuestionSubmitError.alreadySubmitting(callId)
        }
        defer { userQuestionSubmitGate.end(callId) }
        let path = userQuestionSubmitPath(callId: callId)
        switch path {
        case .callNotFound:
            throw UserQuestionSubmitError.callNotFound(callId)
        case .noLiveRequest:
            throw UserQuestionSubmitError.noLiveRequest
        case .unsupportedState(let raw):
            throw UserQuestionSubmitError.unsupportedState(raw)
        case .unary, .live:
            break
        }
        guard let link else { throw LinkError.notConnected }
        switch path {
        case .unary:
            do {
                let accepted = try await link.answerUserQuestions(
                    sessionId: sessionId,
                    callId: callId,
                    answers: answers
                )
                let outcome = UserQuestionSubmitPlanner.outcome(accepted: accepted)
                markUserQuestionAnsweredLocally(callId: callId)
                await refreshUserQuestions(afterAnswering: callId)
                return outcome
            } catch {
                if let outcome = UserQuestionSubmitPlanner.outcome(for: error) {
                    markUserQuestionAnsweredLocally(callId: callId)
                    await refreshUserQuestions(afterAnswering: callId)
                    return outcome
                }
                throw error
            }
        case .live(let eventId):
            try await link.answerUserQuestionsLive(eventId: eventId, answers: answers)
            markUserQuestionAnsweredLocally(callId: callId)
            await refreshUserQuestions(afterAnswering: callId)
            return .answeredViaLiveEvents
        case .callNotFound, .noLiveRequest, .unsupportedState:
 // Validated above; kept for exhaustiveness.
            throw UserQuestionSubmitError.callNotFound(callId)
        }
    }

 /// Skips every question of one call (`selected: []`, protocol §3.7.2).
    @discardableResult
    func skipUserQuestion(callId: String) async throws -> UserQuestionSubmitOutcome {
        guard let call = activeUserQuestions.first(where: { $0.callId == callId }) else {
            throw UserQuestionSubmitError.callNotFound(callId)
        }
        return try await submitUserQuestionAnswers(
            callId: callId,
            answers: UserQuestionSubmitPlanner.skipAnswers(for: call)
        )
    }

 /// T10: aborting the turn makes any still-pending live question of this
 /// session unanswerable (the legacy blocking ask has no timeout, and the
 /// Host may not send a `$events` cancel frame). Dismiss those cards locally;
 /// a later cancel frame or projection refresh stays consistent because the
 /// dismissed event ids are never shown again.
    func dismissLiveUserQuestionsForAbortedTurn() {
        guard !liveUserQuestionWaterfalls.isEmpty else { return }
        dismissedLiveWaterfallEventIds.formUnion(liveUserQuestionWaterfalls.map(\.eventId))
        liveUserQuestionWaterfalls = []
        rebuildActiveUserQuestions()
    }

 /// Optimistic write-back: the answered call disappears immediately (from
 /// both the projection half and the live half); the following
 /// `session/list` / `$events` refresh corrects the truth.
    func markUserQuestionAnsweredLocally(callId: String) {
 // Suppress the call until the Host's projection stops listing it; this
 // is what keeps a replayed stale snapshot / event rebuild from re-adding
 // an already answered card (P0-1, P1-1).
        locallyAnsweredCallIds.insert(callId)
        projectionUserQuestions.removeAll { $0.callId == callId }
        liveUserQuestionWaterfalls.removeAll { ($0.callId ?? $0.eventId) == callId }
        rebuildActiveUserQuestions()
    }

    func toolCall(callId: String?) -> ToolCallItem? {
        SessionRowBuilder.findToolCall(in: rows, callId: callId)
    }

 // MARK: - File changes (exact-fetch §3.9, meta.diffs fallback)

 /// 最新一轮合并后的文件变更视图（卡片/弹层的唯一数据源）。
 ///
 /// 设计决策后的口径（#1 只在空闲存在 / #2 永不转圈）：
 /// - **主会话执行任务期间（`isRunning`）不提供数据**：窗口起点晚于本轮
 /// `turn/start` 时 `latestFileChangeSeq` 可能是上一轮残留的 seq
 /// （SessionRowBuilder.replay 的 Int.min 分支），这里兜底，running 中不展示；
 /// - **永不 loading**：内存 exact → 磁盘缓存 exact → meta.diffs 聚合，有什么
 /// 先显示什么；精确数据到达后原地替换，不出现「读取中/转圈」；
 /// - 两者都没有时返回 nil（宁可不显示卡片，也不显示空数字）。
    var latestTurnFileChanges: TurnFileChanges? {
 // #1: 主会话执行任务期间完全没有卡片。
        guard !isRunning else { return nil }
        #if DEBUG
 // E2E seam (installE2EChangesSummaryPreviewIfRequested): a synthetic exact
 // summary wins so a simulator can verify the cross-end title口径 without a
 // Host that still holds the summary. Without a real seq (idle session with no
 // workspace/changes event) a synthetic seq keeps the sheet/diff path usable.
 // Release builds never compile this.
        if let summary = e2eFileChangesSummary {
            return .exact(from: summary, seq: flow.latestFileChangeSeq ?? Self.e2eSyntheticChangesSeq)
        }
        #endif
        let seq = flow.latestFileChangeSeq
        return Self.resolveLatestTurnFileChanges(
            seq: seq,
            memorySummary: seq.flatMap { fileChangeSummaries[$0] },
            cachedSummary: seq.flatMap { cachedFileChangeSummary(seq: $0) },
            fallback: flow.latestFileChanges
        )
    }

 /// 卡片数据源的纯函数口径（#2）：内存 exact → 磁盘缓存 exact → meta.diffs
 /// 聚合。任何分支都不产生 loading 态；精确数据未就绪时先返回聚合数字。
 /// - Parameters:
 /// - seq: 最新一轮 `workspace/changes` 的 seq（exact 取数 key）
 /// - memorySummary: 本次进程内成功取到的 exact
 /// - cachedSummary: 上次运行落盘的 exact（Host 重启 404 后仍显示精确数字）
 /// - fallback: 工具结果 meta.diffs 的客户端聚合
    static func resolveLatestTurnFileChanges(
        seq: Int?,
        memorySummary: ChangesSummaryValue?,
        cachedSummary: ChangesSummaryValue?,
        fallback: FileChangeSummary?
    ) -> TurnFileChanges? {
        if let seq, let memorySummary { return .exact(from: memorySummary, seq: seq) }
        if let seq, let cachedSummary { return .exact(from: cachedSummary, seq: seq) }
        guard let fallback else { return nil }
        return TurnFileChanges(
            source: .metaDiffsFallback,
            files: fallback.files.map {
                ChangesSummaryValue.File(
                    path: $0,
                    display: ($0 as NSString).lastPathComponent,
                    added: nil,
                    deleted: nil
                )
            },
            added: fallback.additions,
            deleted: fallback.deletions,
            seq: seq
        )
    }

 /// 懒加载本会话的磁盘 exact 缓存（首次渲染读一次 UserDefaults，之后纯内存）。
    private func cachedFileChangeSummary(seq: Int) -> ChangesSummaryValue? {
        if loadedFileChangesSummaryCache == nil {
            loadedFileChangesSummaryCache = fileChangesSummaryCache.load(sessionId: sessionId)
        }
        return loadedFileChangesSummaryCache?[seq]
    }

 /// 成功取数后写穿磁盘缓存（写失败不影响 UI，下一次仍会重新取）。
    private func persistFileChangeSummary(_ summary: ChangesSummaryValue, seq: Int) {
        fileChangesSummaryCache.save(summary, sessionId: sessionId, seq: seq)
        loadedFileChangesSummaryCache?[seq] = summary
    }

 /// 诊断用：exact 取数是否仍在重试/等待中。**UI 不再消费**（#2 无 loading 态）。
    var fileChangesExactFetchPending: Bool {
        guard let seq = flow.latestFileChangeSeq else { return false }
        return isFileChangeFetchUnsettled(seq)
    }

 /// No summary yet and not a terminal 404 → the exact fetch is in flight or about
 /// to be requested. **诊断用**： 起卡片/弹层不再用它表达 loading
 /// （#2 永不转圈），UI 只按 resolveLatestTurnFileChanges 的口径显示数字。
    private func isFileChangeFetchUnsettled(_ seq: Int) -> Bool {
        if fileChangeFetch.isLoading(seq) { return true }
        return !fileChangeFetch.isTerminal(seq) && !requestedFileChangeSeqs.contains(seq)
    }

 /// Requests the exact-fetch summary of the newest turn's workspace/changes
 /// event. Only a real 404 is terminal; everything else retries 1/2/4 s and is
 /// re-armed by every lifecycle reset (network / foreground / reconnect / reopen).
 ///
 /// #1 取数时机：**主会话执行任务期间绝不发请求**。
 /// 本方法在每个 journal publish 后都会被调用，running 期间直接返回；turn/end
 /// 之后的那次重建是第一次放行点（卡片也只在此时开始存在）。
    private func requestFileChangeSummariesIfNeeded() {
        guard !isRunning else { return }
        guard let seq = flow.latestFileChangeSeq else { return }
        guard fileChangeSummaries[seq] == nil else { return }
        guard !fileChangeFetch.isTerminal(seq) else { return }
        guard !requestedFileChangeSeqs.contains(seq) else { return }
        requestedFileChangeSeqs.insert(seq)
        ChangesDebugLog.log("request seq=\(seq) networkGen=\(NetworkPathMonitor.shared.changeGeneration) prefersRelay=\(NetworkPathMonitor.shared.prefersRelay ? 1 : 0) fallbackFiles=\(flow.latestFileChanges?.files.count ?? -1)")
        beginFileChangeSummaryFetch(seq: seq)
    }

 /// One attempt for `seq`; retries are scheduled by `scheduleFileChangeSummaryRetry`
 /// after `FileChangesFetchPolicy.decision`.
    private func beginFileChangeSummaryFetch(seq: Int) {
        guard let link else { return }
        fileChangeFetch.begin(seq: seq)
        let token = makeFileChangeFetchToken(seq: seq)
        let started = Date()
        Task { [weak self] in
            guard let self else { return }
            do {
                let summary = try await link.changesSummary(sessionId: self.sessionId, seq: seq)
                guard self.isCurrentFileChangeFetch(seq: seq, token: token), !Task.isCancelled else { return }
                self.fileChangeFetch.succeeded(seq: seq)
                self.fileChangeSummaries[seq] = summary
 // #2: 成功结果按 sessionId+seq 落盘——Host 重启/释放后 exact fetch
 // 会 404，下次打开仍应先显示精确数字而不是聚合数字。
                self.persistFileChangeSummary(summary, seq: seq)
                let added = summary.added ?? summary.files.reduce(0) { $0 + ($1.added ?? 0) }
                let deleted = summary.deleted ?? summary.files.reduce(0) { $0 + ($1.deleted ?? 0) }
                ChangesDebugLog.log("summary ok seq=\(seq) files=\(summary.files.count) added=\(added) deleted=\(deleted) ms=\(Self.millisSince(started))")
            } catch {
                guard self.isCurrentFileChangeFetch(seq: seq, token: token), !Task.isCancelled else { return }
                let retriesMade = self.fileChangeFetch.retriesMade(seq)
                let kind = FileChangesFetchPolicy.failureKind(for: error)
                let outcome = self.fileChangeFetch.failed(seq: seq, error: error)
                let fallback = self.flow.latestFileChanges
                let origin = link.credentials?.originURL?.absoluteString ?? "-"
                ChangesDebugLog.log("summary fail seq=\(seq) retriesMade=\(retriesMade) kind=\(kind) outcome=\(outcome) status=\(LinkService.httpStatus(of: error).map(String.init) ?? "-") err=\(Self.describeChangesError(error)) origin=\(origin) relay=\(NetworkPathMonitor.shared.prefersRelay ? 1 : 0) ms=\(Self.millisSince(started)) fallbackFiles=\(fallback?.files.count ?? -1) fallbackAdded=\(fallback?.additions ?? -1) fallbackDeleted=\(fallback?.deletions ?? -1)")
                switch outcome {
                case .scheduledRetry(let delay):
                    self.scheduleFileChangeSummaryRetry(seq: seq, delay: delay, token: token)
                case .failedPermanently, .failedTransiently:
                    break
                }
            }
        }
    }

    private func scheduleFileChangeSummaryRetry(seq: Int, delay: TimeInterval, token: Int) {
        fileChangeRetryTasks[seq]?.cancel()
        ChangesDebugLog.log("summary retry seq=\(seq) delayMs=\(Int(delay * 1000))")
        fileChangeRetryTasks[seq] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.isCurrentFileChangeFetch(seq: seq, token: token) else { return }
            self.fileChangeRetryTasks[seq] = nil
            self.beginFileChangeSummaryFetch(seq: seq)
        }
    }

    private func makeFileChangeFetchToken(seq: Int) -> Int {
        fileChangeFetchTokenValue += 1
        fileChangeFetchTokens[seq] = fileChangeFetchTokenValue
        return fileChangeFetchTokenValue
    }

    private func isCurrentFileChangeFetch(seq: Int, token: Int) -> Bool {
        fileChangeFetchTokens[seq] == token
    }

 /// Cancels timers + in-flight bookkeeping and re-arms the request. Called on
 /// network path change / foreground / reconnect (phase or generation) / detail
 /// (re)open / sheet open. Only a fresh 404 can pin the fallback again.
 /// - Parameter reason: included in the DSHM_CHANGESDBG=1 diagnostics.
    private func resetFileChangesExactFetch(reason: String) {
        let hadState = !requestedFileChangeSeqs.isEmpty
            || !fileChangeFetch.loadingSeqs.isEmpty
            || !fileChangeFetch.attempts.isEmpty
            || !fileChangeFetch.terminalSeqs.isEmpty
        for task in fileChangeRetryTasks.values { task.cancel() }
        fileChangeRetryTasks.removeAll()
        fileChangeFetchTokens.removeAll()
        fileChangeFetch.reset()
        requestedFileChangeSeqs.removeAll()
        if hadState {
            ChangesDebugLog.log("reset reason=\(reason) networkGen=\(NetworkPathMonitor.shared.changeGeneration) prefersRelay=\(NetworkPathMonitor.shared.prefersRelay ? 1 : 0)")
        }
        requestFileChangeSummariesIfNeeded()
    }

 /// Public hook for `FileChangesSheet.onAppear`: opening the detail sheet is an
 /// explicit request for the exact numbers, so re-arm a previously failed fetch
 /// instead of leaving the fallback pinned.
    func retryFileChangesExactFetchIfNeeded() {
        guard let seq = flow.latestFileChangeSeq else { return }
        guard fileChangeSummaries[seq] == nil else { return }
        guard !fileChangeFetch.isLoading(seq) else { return }
        resetFileChangesExactFetch(reason: "sheet-open")
    }

    private func checkFileChangeNetworkGeneration() {
        let generation = NetworkPathMonitor.shared.changeGeneration
        guard generation != lastFileChangeNetworkGeneration else { return }
        lastFileChangeNetworkGeneration = generation
        resetFileChangesExactFetch(reason: "network-path-change")
    }

    private static func millisSince(_ start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private static func describeChangesError(_ error: Error) -> String {
        if let linkError = error as? LinkError {
            return "LinkError(\(String(describing: linkError)))"
        }
        return "\(type(of: error)): \(String(describing: error))"
    }

    #if canImport(UIKit)
    private func installFileChangeForegroundObserver() {
        guard fileChangeForegroundObserver == nil else { return }
        fileChangeForegroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetFileChangesExactFetch(reason: "foreground")
            }
        }
    }

    private func removeFileChangeForegroundObserver() {
        if let observer = fileChangeForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        fileChangeForegroundObserver = nil
    }
    #endif

    private func cancelFileChangeFetchTasks() {
        for task in fileChangeRetryTasks.values { task.cancel() }
        fileChangeRetryTasks.removeAll()
    }

 /// Loads `/api/changes.diff` for one file in a turn's change set.
    func loadFileDiff(seq: Int, index: Int) async -> ChangesDiffValue? {
        #if DEBUG
 // E2E seam (installE2EChangesDiffPreviewIfRequested /...DiffPreview(json:)):
 // injected hunks win so the sheet → 文件对比 链路 can be verified on a
 // simulator without a Host holding the turn's diff.
        if let injected = e2eInjectedFileDiff(index: index) { return injected }
        #endif
        guard let link else { return nil }
        do {
            return try await link.changesDiff(sessionId: sessionId, seq: seq, index: index)
        } catch {
            actionErrorText = NetworkErrorInterpreter.message(for: error)
            return nil
        }
    }
}
