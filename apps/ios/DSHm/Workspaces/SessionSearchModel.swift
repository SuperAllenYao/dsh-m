import Combine
import Foundation

// MARK: - Wire types (session/searchStream)

/// Host `SessionSearchField`: the six hit fields the 0.4 search stream emits.
/// Any other raw value fails decoding (the frame is treated as damaged).
enum SearchField: String, Decodable, Equatable, Sendable, CaseIterable {
    case title
    case prompt
    case response
    case thinking
    case toolCall = "tool-call"
    case toolResult = "tool-result"

    /// zh-Hans key in Localizable.xcstrings (design/copy.md).
    var copyKey: String {
        switch self {
        case .title: return "标题"
        case .prompt: return "提问"
        case .response: return "回复"
        case .thinking: return "思考"
        case .toolCall: return "工具调用"
        case .toolResult: return "工具结果"
        }
    }
}

/// UTF-16 half-open `[start, end)` interval into `snippet` as provided by the host.
struct SearchHighlightSpan: Decodable, Equatable, Sendable {
    var start: Int
    var end: Int
}

/// One ranked search hit. `id` is the sessionId: results are deduplicated per session.
struct SearchResult: Decodable, Equatable, Sendable, Identifiable {
    var sessionId: String
    var title: String?
    var field: SearchField
    var snippet: String
    var highlights: [SearchHighlightSpan]

    var id: String { sessionId }

    var isTitleHit: Bool { field == .title }

    /// Normal (non-title) card title. Nil/empty renders the "Untitled session" placeholder.
    var cardTitle: String? {
        guard let title, !title.isEmpty else { return nil }
        return title
    }

    /// Title-hit card renders the host `snippet` as its title text (the host already cut the
    /// window, so the spans are valid on this text); `title` is only a fallback when snippet is empty.
    var titleHitText: String {
        if !snippet.isEmpty { return snippet }
        if let title, !title.isEmpty { return title }
        return ""
    }
}

struct SearchDone: Equatable, Sendable {
    var hasMore: Bool
    var available: Bool
    var complete: Bool
    var progress: SearchProgress?

    var progressState: String? { progress?.state }
}

struct SearchProgress: Decodable, Equatable, Sendable {
    var state: String?
}

/// Independent Decodable for the two host frames. Anything else (unknown type, unknown
/// field, missing required payload, nil value) throws so the current generation fails closed.
enum SearchFrame: Decodable, Equatable {
    case matches(items: [SearchResult])
    case done(SearchDone)

    private enum CodingKeys: String, CodingKey {
        case type
        case items
        case hasMore
        case available
        case complete
        case progress
    }

    private struct DonePayload: Decodable {
        var hasMore: Bool
        var available: Bool
        var complete: Bool
        var progress: SearchProgress?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "matches":
            let items = try container.decode([SearchResult].self, forKey: .items)
            self = .matches(items: items)
        case "done":
            let payload = try DonePayload(from: decoder)
            self = .done(SearchDone(
                hasMore: payload.hasMore,
                available: payload.available,
                complete: payload.complete,
                progress: payload.progress
            ))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "unknown session search frame type: \(type)"
            )
        }
    }
}

// MARK: - UTF-16 highlight validation / segmentation

/// Turns host `highlights` (UTF-16 `[start, end)` into `snippet`) into renderable segments.
/// Spans are the only source of truth: no client-side keyword matching. A span that is out of
/// range, reversed, overlapping, out of order, or splits a composed character (emoji / surrogate
/// pair) is dropped, and that text is rendered plainly.
enum SearchHighlighting {
    struct Segment: Equatable, Sendable {
        var text: String
        var highlighted: Bool
    }

    static func validatedSpans(_ spans: [SearchHighlightSpan], in text: String) -> [SearchHighlightSpan] {
        let length = text.utf16.count
        // UTF-16 offsets that fall on Character boundaries (never inside a surrogate pair
        // or a composed grapheme cluster). `Range(_:in:)` alone does not reject mid-surrogate
        // offsets, so validate the boundaries explicitly.
        var boundaries = Set<Int>()
        boundaries.reserveCapacity(length + 1)
        var index = text.startIndex
        while index < text.endIndex {
            boundaries.insert(index.utf16Offset(in: text))
            index = text.index(after: index)
        }
        boundaries.insert(length)

        var validated: [SearchHighlightSpan] = []
        var lastEnd = 0
        for span in spans {
            guard span.start >= 0,
                  span.end > span.start,
                  span.start >= lastEnd,
                  span.end <= length,
                  boundaries.contains(span.start),
                  boundaries.contains(span.end) else { continue }
            let nsRange = NSRange(location: span.start, length: span.end - span.start)
            guard Range(nsRange, in: text) != nil else { continue }
            validated.append(span)
            lastEnd = span.end
        }
        return validated
    }

    static func segments(in text: String, spans: [SearchHighlightSpan]) -> [Segment] {
        guard !text.isEmpty else { return [] }
        let valid = validatedSpans(spans, in: text)
        guard !valid.isEmpty else { return [Segment(text: text, highlighted: false)] }

        let nsText = text as NSString
        var segments: [Segment] = []
        var cursor = 0
        for span in valid {
            if span.start > cursor {
                let plain = nsText.substring(with: NSRange(location: cursor, length: span.start - cursor))
                if !plain.isEmpty { segments.append(Segment(text: plain, highlighted: false)) }
            }
            let highlighted = nsText.substring(with: NSRange(location: span.start, length: span.end - span.start))
            if !highlighted.isEmpty { segments.append(Segment(text: highlighted, highlighted: true)) }
            cursor = span.end
        }
        if cursor < nsText.length {
            let tail = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
            if !tail.isEmpty { segments.append(Segment(text: tail, highlighted: false)) }
        }
        return segments
    }
}

// MARK: - Clock / transport seams

@MainActor
protocol SessionSearchTimer: AnyObject {
    func cancel()
}

@MainActor
protocol SessionSearchClock {
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> SessionSearchTimer
}

/// Production clock: one main-actor `Task` per timer. Cancellation stops the pending action.
@MainActor
final class SystemSessionSearchClock: SessionSearchClock {
    private final class TaskTimer: SessionSearchTimer {
        private var task: Task<Void, Never>?
        init(_ task: Task<Void, Never>) { self.task = task }
        func cancel() {
            task?.cancel()
            task = nil
        }
    }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> SessionSearchTimer {
        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        let task = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            action()
        }
        return TaskTimer(task)
    }
}

/// The single transport seam the model needs: `LinkService.openStream`.
@MainActor
protocol SessionSearchTransport: AnyObject {
    func openStream(
        endpoint: String,
        args: [String: JSONValue],
        onItem: @escaping (JSONValue?) -> Void,
        onEnd: @escaping () -> Void,
        onError: @escaping (RemoteError) -> Void,
        onClose: @escaping (Int, String) -> Void
    ) throws -> RemoteStreamHandle
}

extension LinkService: SessionSearchTransport {}

// MARK: - Search model

/// App-level session search state machine (single source of truth for the search page).
///
/// - Owned by `AppModel` so pushing a session detail (or rebuilding the search view) never
///   drops the in-flight stream or results.
/// - All stream callbacks are serialized on the main actor and checked against the current
///   generation (and in-flight phase) before touching any state.
/// - Capability (`supportsSessionSearch`) is probed once per connected epoch with an empty
///   query; never persisted; reset immediately when the link leaves connected / changes Mac.
@MainActor
final class SessionSearchModel: ObservableObject {

    // MARK: Types

    enum Phase: Equatable {
        case idle
        case loading
        case streaming
        case done
        case failed
    }

    /// The primary content the search view shows, derived only from the model fields.
    enum PrimaryState: Equatable {
        case initial
        case loading
        case retryingResults
        case results
        case errorResults
        case errorEmpty
        case unavailable
        case incompleteEmpty
        case empty
    }

    struct SearchScrollAnchor: Equatable {
        /// Result card at the top of the viewport when the result was opened.
        var resultId: String
        /// Card top relative to the viewport top (negative when the card is partly scrolled past).
        var offset: Double
    }

    static let searchEndpoint = "session/searchStream"
    static let defaultDebounceInterval: TimeInterval = 0.3
    static let defaultFrameTimeout: TimeInterval = 10
    static let defaultProbeTimeout: TimeInterval = 5

    // MARK: Published state

    @Published private(set) var rawInput: String = ""
    @Published private(set) var query: String = ""
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var available: Bool = true
    @Published private(set) var complete: Bool = true
    @Published private(set) var hasMore: Bool = false
    @Published private(set) var retrying: Bool = false
    /// Host `done.progress.state` (diagnostic only; never shown as UI copy).
    @Published private(set) var progressState: String?
    /// Current Mac provides `session/searchStream`; false until the empty-query probe says yes.
    @Published private(set) var supportsSessionSearch: Bool = false
    /// Top visible result id + offset saved when opening a result; consumed on returning.
    @Published var resultScrollAnchor: SearchScrollAnchor?
    /// Monotonic serial bumped every time a result is opened (one anchor per open/return).
    /// Lets the view restore exactly once per return while reacting to both onChange/onAppear.
    private(set) var resultScrollAnchorSerial: UInt64 = 0

    /// Alias kept for call sites / tests that use the shorter name.
    var supportsSearch: Bool { supportsSessionSearch }

    // MARK: Internal state

    private(set) var generation: UInt64 = 0
    private(set) var streamHandle: RemoteStreamHandle?
    private(set) var debounceTask: SessionSearchTimer?
    private(set) var firstFrameTimer: SessionSearchTimer?
    private(set) var idleTimer: SessionSearchTimer?

    private let transport: SessionSearchTransport
    private let clock: SessionSearchClock
    let debounceInterval: TimeInterval
    let frameTimeout: TimeInterval
    let probeTimeout: TimeInterval

    /// Whether the current stream generation already produced its first frame.
    private var receivedFirstFrame = false
    /// Whether the current stream generation received at least one `matches` batch.
    private var receivedMatchesInGeneration = false
    /// True after a retry until the new generation's first `matches` replaces the old results.
    private var awaitingRetryReplacement = false

    // Link observation / capability probe state (in memory only).
    private var linkPhase: LinkService.Phase = .unpaired
    private var linkGeneration: Int = 0
    private var hasObservedLinkState = false
    private var probeConnectionGeneration: Int?
    private var probeToken: UInt64 = 0
    private var probeHandle: RemoteStreamHandle?
    private var probeTimer: SessionSearchTimer?

    // MARK: Init

    /// Production entry point (AppModel): system clock + default timings.
    convenience init(transport: SessionSearchTransport) {
        self.init(transport: transport, clock: SystemSessionSearchClock())
    }

    /// Production entry point with an injectable clock.
    convenience init(transport: SessionSearchTransport, clock: SessionSearchClock) {
        self.init(
            transport: transport,
            clock: clock,
            debounceInterval: Self.defaultDebounceInterval,
            frameTimeout: Self.defaultFrameTimeout,
            probeTimeout: Self.defaultProbeTimeout
        )
    }

    /// Fully injectable initializer (unit tests).
    init(
        transport: SessionSearchTransport,
        clock: SessionSearchClock,
        debounceInterval: TimeInterval,
        frameTimeout: TimeInterval,
        probeTimeout: TimeInterval
    ) {
        self.transport = transport
        self.clock = clock
        self.debounceInterval = debounceInterval
        self.frameTimeout = frameTimeout
        self.probeTimeout = probeTimeout
    }

    // MARK: Derived view state

    var isInFlight: Bool { phase == .loading || phase == .streaming }

    var primaryState: PrimaryState {
        switch phase {
        case .idle:
            return .initial
        case .loading:
            if results.isEmpty { return .loading }
            return .retryingResults
        case .streaming:
            return results.isEmpty ? .loading : .results
        case .failed:
            return results.isEmpty ? .errorEmpty : .errorResults
        case .done:
            if !available { return .unavailable }
            if results.isEmpty { return complete ? .empty : .incompleteEmpty }
            return .results
        }
    }

    /// Streaming footer: only while a stream is live and results are on screen.
    var showsStreamingFooter: Bool {
        phase == .streaming && !results.isEmpty
    }

    /// Incomplete banner above results (done + available + complete=false + results).
    var showsIncompleteBanner: Bool {
        phase == .done && available && !complete && !results.isEmpty
    }

    /// "Search was interrupted..." danger banner with Retry above retained results.
    var showsErrorResultsBanner: Bool {
        phase == .failed && !results.isEmpty
    }

    /// "Retrying..." warning banner while a retry keeps old results visible.
    var showsRetryingBanner: Bool {
        phase == .loading && retrying && !results.isEmpty
    }

    /// hasMore note below the last result (only on a completed, available, non-empty list).
    var showsHasMoreNote: Bool {
        phase == .done && available && hasMore && !results.isEmpty
    }

    // MARK: Input handling

    /// Updates the raw text field content and drives debounce/cancel/reset.
    func updateInput(_ text: String) {
        if rawInput == text { return }
        rawInput = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Only whitespace / cleared: cancel and return to the initial state, no request.
            if query.isEmpty, phase == .idle, results.isEmpty, streamHandle == nil, debounceTask == nil {
                return
            }
            cancelToIdle()
            return
        }
        if trimmed == query, phase != .idle {
            // Only surrounding whitespace changed: the keyword (and its results) stay current.
            return
        }
        startFreshSearch(trimmed, debounce: true)
    }

    /// Clear button: empties the field and returns to idle.
    func clearInput() {
        rawInput = ""
        if query.isEmpty, phase == .idle, results.isEmpty, streamHandle == nil, debounceTask == nil {
            return
        }
        cancelToIdle()
    }

    /// Keyboard search key: immediately (re)runs the trimmed keyword without waiting for debounce.
    func submit() {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if query.isEmpty, phase == .idle, results.isEmpty, streamHandle == nil, debounceTask == nil {
                return
            }
            cancelToIdle()
            return
        }
        startFreshSearch(trimmed, debounce: false)
    }

    /// Retry button (failed / incomplete-empty / unavailable): new generation, same query,
    /// old results stay visible until the retry's first new `matches` batch replaces them.
    func retry() {
        guard !query.isEmpty else { return }
        switch phase {
        case .failed:
            break
        case .done where results.isEmpty:
            break
        default:
            return
        }
        generation &+= 1
        let gen = generation
        cancelActiveStream()
        cancelAllTimers()
        retrying = true
        phase = .loading
        available = true
        complete = true
        hasMore = false
        progressState = nil
        receivedFirstFrame = false
        receivedMatchesInGeneration = false
        awaitingRetryReplacement = true
        launchStream(query: query, generation: gen)
    }

    /// Exit search / external navigation / profile change: cancel everything and drop the
    /// search state. Capability observation is independent of an open search page and is kept.
    func reset() {
        generation &+= 1
        cancelActiveStream()
        cancelAllTimers()
        rawInput = ""
        query = ""
        results = []
        phase = .idle
        retrying = false
        available = true
        complete = true
        hasMore = false
        progressState = nil
        resultScrollAnchor = nil
        receivedFirstFrame = false
        receivedMatchesInGeneration = false
        awaitingRetryReplacement = false
    }

    // MARK: Scroll anchor

    func recordResultScrollAnchor(resultId: String, offset: Double) {
        resultScrollAnchor = SearchScrollAnchor(resultId: resultId, offset: offset)
        resultScrollAnchorSerial &+= 1
    }

    /// Consumes the saved anchor when returning to the search page. Returns nil (meaning "top")
    /// when there is no anchor or its result no longer exists (e.g. replaced by a retry).
    @discardableResult
    func takeRestorableScrollAnchor() -> SearchScrollAnchor? {
        guard let anchor = resultScrollAnchor else { return nil }
        resultScrollAnchor = nil
        guard results.contains(where: { $0.sessionId == anchor.resultId }) else { return nil }
        return anchor
    }

    // MARK: Link state / capability probe

    /// Called by `AppModel` whenever `LinkService.phase` / `connectionGeneration` change.
    func handleLinkState(phase: LinkService.Phase, connectionGeneration: Int) {
        let previousPhase = linkPhase
        let previousGeneration = linkGeneration
        let connectionChanged = hasObservedLinkState && connectionGeneration != previousGeneration
        let enteredConnected = phase.isConnected
            && (connectionChanged || !previousPhase.isConnected || !hasObservedLinkState)

        linkPhase = phase
        linkGeneration = connectionGeneration
        hasObservedLinkState = true

        if !phase.isConnected || connectionChanged {
            invalidateCapability()
        }
        if isInFlight && (!phase.isConnected || connectionChanged) {
            // Leave connected / switch Mac while a search is in flight: fail immediately,
            // keep what already arrived, never wait for P1 resume / onClose, never auto-resend.
            failCurrent(generation: generation, cancelHandle: true, bumpGeneration: true)
        }
        if phase.isConnected, enteredConnected || probeConnectionGeneration != connectionGeneration {
            startCapabilityProbe()
        }
    }

    private func invalidateCapability() {
        probeToken &+= 1
        probeTimer?.cancel()
        probeTimer = nil
        probeHandle?.cancel()
        probeHandle = nil
        probeConnectionGeneration = nil
        if supportsSessionSearch { supportsSessionSearch = false }
    }

    private func startCapabilityProbe() {
        probeConnectionGeneration = linkGeneration
        probeToken &+= 1
        let token = probeToken
        let generation = linkGeneration
        probeTimer?.cancel()
        probeTimer = nil
        probeHandle?.cancel()
        probeHandle = nil

        let args: [String: JSONValue] = [
            "request": .object([
                "query": .string(""),
                "archived": .string("exclude"),
            ])
        ]
        let opened: RemoteStreamHandle
        do {
            opened = try transport.openStream(
                endpoint: Self.searchEndpoint,
                args: args,
                onItem: { [weak self] _ in self?.handleProbeItem(token: token, generation: generation) },
                onEnd: { [weak self] in self?.handleProbeEnd(token: token, generation: generation) },
                onError: { [weak self] error in
                    self?.handleProbeError(error, token: token, generation: generation)
                },
                onClose: { [weak self] _, _ in
                    self?.handleProbeClose(token: token, generation: generation)
                }
            )
        } catch {
            // Could not even open: unknown failure, fail closed; next connected epoch retries.
            if isProbeCurrent(token: token, generation: generation) {
                finishCapabilityProbe(supported: false)
            }
            return
        }
        if token != probeToken || !isProbeCurrent(token: token, generation: generation) {
            // A callback already resolved the probe synchronously while `openStream` returned.
            opened.cancel()
            return
        }
        probeHandle = opened
        probeTimer = clock.schedule(after: probeTimeout) { [weak self] in
            self?.handleProbeTimeout(token: token, generation: generation)
        }
    }

    private func isProbeCurrent(token: UInt64, generation: Int) -> Bool {
        token == probeToken
            && generation == linkGeneration
            && linkPhase.isConnected
            && probeConnectionGeneration == generation
    }

    private func handleProbeItem(token: UInt64, generation: Int) {
        guard isProbeCurrent(token: token, generation: generation) else { return }
        // Any frame proves the method exists.
        finishCapabilityProbe(supported: true)
    }

    private func handleProbeEnd(token: UInt64, generation: Int) {
        guard isProbeCurrent(token: token, generation: generation) else { return }
        // A normal stream end also proves the endpoint exists.
        finishCapabilityProbe(supported: true)
    }

    private func handleProbeError(_ error: RemoteError, token: UInt64, generation: Int) {
        guard isProbeCurrent(token: token, generation: generation) else { return }
        switch error.code {
        case "gateway/bad-request":
            // 0.4 rejects the empty query before touching the index: the method exists.
            finishCapabilityProbe(supported: true)
        case "gateway/invocation-unavailable", "gateway/method-unavailable":
            // Old host without session/searchStream.
            finishCapabilityProbe(supported: false)
        default:
            // Unknown / transient error: fail closed, retry on the next connected epoch.
            finishCapabilityProbe(supported: false)
        }
    }

    private func handleProbeClose(token: UInt64, generation: Int) {
        guard isProbeCurrent(token: token, generation: generation) else { return }
        // Dropped without a protocol end/error: unknown, fail closed.
        finishCapabilityProbe(supported: false)
    }

    private func handleProbeTimeout(token: UInt64, generation: Int) {
        guard isProbeCurrent(token: token, generation: generation) else { return }
        finishCapabilityProbe(supported: false)
    }

    /// Ends the probe attempt. For the current connected epoch the "already probed" marker
    /// stays set; leaving connected / changing Mac clears it and triggers a fresh probe.
    private func finishCapabilityProbe(supported: Bool) {
        probeToken &+= 1
        probeTimer?.cancel()
        probeTimer = nil
        probeHandle?.cancel()
        probeHandle = nil
        probeConnectionGeneration = linkGeneration
        supportsSessionSearch = supported
    }

    // MARK: Search lifecycle (internal)

    private func startFreshSearch(_ trimmed: String, debounce: Bool) {
        generation &+= 1
        let gen = generation
        cancelActiveStream()
        cancelAllTimers()
        query = trimmed
        results = []
        phase = .loading
        retrying = false
        available = true
        complete = true
        hasMore = false
        progressState = nil
        resultScrollAnchor = nil
        receivedFirstFrame = false
        receivedMatchesInGeneration = false
        awaitingRetryReplacement = false
        if debounce {
            debounceTask = clock.schedule(after: debounceInterval) { [weak self] in
                guard let self,
                      self.generation == gen,
                      self.phase == .loading,
                      !self.query.isEmpty else { return }
                self.debounceTask = nil
                self.launchStream(query: self.query, generation: gen)
            }
        } else {
            launchStream(query: trimmed, generation: gen)
        }
    }

    private func cancelToIdle() {
        generation &+= 1
        cancelActiveStream()
        cancelAllTimers()
        query = ""
        results = []
        phase = .idle
        retrying = false
        available = true
        complete = true
        hasMore = false
        progressState = nil
        resultScrollAnchor = nil
        receivedFirstFrame = false
        receivedMatchesInGeneration = false
        awaitingRetryReplacement = false
    }

    private func cancelActiveStream() {
        streamHandle?.cancel()
        streamHandle = nil
    }

    private func cancelAllTimers() {
        debounceTask?.cancel()
        debounceTask = nil
        firstFrameTimer?.cancel()
        firstFrameTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func launchStream(query: String, generation gen: UInt64) {
        let args: [String: JSONValue] = [
            "request": .object([
                "query": .string(query),
                "archived": .string("exclude"),
            ])
        ]
        let opened: RemoteStreamHandle
        do {
            opened = try transport.openStream(
                endpoint: Self.searchEndpoint,
                args: args,
                onItem: { [weak self] value in self?.handleItem(value, generation: gen) },
                onEnd: { [weak self] in self?.handleEnd(generation: gen) },
                onError: { [weak self] error in self?.handleError(error, generation: gen) },
                onClose: { [weak self] code, reason in
                    self?.handleClose(code: code, reason: reason, generation: gen)
                }
            )
        } catch {
            // Synchronous open failure (not connected, invalid args...): failed, results kept.
            if gen == generation, isInFlight {
                failCurrent(generation: gen, cancelHandle: false, bumpGeneration: false)
            }
            return
        }
        if gen != generation {
            opened.cancel()
            return
        }
        guard isInFlight else { return }
        streamHandle = opened
        if !receivedFirstFrame, firstFrameTimer == nil, idleTimer == nil {
            scheduleFirstFrameTimer(generation: gen)
        }
    }

    private func scheduleFirstFrameTimer(generation gen: UInt64) {
        firstFrameTimer?.cancel()
        firstFrameTimer = clock.schedule(after: frameTimeout) { [weak self] in
            guard let self, self.generation == gen, self.isInFlight else { return }
            self.failCurrent(generation: gen, cancelHandle: true, bumpGeneration: true)
        }
    }

    /// Every `matches` frame resets the inter-frame timer and cancels the first-frame timer.
    private func markFrameReceived(generation gen: UInt64) {
        receivedFirstFrame = true
        firstFrameTimer?.cancel()
        firstFrameTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        idleTimer = clock.schedule(after: frameTimeout) { [weak self] in
            guard let self, self.generation == gen, self.isInFlight else { return }
            self.failCurrent(generation: gen, cancelHandle: true, bumpGeneration: true)
        }
    }

    // MARK: Stream callbacks

    private func handleItem(_ value: JSONValue?, generation gen: UInt64) {
        guard gen == generation, isInFlight else { return }
        guard let value else {
            failCurrent(generation: gen, cancelHandle: true, bumpGeneration: false)
            return
        }
        let frame: SearchFrame
        do {
            frame = try value.decode(SearchFrame.self)
        } catch {
            // Unknown field / damaged frame: fail this generation, keep prior results.
            failCurrent(generation: gen, cancelHandle: true, bumpGeneration: false)
            return
        }
        switch frame {
        case .matches(let items):
            markFrameReceived(generation: gen)
            if awaitingRetryReplacement {
                awaitingRetryReplacement = false
                retrying = false
                results = []
            }
            receivedMatchesInGeneration = true
            appendUnique(items)
            phase = .streaming
        case .done(let done):
            completeDone(done, generation: gen)
        }
    }

    private func completeDone(_ done: SearchDone, generation gen: UInt64) {
        guard gen == generation, isInFlight else { return }
        firstFrameTimer?.cancel()
        firstFrameTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        receivedFirstFrame = true
        if awaitingRetryReplacement {
            // Retry completed with no matches: old failed results are no longer current.
            awaitingRetryReplacement = false
            results = []
        }
        retrying = false
        available = done.available
        complete = done.complete
        hasMore = done.hasMore
        progressState = done.progress?.state
        if !done.available {
            results = []
        }
        phase = .done
        // Terminal: release the handle; a following end or late items are ignored.
        streamHandle = nil
    }

    private func handleEnd(generation gen: UInt64) {
        guard gen == generation, isInFlight else { return }
        // Premature end (no done frame yet): failed, keep what arrived.
        failCurrent(generation: gen, cancelHandle: false, bumpGeneration: false)
    }

    private func handleError(_ error: RemoteError, generation gen: UInt64) {
        guard gen == generation, isInFlight else { return }
        failCurrent(generation: gen, cancelHandle: false, bumpGeneration: false)
    }

    private func handleClose(code: Int, reason: String, generation gen: UInt64) {
        guard gen == generation, isInFlight else { return }
        failCurrent(generation: gen, cancelHandle: false, bumpGeneration: false)
    }

    private func failCurrent(generation gen: UInt64, cancelHandle: Bool, bumpGeneration: Bool) {
        guard gen == generation, isInFlight else { return }
        if cancelHandle { streamHandle?.cancel() }
        streamHandle = nil
        cancelAllTimers()
        if bumpGeneration { generation &+= 1 }
        phase = .failed
        retrying = false
        awaitingRetryReplacement = false
        progressState = nil
    }

    private func appendUnique(_ items: [SearchResult]) {
        var seen = Set(results.map(\.sessionId))
        var merged = results
        for item in items where !seen.contains(item.sessionId) {
            seen.insert(item.sessionId)
            merged.append(item)
        }
        results = merged
    }
}
