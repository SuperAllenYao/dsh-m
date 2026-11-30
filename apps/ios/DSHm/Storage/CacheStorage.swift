import Foundation

/// Shared on-disk cache plumbing for the M2b-2 cold-start fast path.
///
/// Files live under `Caches/DSHmCache`, so the OS may purge them at will — they are
/// only a display accelerator, never the source of truth. Every payload carries a
/// schema version and a save timestamp:
/// - version mismatch / corrupt JSON / unreadable file -> safe `nil` (network path)
/// - older than `CacheSchema.ttl` (~24h) -> still rendered, flagged stale
/// - older than `CacheSchema.retention` (~7d) -> dropped (hygiene)
///
/// Writes are atomic (temp file in the destination directory + rename) so a crash
/// mid-write can never leave a half-written payload behind.
///
/// v2 (M2b-2): every payload also carries the pairing-identity fingerprint of the
/// Mac that produced it (`CacheIdentity`); a cache from another pairing is deleted
/// on read instead of being rendered.
///
/// 多 Mac（DD-05）：缓存目录按档案分区 `Caches/DSHmCache/<档案 id>/`（草稿在分区内的
/// `Drafts/`）。同一档案 identity 不等仍按原规则重建**该档案的**分区，不碰别的档案。
enum CacheSchema {
    static let version = 2
 /// Display TTL: a snapshot older than this is still shown but marked stale.
    static let ttl: TimeInterval = 24 * 60 * 60
 /// Hard retention: older files are deleted instead of shown.
    static let retention: TimeInterval = 7 * 24 * 60 * 60
}

/// Stable "pairing identity" that scopes every cache file to one paired Mac.
///
/// Derived from the persisted pairing credentials only — no protocol change and no
/// new dependency. The TLS leaf pin is host-scoped (each plugin instance has its own
/// pin), so switching Macs (or clearing/re-pairing to another host) changes the
/// fingerprint and the old cache is discarded on the next read.
///
/// `origin` is deliberately **not** part of the fingerprint: the app rotates between
/// LAN/relay origins of the *same* pairing, and invalidating the cache on every
/// network switch would defeat the cold-start fast path. `deviceId` is omitted for
/// the same reason — re-pairing the same Mac may issue a new one.
enum CacheIdentity {
 /// Fingerprint for one credentials record. `keyId` (the Host's pairing key id)
 /// guards the unlikely case of pin reuse; absent on older payloads.
    static func make(leafPin: String, keyId: String?) -> String {
        let raw = "\(leafPin)|\(keyId ?? "")"
        return String(CacheIO.stableHash(raw).prefix(16))
    }

 /// 按一份凭据算指纹（多 Mac：每个档案各算各的）。
    static func make(credentials: PairingCredentials) -> String {
        make(leafPin: credentials.leafPin, keyId: credentials.keyId)
    }

 /// 按档案算指纹。写：绑定该档案的 cache store 在 save 时；读：同 store 在 load 时校验。
    static func make(profile: MacProfile) -> String {
        make(credentials: profile.credentials)
    }

 /// 旧单槽入口（薄封装）：「当前档案」的指纹；没有档案（未配对）时退回旧的
 /// 单条凭据。迁移出来的第 1 个档案 = 旧凭据副本，leafPin / keyId 相同，指纹不变。
 /// Production resolves the current profile through `MacProfileStore.shared`, so the
 /// cache layer needs no `LinkService` reference during view-model `init`; tests
 /// inject their own provider.
 // TODO(IMP-4/6/7): 迁移到档案分区后删除
    static func current(
        loadCredentials: () -> PairingCredentials? = {
            MacProfileStore.shared.current?.credentials ?? CredentialStore().load()
        }
    ) -> String? {
        guard let credentials = loadCredentials() else { return nil }
        return make(credentials: credentials)
    }
}

enum CacheIO {
    /// 「当前档案 id」的解析入口（分区目录按它定位）。默认读 `MacProfileStore.shared`
    ///（首次访问会触发首启迁移，之后是内存读）；测试可替换。
    static var currentProfileId: () -> UUID? = { MacProfileStore.shared.current?.id }

    /// 测试注入：非 nil 时 `cacheRoot` 直接返回它，所有分区目录都落在它下面。
    static var cacheRootOverride: URL?

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// `Caches/DSHmCache`：所有档案分区的父目录（旧版的扁平缓存也曾直接放这里）。
    /// 读：设置页统计缓存大小；写：迁移时把旧内容从这里搬进分区。
    static func cacheRoot(fileManager: FileManager = .default) -> URL {
        if let cacheRootOverride { return cacheRootOverride }
        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("DSHmCache", isDirectory: true)
    }

    /// 档案分区 `Caches/DSHmCache/<档案 id>/`（DD-05）。写：该档案的列表 / 窗口缓存；
    /// 读：同档案冷启动。
    static func partitionDirectory(for profileId: UUID, fileManager: FileManager = .default) -> URL {
        partitionDirectory(for: profileId, cacheRoot: cacheRoot(fileManager: fileManager))
    }

    /// 同上，根目录由调用方给定（`MacProfileStore` 注入了 cacheRoot 时用）。
    static func partitionDirectory(for profileId: UUID, cacheRoot: URL) -> URL {
        cacheRoot.appendingPathComponent(profileId.uuidString, isDirectory: true)
    }

    /// 档案草稿目录 `<分区>/Drafts/`（`DraftStore` 落盘处；随分区一起删）。
    static func draftsDirectory(for profileId: UUID, fileManager: FileManager = .default) -> URL {
        partitionDirectory(for: profileId, fileManager: fileManager)
            .appendingPathComponent("Drafts", isDirectory: true)
    }

    /// 删掉一个档案的分区（含草稿）。解绑（`MacProfileStore.purgeUserData`）调；
    /// 目录不存在时无事。
    static func removePartition(for profileId: UUID, cacheRoot: URL) {
        try? FileManager.default.removeItem(at: partitionDirectory(for: profileId, cacheRoot: cacheRoot))
    }

    /// 旧单槽入口（薄封装）：「当前档案」的分区目录；没有档案时退回旧的全局根目录
    ///（未配对状态下的行为与旧版一致）。既有 `SessionListCacheStore()` /
    /// `SessionWindowCacheStore()` / `DraftStore()` 默认参数都走它，不必改调用点。
 // TODO(IMP-4/6/7): 迁移到档案分区后删除
    static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let root = cacheRoot(fileManager: fileManager)
        guard let profileId = currentProfileId() else { return root }
        return partitionDirectory(for: profileId, cacheRoot: root)
    }

    @discardableResult
    static func ensureDirectory(_ url: URL, fileManager: FileManager = .default) -> Bool {
        if fileManager.fileExists(atPath: url.path) { return true }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

 /// Decodes one cache file; any failure (missing/corrupt/typed mismatch) is `nil`.
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    static func encode<T: Encodable>(_ value: T) -> Data? {
        try? encoder.encode(value)
    }

 /// Atomic write: encode into `<name>.tmp-<uuid>` in the same directory, then
 /// rename over the destination. Returns false on any I/O failure (never throws).
    @discardableResult
    static func writeAtomically<T: Encodable>(
        _ value: T,
        to url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let data = encode(value) else { return false }
        return writeDataAtomically(data, to: url, fileManager: fileManager)
    }

    @discardableResult
    static func writeDataAtomically(
        _ data: Data,
        to url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let directory = url.deletingLastPathComponent()
        guard ensureDirectory(directory, fileManager: fileManager) else { return false }
        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)",
            isDirectory: false
        )
        do {
            try data.write(to: temporary, options: .atomic)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: url)
            }
            return true
        } catch {
            try? fileManager.removeItem(at: temporary)
            return false
        }
    }

    static func remove(_ url: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: url)
    }

 /// Stable FNV-1a 64-bit hash for file names (Swift's `hashValue` is per-process
 /// randomized, so it must never be used for on-disk identity).
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
