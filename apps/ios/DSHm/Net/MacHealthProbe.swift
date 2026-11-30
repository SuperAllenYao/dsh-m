// MacHealthProbe.swift — 非当前 Mac 的在线探测（多 Mac 技术方案 DD-03，BASIS-04 / 36，AC-04）。
//
// 非当前 Mac **不保持连接**（DD-03）：调用方（IMP-6 的 controller）在回到前台、打开切换菜单、
// 切换之后以及前台期间每 60 秒，对每个非当前档案调一次 `probe(profile:)`。候选地址局域网优先
// （`LANEndpointDiscovery` 按该档案 `hostId` 发现，自带 `/health` 校验），其次档案持久化的
// origin / 候选（中转优先）。`/health` 在鉴权之前就返回（BASIS-36），探测不需要凭据，
// 只沿用证书 pin —— 防止把别的机器当成这台 Mac。
//
// 真值：
// - 成功 → 档案 `lastSeenAt = now`（`MacProfileStore`，Keychain）+ 内存 `onlineProfileIds`；
// - 失败 → 只把内存里的在线标记置灰，**不动** `lastSeenAt`、不动 `lastOutcome`
//   （「最近在线」保持上一次的时间，状态点变灰）。

import Foundation

@MainActor
final class MacHealthProbe: ObservableObject {

    /// 探测成功回调。调用线程：主 actor；时机：`probe` 写完档案 `lastSeenAt` 之后、返回之前。
    /// LinkService 用它给「待补报 APNs token」的档案补报（DD-09）；IMP-6 可追加自己的监听
    /// （例如刷新切换菜单的状态点）。参数是写完 `lastSeenAt` 之后的最新档案。
    var onProbeSuccess: ((MacProfile) -> Void)?

    /// 单测 seam：`/health` 取数（nil = 生产 `HTTPSClient.json`）。
    /// 参数：origin、leafPin、caCertBase64、超时；返回 HTTP 状态码与响应 JSON。
    var healthFetchForTesting: ((URL, String?, String?, TimeInterval) async throws -> (status: Int, json: JSONValue))?

    /// 单测 seam：局域网发现（nil = 生产 `LANEndpointDiscovery.discover`）。
    /// 返回**已经 `/health` 校验过**的 https origin 串（与 `LANEndpointDiscovery.Result.origins` 同口径）；
    /// 第二个参数是发现预算。
    var lanDiscoveryForTesting: ((MacProfile, TimeInterval) async -> [String])?

    /// 内存里当前判为「在线」的档案（切换菜单 / 设置页状态点的真值，IMP-7 读）。
    /// 探测失败即移除（置灰）；不持久化——冷启动后首次探测前没有在线档案。
    @Published private(set) var onlineProfileIds: Set<UUID> = []

    private let profileStore: MacProfileStore
    private let timeout: TimeInterval
    private let now: () -> Date

    /// - Parameters:
    ///   - profileStore: 探测成功写 `lastSeenAt` 的档案列表（默认进程级 `shared`；测试注入内存实现）。
    ///   - timeout: 一次探测的总预算（局域网发现 + 候选 `/health` 合计不超过它），默认 3 秒。
    ///   - now: 时钟（测试注入）。
    init(
        profileStore: MacProfileStore = .shared,
        timeout: TimeInterval = 3,
        now: @escaping () -> Date = Date.init
    ) {
        self.profileStore = profileStore
        self.timeout = max(0.2, timeout)
        self.now = now
    }

    /// 档案是否在最近一次探测里在线（内存标记）。
    func isOnline(_ id: UUID) -> Bool {
        onlineProfileIds.contains(id)
    }

    /// 把某档案的在线标记置灰（解绑 / 切换成当前后由调用方清）。不碰 `lastSeenAt` / `lastOutcome`。
    func markOffline(_ id: UUID) {
        onlineProfileIds.remove(id)
    }

    /// 探测一台非当前 Mac 是否在线。
    ///
    /// 调用：IMP-6 的 controller（前台期间周期性）。返回 true = 在线：已写档案 `lastSeenAt`、
    /// 内存标记为在线、并触发 `onProbeSuccess`；false = 离线：只置灰内存标记。
    @discardableResult
    func probe(profile: MacProfile) async -> Bool {
        let startedAt = now()
        // 1) 局域网优先：按该档案 hostId 发现，`discover` 自带 `/health` 校验，命中即在线。
        let lanOrigins = await discoverLAN(profile, budget: min(1, timeout))
        if !lanOrigins.isEmpty {
            markOnline(profile)
            return true
        }
        // 2) 其次档案持久化的 origin / 候选（中转优先），短超时 `/health`，总预算封顶。
        let deadline = startedAt.addingTimeInterval(timeout)
        for url in candidateURLs(for: profile) {
            let remaining = deadline.timeIntervalSince(now())
            guard remaining > 0.05 else { break }
            if await fetchHealth(url, profile: profile, timeout: remaining) {
                markOnline(profile)
                return true
            }
        }
        // 失败：只置灰，不动 lastSeenAt / lastOutcome。
        onlineProfileIds.remove(profile.id)
        return false
    }

    /// 档案持久化的候选地址，顺序：中转 → 别的网段的 LAN → 本网段 LAN。
    /// 局域网发现已经失败，本网段地址留到最后兜底；用「角色 + 原始顺序」排序保证稳定。
    func candidateURLs(for profile: MacProfile) -> [URL] {
        let credentials = profile.credentials
        var urls: [URL] = []
        for candidate in [credentials.originURL].compactMap({ $0 }) + (credentials.originCandidates ?? []).compactMap({ URL(string: $0) }) {
            guard EndpointHealing.normalizedHTTPSOrigin(candidate.absoluteString) != nil else { continue }
            if !urls.contains(candidate) { urls.append(candidate) }
        }
        let local = NetworkPathMonitor.shared.currentLocalIPv4Network()
        func rank(_ url: URL) -> Int {
            switch LinkService.candidateRole(host: url.host, local: local) {
            case .relay: return 0
            case .lanOther: return 1
            case .lanSameSubnet: return 2
            }
        }
        return urls.enumerated()
            .sorted { lhs, rhs in
                let l = rank(lhs.element), r = rank(rhs.element)
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: - 内部

    /// 局域网发现：生产走 `LANEndpointDiscovery`（浏览 + `/health` 校验），测试走 seam。
    private func discoverLAN(_ profile: MacProfile, budget: TimeInterval) async -> [String] {
        if let seam = lanDiscoveryForTesting {
            return await seam(profile, budget)
        }
        let credentials = profile.credentials
        let result = await LANEndpointDiscovery.discover(
            hostId: credentials.hostId,
            leafPin: credentials.leafPin,
            caCertBase64: credentials.caCertBase64,
            budget: budget
        )
        return result.origins
    }

    /// 对一个候选发 `/health`：200 且 `ok == true` 才算在线；其它状态 / 超时 / TLS pin 不符都算失败。
    private func fetchHealth(_ url: URL, profile: MacProfile, timeout: TimeInterval) async -> Bool {
        let credentials = profile.credentials
        let status: Int
        let json: JSONValue
        do {
            if let seam = healthFetchForTesting {
                (status, json) = try await seam(url, credentials.leafPin, credentials.caCertBase64, timeout)
            } else {
                let response = try await HTTPSClient.json(
                    origin: url,
                    method: "GET",
                    path: "/health",
                    leafPin: credentials.leafPin,
                    caCertBase64: credentials.caCertBase64,
                    timeout: timeout
                )
                status = response.status
                json = response.json
            }
        } catch {
            linkDebugLine("probe \(Self.label(for: profile)) \(LinkService.originLabel(url)) failed: \(NetworkErrorInterpreter.message(for: error))")
            return false
        }
        let healthy = status == 200 && json["ok"]?.boolValue == true
        linkDebugLine("probe \(Self.label(for: profile)) \(LinkService.originLabel(url)) status=\(status) healthy=\(healthy ? 1 : 0)")
        return healthy
    }

    /// 在线：先写档案 `lastSeenAt`（真值），再更新内存标记，最后回调。
    private func markOnline(_ profile: MacProfile) {
        let seenAt = now()
        profileStore.update(id: profile.id) { $0.lastSeenAt = seenAt }
        onlineProfileIds.insert(profile.id)
        linkDebugLine("probe \(Self.label(for: profile)) online lastSeenAt=\(Int(seenAt.timeIntervalSince1970))")
        onProbeSuccess?(profileStore.profile(id: profile.id) ?? profile)
    }

    private static func label(for profile: MacProfile) -> String {
        profile.id.uuidString.prefix(8) + "@" + (profile.credentials.hostId?.prefix(8) ?? "nohost")
    }
}

/// 探测模块的一行 DEBUG 诊断（与 `LinkService.linkDebug` 同款：仅 DEBUG、NSLog）。
private func linkDebugLine(_ message: String) {
    #if DEBUG
    NSLog("[LINKHEAL] %@", message)
    #endif
}
