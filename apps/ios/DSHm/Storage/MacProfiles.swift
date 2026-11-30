// MacProfiles.swift — 一台 Mac 在手机上的档案（多 Mac 技术方案 DD-01/02/05/06）。
//
// 背景：旧版只有一条配对凭据（`CredentialStore`，Keychain account
// `device-credentials`），所有缓存 / 草稿 / 偏好都是全局单份。多 Mac 版把
// 「凭据」升级成「Mac 档案」：凭据 + 电脑名 + 别名 + 最近使用 / 最近在线 /
// 最近结果，整体一个 JSON 存进新的 Keychain 条目（account
// `device-credentials-multi`），写入用 update-in-place（存在即更新、不存在才
// 新增），不会出现「先删后加」的空窗。
//
// 真值：
// - 档案列表：Keychain 条目 `com.dshm.app.pairing` / `device-credentials-multi`
//   （模拟器无签名构建退回 Application Support 下的 fallback 文件，见
//   `KeychainMacProfileBackend`）。
// - 旧条目 `device-credentials`：只在首启迁移时**读一次**，之后新代码不再写、
//   永不删（DD-01 的回滚路径）。
// - 每台 Mac 的缓存 / 草稿：`Caches/DSHmCache/<档案 id>/`（`CacheIO`）。

import Foundation
import Security

// MARK: - 模型

/// 档案的「最近一次连接结果」。写：App（连接结果、探测成功、鉴权被拒、解绑前）；
/// 读：App（设置页状态行、切换菜单状态点、解绑确认文案三选一）。
enum MacProfileOutcome: String, Codable, Equatable {
    /// 从未连过（刚添加 / 迁移出来的档案）。
    case never
    /// 最近一次连接成功。
    case online
    /// 连上过后断开（离线 / 休眠 / 换网）。
    case disconnected
    /// 鉴权被拒到全部候选地址：Mac 那边已撤销本手机，需要重新配对。
    case needsRepair
}

/// 一台 Mac 在手机上的档案（DD-01/02/06）。
///
/// 写：App（配对成功新建、切换 / 连接 / 探测更新、改名写 `alias`、解绑删除），
/// 经 `MacProfileStore` 落 Keychain；读：App。`id` 在配对 / 迁移时生成、永久不变，
/// 缓存目录、草稿目录、UserDefaults 键都以它分区（DD-02/05）。
struct MacProfile: Codable, Equatable, Identifiable {
    /// 档案 id（UUID）。没有业务含义，只是分区键；排查问题对照 `hostKey`。
    var id: UUID
    /// 这台 Mac 的配对凭据（现有 15 字段原样；迁移出来的档案 = 旧凭据的副本）。
    var credentials: PairingCredentials
    /// 电脑名（配对成功取 `server.hostName` / 载荷 `host.name`，每次连上用
    /// `/health.hostName` 覆盖，DD-06）。拿不到为 nil。
    var computerName: String?
    /// 用户给它改的名（AC-23）。nil = 没改过。
    var alias: String?
    /// 最近一次被选为「当前」的时间；App 级 `current` = 此值最大者（AC-08）。
    var lastUsedAt: Date
    /// 最近一次连接 / 探测成功的时间；nil = 还没在线过。
    var lastSeenAt: Date?
    /// 最近一次连接结果。
    var lastOutcome: MacProfileOutcome

    init(
        id: UUID = UUID(),
        credentials: PairingCredentials,
        computerName: String? = nil,
        alias: String? = nil,
        lastUsedAt: Date = Date(),
        lastSeenAt: Date? = nil,
        lastOutcome: MacProfileOutcome = .never
    ) {
        self.id = id
        self.credentials = credentials
        self.computerName = computerName
        self.alias = alias
        self.lastUsedAt = lastUsedAt
        self.lastSeenAt = lastSeenAt
        self.lastOutcome = lastOutcome
    }

    /// 头部 / 菜单 / 设置里显示的名字：别名 → 电脑名 → 「Mac」（DEC-24）。
    /// 空串按「没有」处理，避免显示出空白。
    var displayName: String {
        if let alias, !alias.isEmpty { return alias }
        if let computerName, !computerName.isEmpty { return computerName }
        return "Mac"
    }

    /// 「已添加过」的归并键（DD-02/08）：`hostId` 非空用 `hostId`，否则用 `leafPin`。
    var hostKey: String { Self.hostKey(hostId: credentials.hostId, leafPin: credentials.leafPin) }

    /// 归并键的唯一实现；配对成功后拿新凭据的 hostId / leafPin 来查重时直接用这个。
    static func hostKey(hostId: String?, leafPin: String) -> String {
        if let hostId, !hostId.isEmpty { return hostId }
        return leafPin
    }
}

// MARK: - Keychain 后端

/// `SecItem*` 的最薄封装，让 update-in-place 的调用顺序可以被单测记录。
/// 生产用 `SystemKeychainClient`；测试用内存实现。
protocol KeychainClient {
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemKeychainClient: KeychainClient {
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// 档案列表整体一个 blob 的存放处。真值在 Keychain；写失败只返回 false，
/// 由 `MacProfileStore` 保留内存状态并在下一次变更时重试。
protocol MacProfileBlobBackend {
    /// 读整个 blob；条目不存在 / 读不到为 nil。
    func read() -> Data?
    /// 写整个 blob。**必须 update-in-place**：条目已存在就原位更新，不存在才新增。
    func write(_ data: Data) -> Bool
    /// 删条目（E2E 重置 / 测试用；解绑单台走 `MacProfileStore.purgeUserData`）。
    func delete()
}

/// Keychain 实现（DD-01）：同 service `com.dshm.app.pairing`、新 account
/// `device-credentials-multi`，`ThisDeviceOnly`、无 access group（BASIS-09，
/// 与 `CredentialStore` 同级）。访问属性与旧条目一致，不随 iCloud 迁移。
///
/// 模拟器无签名构建（`CODE_SIGNING_ALLOWED=NO`）可能拿不到 Keychain entitlement，
/// 沿用 `CredentialStore` 的做法额外读写一个本地 fallback 文件；真机只用 Keychain。
struct KeychainMacProfileBackend: MacProfileBlobBackend {
    static let service = "com.dshm.app.pairing"
    static let account = "device-credentials-multi"

    let service: String
    let account: String
    let client: KeychainClient
    private let usesSimulatorFallback: Bool

    init(
        service: String = KeychainMacProfileBackend.service,
        account: String = KeychainMacProfileBackend.account,
        client: KeychainClient = SystemKeychainClient()
    ) {
        self.service = service
        self.account = account
        self.client = client
        #if targetEnvironment(simulator)
        self.usesSimulatorFallback = true
        #else
        self.usesSimulatorFallback = false
        #endif
    }

    /// 只走 Keychain、不用模拟器 fallback 的实例（测试 update-in-place 的真实路径用）。
    static func keychainOnly(
        service: String = KeychainMacProfileBackend.service,
        account: String = KeychainMacProfileBackend.account,
        client: KeychainClient = SystemKeychainClient()
    ) -> KeychainMacProfileBackend {
        KeychainMacProfileBackend(service: service, account: account, client: client, simulatorFallback: false)
    }

    private init(service: String, account: String, client: KeychainClient, simulatorFallback: Bool) {
        self.service = service
        self.account = account
        self.client = client
        self.usesSimulatorFallback = simulatorFallback
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = client.copy(query)
        if status == errSecSuccess, let data = item as? Data { return data }
        if usesSimulatorFallback { return try? Data(contentsOf: Self.fallbackURL(account: account)) }
        return nil
    }

    func write(_ data: Data) -> Bool {
        // update-in-place（§5 失败 1）：存在即 SecItemUpdate，只有「找不到」才 SecItemAdd。
        // 不沿用旧 CredentialStore 的先删后加——那样在删与加之间有条目消失的窗口。
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = client.update(baseQuery, attributes: attributes)
        let keychainOK: Bool
        if updateStatus == errSecSuccess {
            keychainOK = true
        } else if updateStatus == errSecItemNotFound {
            var addAttributes = baseQuery
            for (key, value) in attributes { addAttributes[key] = value }
            keychainOK = client.add(addAttributes) == errSecSuccess
        } else {
            keychainOK = false
        }
        if usesSimulatorFallback {
            do {
                try data.write(to: Self.fallbackURL(account: account), options: [.atomic])
                return true
            } catch {
                return keychainOK
            }
        }
        return keychainOK
    }

    func delete() {
        _ = client.delete(baseQuery)
        if usesSimulatorFallback {
            try? FileManager.default.removeItem(at: Self.fallbackURL(account: account))
        }
    }

    private static func fallbackURL(account: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("pairing-profiles-\(account).json")
    }
}

// MARK: - Store

/// Mac 档案列表的唯一入口（DD-01）。
///
/// 写：App（添加、切换、连接结果、改名、探测成功、解绑）；读：App。真值在 Keychain
/// 条目 `device-credentials-multi`（整体一个 JSON `{version: 2, profiles: []}`，原子写）。
/// 以最近一次成功写入为准；写失败保留内存状态并在下一次变更时重试，不向 UI 抛错、
/// 不回滚用户可见结果。
///
/// 首启迁移（AC-02）：`loadOrMigrate()` 在「新条目不存在且旧条目存在」时，用旧凭据
/// 建第 1 个档案（电脑名未知 → 显示「Mac」）→ 先保存新条目 → 再把旧的全局缓存目录
/// 内容移入该档案的分区目录。新条目写失败则旧条目与旧缓存都不动，下次启动重试。
/// 旧条目之后只读、永不删除、新代码不再写。
///
/// 线程模型：任意线程；一把锁保护内存列表与持久化。
final class MacProfileStore {
    /// 进程级实例。`CacheIO.defaultDirectory()` / `CacheIdentity.current()` /
    /// `DraftStore.shared` 这些旧单槽薄封装都按它的 `current` 解析分区。
    static let shared = MacProfileStore()

    /// blob 里的 `version`；读不懂（版本不等 / 损坏）按空列表处理且**不迁移**——
    /// 条目存在就说明这台手机已经进入过多 Mac 版，不能再拿旧凭据复制一份出来。
    static let supportedVersion = 2

    private struct Document: Codable {
        var version: Int
        var profiles: [MacProfile]
    }

    private let backend: MacProfileBlobBackend
    private let legacyCredentials: () -> PairingCredentials?
    private let cacheRoot: URL
    private let defaults: UserDefaults
    private let apiTokenStore: APITokenStore
    private let now: () -> Date
    private let lock = NSLock()
    private var profiles: [MacProfile] = []
    private var loaded = false
    private var pendingCacheMigration: UUID?
    private var pendingWrite = false

    /// - Parameters:
    ///   - backend: 档案列表的存放处；默认 Keychain（模拟器带 fallback 文件）。
    ///   - legacyCredentials: 旧单条凭据的读法；默认读旧 `CredentialStore`。只在迁移时调用。
    ///   - cacheRoot: `Caches/DSHmCache` 根；迁移搬缓存、解绑删分区都在它下面。
    ///   - defaults: 存 `<档案 id>.` 前缀键的 UserDefaults；解绑按前缀清理（IMP-7 落具体键）。
    ///   - apiTokenStore: 解绑时清这台 Mac 的 api token。
    ///   - now: 时钟（测试注入）。
    init(
        backend: MacProfileBlobBackend = KeychainMacProfileBackend(),
        legacyCredentials: @escaping () -> PairingCredentials? = { CredentialStore().load() },
        cacheRoot: URL = CacheIO.cacheRoot(),
        defaults: UserDefaults = .standard,
        apiTokenStore: APITokenStore = .shared,
        now: @escaping () -> Date = Date.init
    ) {
        self.backend = backend
        self.legacyCredentials = legacyCredentials
        self.cacheRoot = cacheRoot
        self.defaults = defaults
        self.apiTokenStore = apiTokenStore
        self.now = now
    }

    // MARK: 读

    /// 全部档案（需要时触发首启迁移，之后直接返回内存副本）。冷启动先调它。
    func loadOrMigrate() -> [MacProfile] {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        return profiles
    }

    /// 当前档案 = `lastUsedAt` 最大者（AC-08）；只在切换 / 解绑 / 添加成功时改变。
    var current: MacProfile? {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        return currentLocked()
    }

    /// 按 id 取档案；不存在为 nil。
    func profile(id: UUID) -> MacProfile? {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        return profiles.first { $0.id == id }
    }

    /// 上一次持久化是否失败（诊断用；失败后内存状态仍是用户看到的真相，下次变更自动重试）。
    var hasPendingWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingWrite
    }

    // MARK: 写

    /// 整体替换列表（添加 / 删档案 / 批量改都走它）。按 id 去重保序：同 id 以新值为准。
    func save(_ profiles: [MacProfile]) {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        var merged: [MacProfile] = []
        for profile in profiles {
            if let index = merged.firstIndex(where: { $0.id == profile.id }) {
                merged[index] = profile
            } else {
                merged.append(profile)
            }
        }
        self.profiles = merged
        persistLocked()
    }

    /// 把某台标为「当前」：`lastUsedAt` 推到严格大于列表里现有的最大值（同一毫秒内
    /// 连续切换也能分出先后，`current` 与「次大者」始终唯一）。切换 Mac 时调。
    func touchUsed(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let latest = profiles.map(\.lastUsedAt).max() ?? .distantPast
        profiles[index].lastUsedAt = max(now(), latest.addingTimeInterval(0.001))
        persistLocked()
    }

    /// 原位改一个档案（连接结果、电脑名、别名、凭据刷新……）。找不到 id 则无事。
    func update(id: UUID, _ mutate: (inout MacProfile) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        mutate(&profiles[index])
        persistLocked()
    }

    /// 只从列表里删掉档案（不动它的缓存 / 草稿 / 偏好 / token）。用户解绑请用
    /// `purgeUserData(id:)`，它才会把分区数据一起清掉（AC-19）。
    func remove(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        profiles.removeAll { $0.id == id }
        persistLocked()
    }

    /// 解绑一台 Mac（DD-05 / AC-19）= 删档案 + 删 `Caches/DSHmCache/<id>/`（草稿目录
    /// `<id>/Drafts/` 在它里面，一并清掉）+ 删 UserDefaults 里 `<id>.` 前缀的键 +
    /// 清这台 Mac 的 api token（按 hostId，空则 leafPin）。幂等：档案已不在列表里
    /// 时仍执行清理（收拾残片）。本地动作不抛错；Mac 那边的同步解绑由调用方负责。
    func purgeUserData(id: UUID) {
        lock.lock()
        let existing = loadOrMigrateLocked().first { $0.id == id }
        profiles.removeAll { $0.id == id }
        persistLocked()
        lock.unlock()

        CacheIO.removePartition(for: id, cacheRoot: cacheRoot)
        let prefix = id.uuidString + "."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
        if let credentials = existing?.credentials {
            apiTokenStore.clear(hostId: credentials.hostId, leafPin: credentials.leafPin)
        }
    }

    /// 清空档案列表条目（E2E `DSHM_RESET_PAIRING=1` 重置用；不动旧条目、缓存、偏好）。
    /// 只清这一条、旧单条凭据还在的话，下次启动会按首启迁移重新复制出一个档案——
    /// E2E 重置须同时 `CredentialStore().clear()`（现有 AppModel 已做）。
    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        loadOrMigrateLocked()
        profiles = []
        loaded = true
        pendingCacheMigration = nil
        backend.delete()
        pendingWrite = false
    }

    // MARK: 迁移与持久化（锁内）

    @discardableResult
    private func loadOrMigrateLocked() -> [MacProfile] {
        guard !loaded else { return profiles }
        loaded = true
        if let data = backend.read() {
            // 条目存在：以它为准。读不懂 → 空列表，且不迁移（见 supportedVersion 注释）。
            profiles = Self.decode(data)?.profiles ?? []
            return profiles
        }
        // 条目不存在：有旧凭据才迁移，没有就是全新的手机。
        guard let legacy = legacyCredentials() else {
            profiles = []
            return profiles
        }
        let profile = MacProfile(credentials: legacy, lastUsedAt: now(), lastOutcome: .never)
        profiles = [profile]
        // 先保存新条目，成功后才搬缓存；失败则两者都保持原样，下次启动重试
        //（§5 失败 1「迁移半成品」）。
        pendingCacheMigration = profile.id
        persistLocked()
        return profiles
    }

    private func currentLocked() -> MacProfile? {
        // `max(by:)` 对相等元素保留先出现者：同一时间的档案按列表顺序取第一台，结果稳定。
        profiles.max { $0.lastUsedAt < $1.lastUsedAt }
    }

    private func persistLocked() {
        guard let data = Self.encode(profiles) else {
            pendingWrite = true
            return
        }
        pendingWrite = !backend.write(data)
        if !pendingWrite, let id = pendingCacheMigration {
            migrateLegacyCacheLocked(into: id)
            pendingCacheMigration = nil
        }
    }

    /// 把旧的全局缓存目录内容移入档案分区。逐项 `moveItem`，一项移不动就留在原地
    ///（不阻塞启动，由该档案下次加载时重建），其它项照常。
    private func migrateLegacyCacheLocked(into id: UUID) {
        let fileManager = FileManager.default
        let partition = CacheIO.partitionDirectory(for: id, cacheRoot: cacheRoot)
        guard CacheIO.ensureDirectory(partition, fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries where entry.lastPathComponent != id.uuidString {
            let destination = partition.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            try? fileManager.moveItem(at: entry, to: destination)
        }
    }

    private static func encode(_ profiles: [MacProfile]) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try? encoder.encode(Document(version: supportedVersion, profiles: profiles))
    }

    private static func decode(_ data: Data) -> Document? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let document = try? decoder.decode(Document.self, from: data),
              document.version == supportedVersion else { return nil }
        return document
    }
}
