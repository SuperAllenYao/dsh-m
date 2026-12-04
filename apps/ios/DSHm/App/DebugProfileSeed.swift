#if DEBUG
import Foundation

/// 仅 DEBUG（IMP-7 自测用，Release 不编译）：按启动参数播种假档案与分区缓存，并可把当前档案伪装成「已连上」，
/// 供模拟器逐屏截图对照设计稿。参数缺省 / 解析失败时什么都不做，不影响正常运行与既有 E2E。
///
/// 调用点：`AppModel.init` 在 `macController.bootstrap()` 之前调 `applyLaunchEnvironment()`（写 `MacProfileStore.shared`）；
/// `WorkspaceListView.task` 调 `stageLinkPhase(...)` / 读 `scene` 预置场景。
///
/// - `-DSHM_DEBUG_PROFILES <json>`：档案数组，每项
///   `{ "hostId": "work", "computerName": "MacBook Pro", "alias": null,
///      "outcome": "online" | "disconnected" | "needsRepair" | "never", "seenAgo": 0（秒，可省）,
///      "current": true（恰好一台）, "linkPhase": "connected"（伪装已连上）| "natural"（真连假地址 → 很快断开）,
///      "cache": true（播种分区缓存，列表有内容）, "stale": true（缓存 >24h）,
///      "workspaces": 2, "sessions": 6, "answerList": false（连上后不回 session/list → 「正在加载会话…」） }`
/// - `-DSHM_DEBUG_SCENE <name>`：列表出现后预置的场景（设置 / 详情 / 弹窗 / 提示条 / 配对面板 / 会话详情）。
enum DebugProfileSeed {
    struct Spec: Decodable {
        var hostId: String
        var computerName: String?
        var alias: String?
        var outcome: String?
        var seenAgo: Double?
        var current: Bool?
        var linkPhase: String?
        /// 可选：档案的 origin（默认 127.0.0.1 假地址）；给成远程服务器的主机名可演示「N 台 Mac 在用」。
        var origin: String?
        var cache: Bool?
        var stale: Bool?
        var workspaces: Int?
        var sessions: Int?
        var answerList: Bool?
        var empty: Bool?
    }

    /// 列表出现后由 `WorkspaceListView`（DEBUG）预置的场景；名字与设计稿深链一致。
    enum Scene: String {
        case settings
        case settingsSingle = "settings-single"
        case macDetail = "mac-detail"
        case macDetailOther = "mac-detail-other"
        case macDetailRepair = "mac-detail-repair"
        case rename
        case renameAlias = "rename-alias"
        case unpair
        case unpairOfflineConfirm = "unpair-offline-confirm"
        case unpairRepairConfirm = "unpair-repair-confirm"
        case addSuccess = "add-success"
        case unpairDone = "unpair-done"
        case unpairCurrent = "unpair-current"
        case add
        case detail
        /// 稿 #nocache：连上后切到另一台没有缓存的 Mac（列表停在「正在加载会话…」）。
        case nocache
        /// 稿 #connecting：连上后切到另一台有缓存的 Mac（内容立即出现，横幅「正在连接 Mac…」）。
        case switchConnecting
    }

    private(set) static var specs: [Spec] = []
    private(set) static var profiles: [MacProfile] = []
    static var scene: Scene?
    private(set) static var applied = false

    /// 远程服务器列表备份键（首次播种服务器时存原列表；传空串 `-DSHM_DEBUG_RELAY_SERVERS ""` 恢复并删备份）。
    private static let relayBackupKey = "imp7.debug.relayServerBackup"

    /// 解析启动参数；有 `-DSHM_DEBUG_PROFILES` 才整体替换 `MacProfileStore.shared` 的档案列表并播种缓存。
    static func applyLaunchEnvironment() {
        let args = ProcessInfo.processInfo.arguments
        scene = argumentValue(after: "-DSHM_DEBUG_SCENE", in: args).flatMap(Scene.init(rawValue:))
        applyRelayServers(argumentValue(after: "-DSHM_DEBUG_RELAY_SERVERS", in: args))
        guard let json = argumentValue(after: "-DSHM_DEBUG_PROFILES", in: args)
            ?? ProcessInfo.processInfo.environment["DSHM_DEBUG_PROFILES"],
            let data = json.data(using: .utf8),
            let parsed = try? JSONDecoder().decode([Spec].self, from: data) else { return }
        specs = parsed
        let now = Date()
        let store = MacProfileStore.shared
        _ = store.loadOrMigrate()
        let seeded = parsed.enumerated().map { index, spec -> MacProfile in
            profile(for: spec, index: index, now: now)
        }
        profiles = seeded
        store.save(seeded)
        if let currentSpec = parsed.first(where: { $0.current == true }),
           let current = seeded.first(where: { $0.credentials.hostId == currentSpec.hostId }) {
            store.touchUsed(current.id)
        }
        for (spec, profile) in zip(parsed, seeded) where spec.cache == true {
            seedCache(for: profile, spec: spec, now: now)
        }
        // 没要缓存的档案：把上一次播种留下的分区目录清掉，保证「正在加载会话…」（稿 #nocache）可复现。
        for (spec, profile) in zip(parsed, seeded) where spec.cache != true {
            CacheIO.removePartition(for: profile.id, cacheRoot: CacheIO.cacheRoot())
        }
        applied = true
    }

    /// 列表出现后调（`linkPhase`）：`connected` → 假 P1 通道把相位置为已连上（`#list` 一类「在线」屏）；
    /// `disconnected` → `disconnect(clearCredentials: false)`（手动断开，稳定停在「已断开」，`#offline` 一类）；
    /// `connecting` → 连接轮次桩成空操作并重连（停在「连接中」，`#connecting`）；`natural` → 不管。
    /// 非当前档案：`outcome == "online"` 的 health 桩返回 ok 并探测一轮，状态点 / 尾注按在线显示（稿 #menu #settings）。
    @MainActor
    static func stageLinkPhase(_ link: LinkService, controller: MacProfileController) {
        guard applied, let current = controller.current,
              let spec = specs.first(where: { $0.hostId == current.credentials.hostId }) else { return }
        let onlinePorts = Set(zip(specs, profiles).filter { $0.0.outcome == "online" }.compactMap { URL(string: $0.1.credentials.origin)?.port })
        controller.probe.healthFetchForTesting = { url, _, _, _ in
            let online = url.port.map(onlinePorts.contains) ?? false
            return online ? (200, .object(["ok": .bool(true)])) : (503, .object(["ok": .bool(false)]))
        }
        controller.probeNonCurrentProfiles()
        switch spec.linkPhase {
        case "connected":
            guard !link.phase.isConnected else { return }
            let socket = DebugFakeSocket(listItems: spec.answerList == false ? nil : listItems(for: spec))
            let channel = P1Channel(
                socketFactory: { socket },
                helloTimeout: 2,
                inboundDecoding: .inline,
                wantsProjV1: true
            )
            Task { @MainActor in
                guard (try? await channel.connect(auth: P1Auth(ticket: "imp7-debug"))) != nil else { return }
                link.adoptLiveP1ChannelForTesting(channel)
            }
        case "disconnected":
            link.disconnect(clearCredentials: false)
        case "connecting":
            link.connectRoundForTesting = {}
            link.reconnectNow()
        default:
            break
        }
    }

    // MARK: - 构造

    private static func argumentValue(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    /// `-DSHM_DEBUG_RELAY_SERVERS <json>`：`["https://relay.example.com:443", …]` 整体替换远程服务器列表（稿 `#settings`
    /// 「N 台 Mac 在用」演示用）；首次替换前把原列表备份到 `relayBackupKey`。传 `""` → 从备份恢复并删备份。经 App 自己的
    /// `RelayConfigStore.saveList` 写，与正常运行时同一读写路径。
    private static func applyRelayServers(_ json: String?) {
        guard let json else { return }
        let defaults = UserDefaults.standard
        if json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let backup = defaults.data(forKey: relayBackupKey),
               let entries = try? JSONDecoder().decode([RelayServerEntry].self, from: backup) {
                RelayConfigStore.saveList(entries)
            }
            defaults.removeObject(forKey: relayBackupKey)
            return
        }
        guard let data = json.data(using: .utf8),
              let origins = try? JSONDecoder().decode([String].self, from: data) else { return }
        if defaults.data(forKey: relayBackupKey) == nil,
           let backup = try? JSONEncoder().encode(RelayConfigStore.loadList()) {
            defaults.set(backup, forKey: relayBackupKey)
        }
        let entries = origins.map { origin in
            RelayServerEntry(config: RelayServerConfig(origin: origin, pin: String(repeating: "ab", count: 16), version: 1))
        }
        RelayConfigStore.saveList(entries)
    }

    /// 由 hostId 派生跨启动稳定的 UUID（FNV-1a，不用进程随机种子的 Hasher）。
    static func stableUUID(_ key: String) -> UUID {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        var second = hash ^ 0x9E3779B97F4A7C15
        second = second &* 0xBF58476D1CE4E5B9
        second ^= second >> 31
        var bytes = [UInt8]()
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((hash >> shift) & 0xff)) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((second >> shift) & 0xff)) }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func profile(for spec: Spec, index: Int, now: Date) -> MacProfile {
        // 假地址：127.0.0.1 的保留端口 → 真连会立刻被拒 → 很快进「已断开」（natural）；伪装连上时不会被拨号。
        let origin = spec.origin ?? "https://127.0.0.1:\(4000 + index)"
        let pinCharacter = Array("ab")[index % 2]
        let credentials = PairingCredentials(
            origin: origin,
            leafPin: String(repeating: pinCharacter, count: 32),
            caCertBase64: nil,
            deviceId: "debug-\(spec.hostId)",
            credential: "debug",
            deviceName: "iPhone",
            pairedAt: Int64(now.timeIntervalSince1970 * 1000) - 86_400_000 * 20,
            keyId: nil,
            originCandidates: [origin],
            supportsMuxRPC: true,
            connectTickets: nil,
            p1Epoch: nil,
            p1Sid: nil,
            takeoverWindowMs: 800,
            hostId: spec.hostId
        )
        let outcome: MacProfileOutcome
        switch spec.outcome {
        case "online": outcome = .online
        case "disconnected": outcome = .disconnected
        case "needsRepair": outcome = .needsRepair
        default: outcome = .never
        }
        return MacProfile(
            id: stableUUID("imp7-" + spec.hostId),
            credentials: credentials,
            computerName: spec.computerName,
            alias: spec.alias,
            lastUsedAt: now.addingTimeInterval(TimeInterval(-index)),
            lastSeenAt: spec.seenAgo.map { now.addingTimeInterval(-$0) },
            lastOutcome: outcome
        )
    }

    // MARK: - 假数据（与设计稿 render 同一批标题）

    private static let workspaceNames = ["dsh-m", "experiments", "scratch"]
    private static let workspacePaths = ["~/dev/dsh-m", "~/dev/experiments", "/tmp/scratch"]
    private static let sessionTitles = [
        "多 Mac 支持：需求对齐",
        "修复会话列表滚动卡顿",
        "整理 v2.26.0 发布说明",
        "排查推送冷启动偶发白屏",
        "给会话卡片加运行时长",
        "统一各页面的空态文案",
    ]

    private struct SeedSession {
        var sessionId: String
        var title: String
        var running: Bool
        var minutesAgo: Int
        var cwd: String
    }

    private static func seedSessions(for spec: Spec) -> [SeedSession] {
        let workspaceCount = max(1, spec.workspaces ?? 2)
        let sessionCount = spec.empty == true ? 0 : max(1, spec.sessions ?? 6)
        return (0..<sessionCount).map { index in
            let workspaceIndex = index % workspaceCount
            return SeedSession(
                sessionId: "debug-\(spec.hostId)-s-\(index)",
                title: sessionTitles[index % sessionTitles.count],
                running: index == 0,
                minutesAgo: [2, 44, 60 * 26, 60 * 50, 60 * 24 * 2, 60 * 24 * 3][index % 6],
                cwd: workspacePaths[workspaceIndex]
            )
        }
    }

    /// 分区缓存首帧（`session-list-render.json` + follow 基线）：`Caches/DSHmCache/<id>/`，`stale` 时 savedAt 在 30 小时前。
    private static func seedCache(for profile: MacProfile, spec: Spec, now: Date) {
        let sessions = seedSessions(for: spec)
        let workspaceCount = max(1, spec.workspaces ?? 2)
        var groups: [SessionListRenderSnapshot.Group] = []
        var baselineItems: [JSONValue] = []
        for workspaceIndex in 0..<workspaceCount {
            let path = workspacePaths[workspaceIndex % workspacePaths.count]
            let inWorkspace = sessions.filter { $0.cwd == path }
            let renderSessions = inWorkspace.map { session in
                SessionListRenderSnapshot.Session(
                    sessionId: session.sessionId,
                    title: session.title,
                    lastPromptAt: Int64(now.addingTimeInterval(-Double(session.minutesAgo * 60)).timeIntervalSince1970 * 1000),
                    updatedAt: Int64(now.addingTimeInterval(-Double(session.minutesAgo * 60)).timeIntervalSince1970 * 1000),
                    running: session.running,
                    blank: false,
                    cwd: session.cwd,
                    origin: nil,
                    parentSessionId: nil,
                    userQuestionCount: 0
                )
            }
            let name = workspaceNames[workspaceIndex % workspaceNames.count]
            groups.append(SessionListRenderSnapshot.Group(
                workspaceId: "ws-\(spec.hostId)-\(workspaceIndex)",
                path: path,
                title: name,
                displayName: name,
                sessions: renderSessions
            ))
            baselineItems.append(.object([
                "workspaceId": .string("ws-\(spec.hostId)-\(workspaceIndex)"),
                "path": .string(path),
                "title": .string(name),
                "sessionIds": .array(renderSessions.map { .string($0.sessionId) }),
            ]))
        }
        let baseline = JSONValue.object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array(baselineItems),
                "archivedSessionIds": .array([]),
                "pinnedSessionIds": .array([]),
            ]),
        ])
        let savedAt = spec.stale == true ? now.addingTimeInterval(-30 * 3600) : now
        let store = SessionListCacheStore(profile: profile, now: { savedAt })
        store.saveRenderSnapshot(groups: groups, pinned: [], followBaseline: baseline)
    }

    /// 假「在线」时回答 `session/list` 的 items（与缓存同一批会话；`workspace/follow` 基线来自缓存恢复）。
    private static func listItems(for spec: Spec) -> [JSONValue] {
        let now = Date()
        return seedSessions(for: spec).map { session in
            .object([
                "sessionId": .string(session.sessionId),
                "cwd": .string(session.cwd),
                "running": .bool(session.running),
                "updatedAt": .int(Int64(now.addingTimeInterval(-Double(session.minutesAgo * 60)).timeIntervalSince1970 * 1000)),
                "projections": .object([
                    "values": .object([
                        "title": .string(session.title),
                    ]),
                ]),
            ])
        }
    }
}

/// 假 P1 套接字：`hello` → `welcome`；`client-request` 的 `session/list` → 回同一批会话的 `rpc/result`
///（`answerList == false` 时不回，列表停在「正在加载会话…」= 稿 `#nocache`）；其它请求回 404。
final class DebugFakeSocket: P1Socket {
    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((P1SocketClose) -> Void)?
    private let listItems: [JSONValue]?
    private var helloAnswered = false

    init(listItems: [JSONValue]?) {
        self.listItems = listItems
    }

    func connect() async throws {}

    func send(text: String) throws {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = frame["type"] as? String else { return }
        switch type {
        case "hello":
            guard !helloAnswered else { return }
            helloAnswered = true
            onText?("{\"type\":\"welcome\",\"v\":2,\"proto\":\"dsh-m/2\",\"deviceId\":\"debug\",\"epoch\":\"e\",\"sid\":0,"
                + "\"resume\":{\"ok\":true,\"mode\":\"replay\",\"replayed\":0},"
                + "\"caps\":{\"unary\":true,\"resume\":true,\"maxInFlight\":8,\"replayBytes\":4194304},\"ticket\":\"t\"}")
        case "rpc":
            // P1 上行帧：{"type":"rpc","id":…,"endpoint":"session/list","body":{…}}；
            // 下行 body 是 server-response 信封：{"type":"server-response","rpcId":…,"result":{"ok":true,"value":…}}
            let id = (frame["id"] as? String) ?? ""
            let endpoint = (frame["endpoint"] as? String) ?? ""
            guard !id.isEmpty else { return }
            if endpoint == "session/list", let listItems {
                let envelope = JSONValue.object([
                    "type": .string("server-response"),
                    "rpcId": .string(id),
                    "result": .object(["ok": .bool(true), "value": .object(["items": .array(listItems)])]),
                ])
                onText?(Self.rpcResult(id: id, status: 200, body: envelope))
            }
            // 其它请求（workspace/follow 流、session/header 等）与 answerList=false 的 session/list 一律不回：
            // 列表停在「正在加载会话…」（稿 #nocache），也不会被一个空基线提前收尾。
        case "ping":
            let ts = (frame["ts"] as? Int64) ?? 0
            onText?("{\"type\":\"pong\",\"ts\":\(ts)}")
        default:
            break
        }
    }

    private static func rpcResult(id: String, status: Int, body: JSONValue) -> String {
        let result = JSONValue.object([
            "type": .string("rpc/result"),
            "id": .string(id),
            "status": .int(Int64(status)),
            "body": body,
        ])
        return (try? String(data: JSONEncoder().encode(result), encoding: .utf8)) ?? ""
    }

    func close(code: Int, reason: String) {}
}
#endif
