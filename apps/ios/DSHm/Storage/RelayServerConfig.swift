import Foundation

/// App-side configuration of the user's self-hosted DSH-m relay server (M2a).
///
/// Wire form, printed once by `dshm-relay init` and scanned/pasted by the user:
/// `dshm-relay://<host>:<port>?pin=<b64url cert DER sha256>&v=1`
///
/// The pin is the SHA-256 of the relay leaf certificate **DER** (the same pin
/// format `HTTPSClient`/`PinnedTLS` consumes). It is not a secret, but it must be
/// validated before any lookup call: a wrong pin makes the TLS handshake fail
/// closed instead of trusting an impostor relay.
struct RelayServerConfig: Codable, Equatable {
 /// Normalized `https://<host>:<port>` control/lookup origin.
    var origin: String
 /// Lowercase hex SHA-256 of the relay leaf certificate DER.
    var pin: String
 /// Config schema version (`v` query item); M2a understands `1` only.
    var version: Int

    var originURL: URL? { URL(string: origin) }
    var host: String? { originURL?.host }
    var port: UInt16? { originURL.flatMap { UInt16($0.port ?? 443) } }
    var displayTarget: String {
        guard let host, let port else { return origin }
        return "\(host):\(port)"
    }
    var shortPin: String { String(pin.prefix(16)) + "…" }

    static let scheme = "dshm-relay"
    static let supportedVersion = 1

    /// `dshm-relay://` 配置串（DD-16 服务器列表每项保存的形式；`parse` 可还原）。
    /// 端口只在 origin 显式带端口时写出，与 `parse` 对 443 的默认保持一致。
    var configString: String {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = host ?? ""
        if let port { components.port = Int(port) }
        components.queryItems = [
            URLQueryItem(name: "pin", value: pin),
            URLQueryItem(name: "v", value: String(version)),
        ]
        return components.url?.absoluteString ?? origin
    }

    static func looksLikeRelayConfig(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.lowercased().hasPrefix(scheme + "://")
    }

 /// Parses a `dshm-relay://` string. Returns nil when the text is not a relay
 /// config at all (callers fall back to pairing-payload parsing); an invalid
 /// relay config returns a failure with a localized reason.
    static func parse(_ text: String) -> Result<RelayServerConfig, RelayConfigError>? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeRelayConfig(trimmed) else { return nil }
        guard var components = URLComponents(string: trimmed) else {
            return .failure(.malformed)
        }
        guard let rawHost = components.host,
              !rawHost.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure(.missingHost)
        }
        let port: Int
        if let parsedPort = components.port {
            guard parsedPort > 0, parsedPort <= 65_535 else {
                return .failure(.invalidPort(String(parsedPort)))
            }
            port = parsedPort
        } else {
            port = 443
        }
        let queryItems = components.queryItems ?? []
        let pinText = queryItems.first(where: { $0.name == "pin" })?.value
        guard let pinText, !pinText.isEmpty else { return .failure(.missingPin) }
        let pin: String
        if let normalized = PinFormat.normalize(pinText) {
            pin = normalized
        } else if let fromBase64URL = PinFormat.hexFromBase64URL(pinText) {
            pin = fromBase64URL
        } else {
            return .failure(.invalidPin)
        }
        var version = supportedVersion
        if let versionText = queryItems.first(where: { $0.name == "v" })?.value, !versionText.isEmpty {
            guard let parsed = Int(versionText) else { return .failure(.unsupportedVersion(versionText)) }
            guard parsed == supportedVersion else { return .failure(.unsupportedVersion(versionText)) }
            version = parsed
        }
        components.scheme = "https"
        components.port = port
        components.path = ""
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        guard let originURL = components.url else { return .failure(.malformed) }
        var origin = originURL.absoluteString
        while origin.hasSuffix("/") { origin.removeLast() }
        return .success(RelayServerConfig(origin: origin, pin: pin, version: version))
    }

 /// Builds a config from the optional top-level `relay` object the Mac plugin
 /// embeds in the signed pairing payload (`{origin,pin,v}`).
    static func parse(relayObject value: JSONValue?) -> RelayServerConfig? {
        guard let object = value?.objectValue else { return nil }
        guard let origin = object["origin"]?.stringValue,
              let pinText = object["pin"]?.stringValue,
              !origin.isEmpty, !pinText.isEmpty else { return nil }
        let pin: String
        if let normalized = PinFormat.normalize(pinText) {
            pin = normalized
        } else if let fromBase64URL = PinFormat.hexFromBase64URL(pinText) {
            pin = fromBase64URL
        } else {
            return nil
        }
        var normalizedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalizedOrigin.hasSuffix("/") { normalizedOrigin.removeLast() }
        guard let url = URL(string: normalizedOrigin),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        let version = object["v"]?.intValue.map(Int.init) ?? supportedVersion
        guard version == supportedVersion else { return nil }
        return RelayServerConfig(origin: normalizedOrigin, pin: pin, version: version)
    }

 /// Builds a config from a parsed unsigned `PairingRelay` payload field.
    static func from(payloadRelay relay: PairingRelay?) -> RelayServerConfig? {
        guard let relay else { return nil }
        var object: [String: JSONValue] = [:]
        if let origin = relay.origin { object["origin"] = .string(origin) }
        if let pin = relay.pin { object["pin"] = .string(pin) }
        if let version = relay.v { object["v"] = .int(Int64(version)) }
        return parse(relayObject: .object(object))
    }
}

enum RelayConfigError: Error, Equatable {
    case missingHost
    case invalidPort(String)
    case missingPin
    case invalidPin
    case unsupportedVersion(String)
    case malformed

    var message: String {
        switch self {
        case .missingHost:
            return L10n.t("服务器配置缺少地址（host）")
        case .invalidPort(let value):
            return L10n.f("服务器配置端口无效：%@", value)
        case .missingPin:
            return L10n.t("服务器配置缺少证书 pin")
        case .invalidPin:
            return L10n.t("服务器配置证书 pin 格式不正确")
        case .unsupportedVersion(let value):
            return L10n.f("服务器配置版本不支持：%@", value)
        case .malformed:
            return L10n.t("服务器配置格式不正确")
        }
    }
}

/// 服务器配置列表的一项（DD-16）：结构化配置 + `dshm-relay://` 配置串。
///
/// 写：App（配对载荷里的控制面配置、用户手输 / 扫码、首启迁入旧单条）；读：App。
/// 真值在 UserDefaults 键 `relayServerConfigs`（整个列表一个 JSON）。`config` 是
/// 原样保存的结构化值（`load()` 返回它，保证与写入时逐字段相等）；`configString` 是
/// 展示 / 再次导入用的配置串。「哪些 Mac 在用」不落盘，由档案 origin 推导。
struct RelayServerEntry: Codable, Equatable {
    var config: RelayServerConfig
    var configString: String

    init(config: RelayServerConfig) {
        self.config = config
        self.configString = config.configString
    }

    /// 对外地址的主机名；归并（同主机替换）按它比对。
    var host: String { config.host ?? config.origin }
}

/// Non-secret persistence for the configured relay servers (UserDefaults).
///
/// 多 Mac（DD-16 / AC-18）：单条 → 列表（键 `relayServerConfigs`）。首启列表尚未
/// 初始化且旧键 `relayServerConfig` 有值 → 迁入为第 1 项；旧键保留、只读、之后不再写
///（旧版 App 回滚后仍能读到）。旧的 `load` / `save` / `adoptControlPlane` 保留为
/// 「第 1 项」的薄封装，既有调用方不必改。
enum RelayConfigStore {
    /// 旧版单条配置的键（只读；迁移来源）。
    static let key = "relayServerConfig"
    /// 列表的键。**存在即真相**——哪怕是空数组也代表「用户删光了」，不再迁入旧键。
    static let listKey = "relayServerConfigs"

    // MARK: - 列表（DD-16）

    /// 全部服务器（首启迁入旧键）。写：`saveList`；读：配对面板「远程服务器」选择器。
    static func loadList(defaults: UserDefaults = .standard) -> [RelayServerEntry] {
        if let data = defaults.data(forKey: listKey) {
            return (try? JSONDecoder().decode([RelayServerEntry].self, from: data)) ?? []
        }
        // 从未初始化：旧键有值且能解析 → 第 1 项；旧键本身不动。
        var entries: [RelayServerEntry] = []
        if let legacy = loadLegacy(defaults: defaults) {
            entries = [RelayServerEntry(config: legacy)]
        }
        saveList(entries, defaults: defaults)
        return entries
    }

    /// 整体替换列表。即使为空也会落盘（标记「已初始化」，旧键不再复活）。
    @discardableResult
    static func saveList(_ entries: [RelayServerEntry], defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(entries) else { return false }
        defaults.set(data, forKey: listKey)
        return true
    }

    /// 同主机替换、否则追加。写：用户添加 / 修改一台服务器。返回它是否已成为第 1 项。
    @discardableResult
    static func upsert(_ config: RelayServerConfig, defaults: UserDefaults = .standard) -> Bool {
        var entries = loadList(defaults: defaults)
        let entry = RelayServerEntry(config: config)
        if let index = entries.firstIndex(where: { $0.host == entry.host }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        return saveList(entries, defaults: defaults)
    }

    /// 按主机删一台。没有这台则无事、返回 true。
    @discardableResult
    static func remove(host: String, defaults: UserDefaults = .standard) -> Bool {
        let entries = loadList(defaults: defaults)
        let remaining = entries.filter { $0.host != host }
        guard remaining.count != entries.count else { return true }
        return saveList(remaining, defaults: defaults)
    }

    /// 列表里是否已有这台（按主机比对）。
    static func contains(_ config: RelayServerConfig, defaults: UserDefaults = .standard) -> Bool {
        let host = config.host ?? config.origin
        return loadList(defaults: defaults).contains { $0.host == host }
    }

    // MARK: - 旧单槽薄封装（第 1 项）
 // TODO(IMP-4/6/7): 迁移到列表后删除

    /// 第 1 项的配置；列表为空为 nil。
    static func load(defaults: UserDefaults = .standard) -> RelayServerConfig? {
        loadList(defaults: defaults).first?.config
    }

    /// 传配置：成为 / 替换第 1 项（其余不动）；传 nil：删掉第 1 项。
    @discardableResult
    static func save(_ config: RelayServerConfig?, defaults: UserDefaults = .standard) -> Bool {
        var entries = loadList(defaults: defaults)
        guard let config else {
            guard !entries.isEmpty else { return true }
            entries.removeFirst()
            return saveList(entries, defaults: defaults)
        }
        let entry = RelayServerEntry(config: config)
        if entries.isEmpty { entries = [entry] } else { entries[0] = entry }
        return saveList(entries, defaults: defaults)
    }

    /// 只读旧键（迁移来源；之后任何路径都不再写它）。
    private static func loadLegacy(defaults: UserDefaults) -> RelayServerConfig? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(RelayServerConfig.self, from: data)
    }

 /// Validates the relay config advertised by a freshly paired Mac's **signed**
 /// payload, without saving it (spec §3 A3 / D1+D2).
 ///
 /// The top-level `relay` object is the **control plane** config (a config for
 /// the relay server itself: origin = control origin, pin = relay certificate
 /// pin). It must never be persisted when it actually points at one of the
 /// payload's data-plane endpoints: an old plugin (D1) wrote the Mac's bridge
 /// data origin there, and saving that makes every later `/v1/lookup` fail the
 /// TLS pin check ("服务器配置与服务器不匹配"). Rejecting it here means a legacy
 /// bad config can never be written again, and the stored config self-heals on
 /// the next QR pairing.
    static func controlPlaneConfig(from payload: PairingPayload) -> RelayServerConfig? {
 // Spec P2-2: only a signed payload may write the relay config. Callers
 // verify the Ed25519 signature before adopting; this guard is defence in
 // depth so the unsigned manual-payload path can never persist one either.
        guard payload.isSigned else { return nil }
        guard let config = RelayServerConfig.from(payloadRelay: payload.relay) else { return nil }
        guard let originURL = config.originURL,
              originURL.scheme?.lowercased() == "https",
              let host = originURL.host, !host.isEmpty else { return nil }
 // Legacy bridge semantics: `relay.origin` equals a Mac data endpoint.
        let dataOrigins = payloadDataOriginStrings(payload)
        let normalized = normalizedOrigin(config.origin)
        for dataOrigin in dataOrigins where normalizedOrigin(dataOrigin) == normalized {
            return nil
        }
        return config
    }

 /// Adopts (validates + persists) the control-plane relay config from a signed
 /// pairing payload. Returns the saved config, or nil when the payload carries
 /// none / an invalid one (an existing config is left untouched in that case).
    @discardableResult
    static func adoptControlPlane(from payload: PairingPayload, defaults: UserDefaults = .standard) -> RelayServerConfig? {
        guard let config = controlPlaneConfig(from: payload) else { return nil }
        save(config, defaults: defaults)
        return config
    }

 /// Backwards-compatible name for `adoptControlPlane(from:)` (the redeem path
 /// keeps its original call site, spec §3 A3).
    @discardableResult
    static func capture(from payload: PairingPayload, defaults: UserDefaults = .standard) -> RelayServerConfig? {
        adoptControlPlane(from: payload, defaults: defaults)
    }

 /// Every data-plane origin the payload advertises: `endpoints[].url`,
 /// `origins[]` and the legacy flat `origin` field.
    private static func payloadDataOriginStrings(_ payload: PairingPayload) -> [String] {
        var values: [String] = []
        values.append(contentsOf: payload.endpoints?.compactMap { $0.url } ?? [])
        values.append(contentsOf: payload.origins ?? [])
        if let origin = payload.origin { values.append(origin) }
        return values
    }

 /// Lowercased origin without a trailing slash (comparison key only).
    private static func normalizedOrigin(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
