// MacProfileController.swift — 多 Mac 的 App 层控制器（技术方案 DD-01/03/04/06/08/09/10；AC-08/12/13/14/15/16/17/19/20/21）。
//
// 职责：档案列表 / 当前档案 / 切换 / 添加（归并）/ 改名 / 解绑分流 / 推送落地 / 非当前档案探测调度的
// 唯一入口。界面层（IMP-7）只读它暴露的状态、调它的方法，不直接碰 `MacProfileStore` / `LinkService.bind`。
//
// 真值：
// - 档案列表与 current：`MacProfileStore`（Keychain `device-credentials-multi`）。这里的 `profiles` / `current`
//   是它的同步镜像：store 被 `LinkService` / `MacHealthProbe` 写过之后（连接结果、电脑名、lastSeenAt），
//   由 `syncFromStore()` 刷回来（挂在 link / probe 的变更信号上，下一次 runloop 执行）。
// - 连接：`LinkService`（`bind` / `unbind` / `boundProfileId` / `phase`）。本类不写连接状态，只决定「绑到谁」。
// - 非当前档案的在线标记：`MacHealthProbe`；当前档案按 `LinkService.phase`。
// - 用户可见结果：`toast`（提示条：已添加 / 已解绑）、`pendingAlert`（系统 alert：AC-21「仍记得本手机」）、
//   `pairingOutcome`（配对面板内嵌卡片：AC-16 被拒 / AC-17 已添加过）。三者都是纯数据，呈现归 IMP-7 / RootView / PairingView。
import Combine
import Foundation
import Observation

// MARK: - 文案（静态，单测逐字断言）

enum MacProfileTexts {
    static let ok = L10n.t("好")
    static let cancel = L10n.t("取消")
    static let retry = L10n.t("重试")
    static let switchToIt = L10n.t("切换到它")

    static let duplicateTitle = L10n.t("这台 Mac 已经添加过")
    static func duplicateMessage(_ name: String) -> String {
        L10n.f("「%@」已在你的列表里，不用再配一次。", name)
    }

    static let rejectedTitle = L10n.t("这台 Mac 已绑定其他手机")
    static let rejectedMessage = L10n.t("请在这台 Mac 的 DSH「DSH-m 手机连接」页点「撤销」，然后再试。")

    static let rememberedTitle = L10n.t("已在这台手机上解绑")
    /// 「仍记得本手机」正文（AC-21）：按原因分三种开头，结尾都是同一句可执行指引。
    static func rememberedMessage(_ name: String, reason: MacRememberedReason) -> String {
        let head: String
        switch reason {
        case .offline: head = L10n.f("「%@」当前离线，仍记得本手机。", name)
        case .oldPlugin: head = L10n.f("「%@」的桌面端版本较旧，无法同步解绑，仍记得本手机。", name)
        case .unreachable, .timedOut: head = L10n.f("「%@」当前联系不上，仍记得本手机。", name)
        }
        return head + L10n.t("换新手机配对前，请在那台 Mac 的「DSH-m 手机连接」页点「撤销」。")
    }

    static func added(_ name: String) -> String { L10n.f("已添加「%@」", name) }
    static func unpaired(_ name: String) -> String { L10n.f("已解绑「%@」", name) }

    static let online = L10n.t("在线")
    static let offline = L10n.t("离线")
    static let disconnected = L10n.t("已断开")
    static let connecting = L10n.t("连接中")
    static let needsRepair = L10n.t("需要重新配对")
    static let unpairedWord = L10n.t("未配对")
    static func reconnecting(_ attempt: Int) -> String { L10n.f("重连中·%lld", attempt) }
    /// 改名弹窗的校验口径（AC-23 / DEF-016）。正文里的静态规则行（AMEND A-6：系统 alert 正文呈现后不可变，稿 #rename 的
    /// 动态红字提示做不到，改为固定一行规则 + 「保存」按 `renameValidation` 禁用）；两个原因串只作校验词汇，不再上屏。
    static let renameRule = L10n.t("名字须为 1–30 个字")
    static let renameEmpty = L10n.t("名字不能为空")
    static let renameTooLong = L10n.t("最多 30 个字")

    static let justNow = L10n.t("刚刚")
    static func minutesAgo(_ n: Int) -> String { L10n.f("%lld 分钟前", n) }
    static func hoursAgo(_ n: Int) -> String { L10n.f("%lld 小时前", n) }
    static func daysAgo(_ n: Int) -> String { L10n.f("%lld 天前", n) }
}

// MARK: - 给界面看的纯数据

/// 提示条的内容（设计稿 `#add-success` `#unpair-done`）。
struct MacToast: Equatable {
    enum Kind: Equatable {
        /// 「已添加「<名字>」」
        case added
        /// 「已解绑「<名字>」」
        case unpaired
    }

    var kind: Kind
    /// 完整文案（已含名字与引号）。
    var text: String
    /// 可选动作标题（nil = 不显示按钮）。
    var actionTitle: String?
    /// 可选动作的目标档案。
    var actionProfileId: UUID?
}

/// 系统弹窗（设计稿 `#unpair-offline`：标题 + 正文 + 「好」）。
struct MacProfileAlert: Equatable, Identifiable {
    var id = UUID()
    var title: String
    var message: String
    var dismissTitle: String = MacProfileTexts.ok
}

/// 配对面板里的结果卡片（设计稿 `#add-rejected` `#add-dup`）：标题 + 正文 + 「取消」/ 主按钮。
struct PairingOutcomeCard: Equatable {
    enum Kind: Equatable {
        /// AC-16：这台 Mac 已绑定其它手机 → 不写档案；主按钮「重试」。
        case rejected
        /// AC-17：这台 Mac 已经添加过 → 凭据已更新；主按钮「切换到它」。
        case duplicate
    }

    var kind: Kind
    var title: String
    var message: String
    var cancelTitle: String
    var confirmTitle: String
    /// `duplicate`：切换目标。
    var profileId: UUID?
}

/// `didPair` 的结果：配对面板据此决定关不关自己。
enum PairingOutcome: Equatable {
    /// 新建了档案并已切过去（AC-15）。
    case added(UUID)
    /// 已有同 hostKey 的档案：凭据已更新，正在展示「已经添加过」卡片（AC-17）。
    case merged(UUID)
    /// 已有且处于「需要重新配对」：凭据已更新并已重新绑定（AC-12「重新配对」的归并）。
    case repaired(UUID)
}

/// 配对被 Mac 拒绝的原因。
enum PairingRejection: Equatable {
    /// 409 `pair/bound`：这台 Mac 已绑定其它手机（AC-16）。
    case bound
}

/// 「只删手机这边」的原因（决定 AC-21 正文的开头）。
enum MacRememberedReason: Equatable {
    /// 这台 Mac 离线（当前未连接且非连接中，或非当前档案最近探测不在线）。
    case offline
    /// 旧插件：`POST /devices/unpair` 返回 404（BASIS-41）。
    case oldPlugin
    /// 网络失败 / 非 2xx 非 404 非 401。
    case unreachable
    /// 8 秒内没有回音。
    case timedOut
}

/// 一次解绑在 Mac 那边的结果。
enum MacUnpairResult: Equatable {
    /// 档案已是「需要重新配对」：没发请求，只删手机这边（Mac 早已撤销本手机）。
    case localOnly
    /// `POST /devices/unpair` 2xx：两边都解除（AC-20）。
    case both
    /// 401 `auth/revoked`：Mac 早已撤销本手机，同 `needsRepair` 处理。
    case revoked
    /// 404 / 网络失败 / 超时 / 离线：只删手机这边并提示「仍记得本手机」（AC-21）。
    case remembered(MacRememberedReason)

    /// 用户可见结果是否是「仍记得本手机」的 alert。
    var isRemembered: Bool {
        if case .remembered = self { return true }
        return false
    }
}

// MARK: - 控制器

@MainActor
@Observable
final class MacProfileController {

    private typealias Texts = MacProfileTexts

    /// 解绑确认文案用的「状态类别」（IMP-7 的 AC-19 三种确认文案据此选）。
    enum UnpairConfirmationKind: Equatable {
        case online
        case offline
        case needsRepair
    }

    private enum UnpairError: Error {
        case timedOut
    }

    // MARK: 给界面的状态

    /// 全部档案（store 顺序 = 添加先后；菜单 / 设置按这个顺序渲染）。真值：Keychain 档案列表。
    private(set) var profiles: [MacProfile] = []
    /// 当前档案 = `lastUsedAt` 最大者（AC-08）；只在切换 / 解绑 / 添加成功时改变。
    private(set) var current: MacProfile?
    /// App Review Demo：假档案只存在于内存，不写 `MacProfileStore`（Keychain）。
    private var demoProfile: MacProfile?
    var isDemoMode: Bool { demoProfile != nil }
    /// 最近一次探测在线的非当前档案（IMP-7 画二值状态点用）。
    private(set) var probeOnline: Set<UUID> = []
    /// 提示条（已添加 / 已解绑）；自动消失。
    var toast: MacToast?
    /// 系统弹窗（AC-21）；RootView 用 `.alert` 呈现，点「好」后调 `dismissAlert()`。
    private(set) var pendingAlert: MacProfileAlert?
    /// 配对面板里的结果卡片（AC-16 / AC-17）；配对面板按它渲染，按钮调 `confirmPairingOutcome()` / `cancelPairingOutcome()`。
    private(set) var pairingOutcome: PairingOutcomeCard?
    /// 切换后的交叉淡入窗口（约 0.2 秒，IMP-7 据此做过渡）。
    private(set) var isTransitioning = false
    /// 有档案时配对页以 sheet 呈现（AC-14）；无档案时 RootView 整页显示、不用这个标记。
    private(set) var showPairingSheet = false
    /// 配对面板由谁呈现（DEF-014）。设置页自己在场时根层的 sheet 呈现不了（会被延迟到设置收起之后），
    /// 所以从设置页进入的配对由 `SettingsView` 叠在自己上面呈现；其余入口（头部菜单「添加 Mac…」、
    /// 横幅「重新配对」、`AppModel`）仍由 RootView 呈现。两处绑定互斥，同一时刻只有一处会弹。
    enum PairingSheetOrigin: Equatable {
        case root
        case settings
    }
    private(set) var pairingSheetOrigin: PairingSheetOrigin = .root
    /// 配对成功计数（每次 `didPair` 成功 +1）。`SettingsView` 用它区分「面板因配对成功收起」与「用户取消」：
    /// 前者连设置一起收起回列表看「已添加」提示（稿 #add-success），后者留在设置（TC-14 / TC-27）。
    private(set) var pairingSuccessCount = 0
    /// 解绑请求进行中（最多 8 秒）；界面据此禁用重复操作 / 显示进度。
    private(set) var isUnpairing = false

    // MARK: 回调（AppModel / IMP-7 接）

    /// 切换前调用：IMP-7 在这里把当前列表 / 详情的滚动位置存进内存（DD-04，按档案保存）。
    var onSaveScrollPosition: (() -> Void)?
    /// 打开会话（推送落地用）；参数语义同 `AppModel.handlePushTap(sessionId:)`（nil = 回列表）。
    var onOpenSession: ((String?) -> Void)?
    /// 当前档案将要改变（切换 / 解绑 / 添加）：AppModel 在这里离开旧 Mac 的会话页、清旧 Mac 的会话表。
    var onCurrentWillChange: ((MacProfile?) -> Void)?
    /// 当前档案已改变：AppModel 在这里决定 `route`（nil = 没有档案了 → 配对页）。
    var onCurrentDidChange: ((MacProfile?) -> Void)?

    // MARK: 可调参数（测试注入）

    /// 前台期间探测非当前档案的间隔（DD-03：60 秒）。
    var probeInterval: TimeInterval = 60
    /// 解绑请求（取 token + POST）的总预算（DD-10：8 秒）。
    var unpairTimeout: TimeInterval = 8
    /// 提示条停留时长。
    var toastDuration: TimeInterval = 3
    /// 交叉淡入窗口时长。
    var transitionDuration: TimeInterval = 0.2
    /// 解绑 POST 的传输 seam（单测注入；默认 `HTTPSClient`）。入参：目标 origin、Bearer api token。
    var unpairTransport: ((URL, String) async throws -> (status: Int, json: JSONValue?))?

    // MARK: 依赖

    private let store: MacProfileStore
    private let link: LinkService
    /// 非当前档案的探测器（`onProbeSuccess` 在这里接到 `retryPendingPushToken`，IMP-4 移交要点 ①）。
    let probe: MacHealthProbe
    private let now: () -> Date

    private var cancellables = Set<AnyCancellable>()
    private var probeTimerTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var transitionTask: Task<Void, Never>?
    private var isForeground = false
    /// 推送落地：等目标档案连上后要打开的会话（DD-09）。
    private var pendingCrossMacDeepLink: (profileId: UUID, sessionId: String?)?

    /// - Parameters:
    ///   - store: 档案列表（默认进程级 `shared`；单测注入内存实现）。
    ///   - link: 唯一的连接服务（已经按 `current` 自动绑定，IMP-4）。
    ///   - probe: 探测器（默认按同一个 store 新建；单测注入带 seam 的实例）。
    ///   - now: 时钟（测试注入）。
    init(
        store: MacProfileStore = .shared,
        link: LinkService,
        probe: MacHealthProbe? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.link = link
        self.probe = probe ?? MacHealthProbe(profileStore: store)
        self.now = now
        syncFromStore()
        observeLink()
        observeProbe()
    }

    // MARK: - 生命周期

    /// 冷启动调用（`AppModel.init`）：触发首启迁移、把 store 镜像到内存、接好探测补报钩子。
    /// 不再 `bind`：`LinkService.init` 已经绑到 `current`（IMP-4）。真值：`profiles` / `current`（内存）。
    func bootstrap() {
        _ = store.loadOrMigrate()
        syncFromStore()
    }

    // MARK: - App Review Demo（不打真实配对 / 不落 Keychain）

    /// 把假档案镜像进内存（`profiles` / `current`）；`LinkService` 的假通道由
    /// `AppModel` 在通道连上后调 `adoptDemoChannel` 接入。入口仅在「没有真实档案」
    /// 的首启配对页出现，退出后恢复真实 store 内容。
    func enterDemoMode(profile: MacProfile) {
        demoProfile = profile
        profiles = [profile]
        current = profile
    }

    /// 清掉假档案镜像并回到真实 store 的状态（通常为空 → 首启配对页）。
    func exitDemoMode() {
        demoProfile = nil
        profiles = []
        current = nil
        syncFromStore()
    }

    /// 场景回到前台（`AppModel.handleAppBecameActive` / `start`）：立刻探测一轮非当前档案并启动 60 秒周期。
    /// 真值：`probeOnline`、各档案 `lastSeenAt`（由 `MacHealthProbe` 写）。
    func sceneDidBecomeActive() {
        isForeground = true
        probeNonCurrentProfiles()
        startProbeTimer()
    }

    /// 场景进后台（`AppModel.handleAppEnteredBackground`）：停周期探测；在飞的探测让它自然结束。
    func sceneDidEnterBackground() {
        isForeground = false
        stopProbeTimer()
    }

    /// 打开切换菜单（IMP-7）：触发一轮探测，让状态点尽量新。
    func menuDidOpen() {
        guard isForeground else { return }
        probeNonCurrentProfiles()
    }

    // MARK: - 切换

    /// 切换到某台（IMP-7 菜单 / 设置 / 配对面板「切换到它」/ 推送落地）。
    /// 顺序（DD-04）：保存滚动位置 → 通知将切换 → `link.bind`（内部 `touchUsed` 使之成为 current）→ 同步镜像
    /// → 通知已切换 → 过渡标记 → 探测一轮非当前档案。真值：store 的 `lastUsedAt`、`link.boundProfileId`、`current`。
    func switchTo(id: UUID) {
        guard let target = store.profile(id: id) else { return }
        guard target.id != current?.id else { return }
        #if DEBUG
        ScrollRestoreDebugLog.log("SWITCH-ENTER from=\(current?.id.uuidString ?? "nil") to=\(target.id.uuidString)")
        #endif
        onSaveScrollPosition?()
        onCurrentWillChange?(target)
        link.bind(profile: target)
        syncFromStore()
        onCurrentDidChange?(current)
        #if DEBUG
        ScrollRestoreDebugLog.log("SWITCH-DONE current=\(current?.id.uuidString ?? "nil")")
        #endif
        probe.markOffline(target.id)
        beginTransition()
        if isForeground { probeNonCurrentProfiles() }
    }

    // MARK: - 添加 / 配对

    /// 「添加 Mac…」「重新配对」入口（IMP-7 的菜单 / 设置 / 横幅）：有档案 → 置 sheet 标记（AC-14）；无档案时
    /// 配对页本来就在，标记不起作用。同时清掉上一次的结果卡片。
    /// `from`（DEF-014）：从设置页进入传 `.settings`，面板由设置页叠放呈现、取消后留在设置；其余入口默认 `.root`。
    func addMac(from origin: PairingSheetOrigin = .root) {
        pairingOutcome = nil
        pairingSheetOrigin = origin
        showPairingSheet = true
        menuDidOpen()
    }

    /// 配对面板被取消 / 下拉关闭（AC-14）：只收起面板、清结果卡片，不动当前连接与任何档案。
    func dismissPairingSheet() {
        showPairingSheet = false
        pairingOutcome = nil
    }

    /// 配对成功（配对面板 `pair()` / 配对码兑换返回后调）。
    /// 归并（DD-08）：按 `hostKey`（hostId，空则 leafPin）找已有档案 → 有：更新凭据不新建；无：新建
    ///（`computerName` = server.hostName，空则载荷 host.name，仍空则 nil，DD-06）→ 提示「已添加」→ 切过去（AC-15）。
    /// 已有且处于「需要重新配对」（AC-12 的「重新配对」）：凭据被替换后自动重绑（§4：needsRepair → connecting）。
    /// 注意 `LinkService.pair()` 内部的 `adopt` 已经拆掉旧连接且 `boundProfileId == nil`：这里每个分支都要让连接
    /// 重新绑到正确的档案（新建 / 修复 → 绑它；已添加过 → 绑回当前这台）。
    /// 真值：store 的档案列表 / 凭据 / computerName、`current`、`toast`、`pairingOutcome`、`link.boundProfileId`。
    @discardableResult
    func didPair(credentials: PairingCredentials, hostName: String?) -> PairingOutcome {
        let trimmedName = hostName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let computerName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        let hostKey = MacProfile.hostKey(hostId: credentials.hostId, leafPin: credentials.leafPin)
        let existing = store.loadOrMigrate().first { $0.hostKey == hostKey }

        if let existing {
            let wasNeedsRepair = existing.lastOutcome == .needsRepair
            store.update(id: existing.id) { profile in
                profile.credentials = credentials
                if let computerName { profile.computerName = computerName }
                if wasNeedsRepair { profile.lastOutcome = .never }
            }
            let merged = store.profile(id: existing.id) ?? existing
            if wasNeedsRepair {
                closePairingSheetAfterSuccess()
                pairingOutcome = nil
                if existing.id == current?.id {
                    // 当前这台重新配对：凭据已换，重绑即重连（switchTo 对 current 是 no-op）。
                    link.bind(profile: merged)
                    syncFromStore()
                    beginTransition()
                } else {
                    switchTo(id: existing.id)
                }
                onCurrentDidChange?(current)
                return .repaired(existing.id)
            }
            // 已添加过（AC-17）：`adopt` 拆掉了当前连接 → 先把当前这台绑回去（凭据刚更新，传最新值），再出卡片。
            if let currentId = current?.id, let latestCurrent = store.profile(id: currentId) {
                link.bind(profile: latestCurrent)
            }
            syncFromStore()
            pairingOutcome = PairingOutcomeCard(
                kind: .duplicate,
                title: Texts.duplicateTitle,
                message: Texts.duplicateMessage(merged.displayName),
                cancelTitle: Texts.cancel,
                confirmTitle: Texts.switchToIt,
                profileId: existing.id
            )
            return .merged(existing.id)
        }

        let profile = MacProfile(
            credentials: credentials,
            computerName: computerName,
            lastUsedAt: now(),
            lastOutcome: .never
        )
        store.save(store.loadOrMigrate() + [profile])
        onCurrentWillChange?(profile)
        link.bind(profile: profile)
        syncFromStore()
        closePairingSheetAfterSuccess()
        pairingOutcome = nil
        showToast(MacToast(kind: .added, text: Texts.added(profile.displayName)))
        onCurrentDidChange?(current)
        probe.markOffline(profile.id)
        beginTransition()
        if isForeground { probeNonCurrentProfiles() }
        return .added(profile.id)
    }

    /// 配对被 Mac 拒绝（AC-16，409 `pair/bound`）：**不写档案**，只置结果卡片；面板保持打开。
    func didRejectPairing(_ rejection: PairingRejection) {
        switch rejection {
        case .bound:
            pairingOutcome = PairingOutcomeCard(
                kind: .rejected,
                title: Texts.rejectedTitle,
                message: Texts.rejectedMessage,
                cancelTitle: Texts.cancel,
                confirmTitle: Texts.retry,
                profileId: nil
            )
        }
    }

    /// 结果卡片的主按钮：被拒 → 清卡片留在面板里重试；已添加过 → 切到它并收起面板（AC-17）。
    func confirmPairingOutcome() {
        guard let outcome = pairingOutcome else { return }
        pairingOutcome = nil
        switch outcome.kind {
        case .rejected:
            break
        case .duplicate:
            closePairingSheetAfterSuccess()
            if let id = outcome.profileId { switchTo(id: id) }
        }
    }

    /// 结果卡片的「取消」：收起面板，什么都不改。
    func cancelPairingOutcome() {
        dismissPairingSheet()
    }

    /// 配对成功收面板（新建 / 修复 / 「切换到它」）：与用户取消（`dismissPairingSheet`）区分开，
    /// `SettingsView` 据此决定是否连设置一起收起（DEF-014）。
    private func closePairingSheetAfterSuccess() {
        pairingSuccessCount += 1
        showPairingSheet = false
    }

    // MARK: - 改名

    /// 改名（AC-23 的数据侧；IMP-7 的系统 alert 输入框调）。传 nil → 恢复为电脑名；trim 后非空且 ≤ 30 字 → 存别名；
    /// 空串 / 超过 30 字 → 拒绝、返回 false、不写。真值：store 的 `alias`。
    @discardableResult
    func rename(id: UUID, alias: String?) -> Bool {
        guard store.profile(id: id) != nil else { return false }
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed {
            guard Self.renameValidation(trimmed) == nil else { return false }
        }
        store.update(id: id) { profile in
            profile.alias = trimmed
        }
        syncFromStore()
        return true
    }

    /// 改名输入校验（AC-23 / DEF-016，稿 #rename）：trim 后为空 → 「名字不能为空」；超过 30 字 → 「最多 30 个字」；
    /// 否则 nil = 可保存。弹窗的「保存」按钮态与提示文案都读它（纯函数，单测直接调）。
    nonisolated static func renameValidation(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return MacProfileTexts.renameEmpty }
        if trimmed.count > 30 { return MacProfileTexts.renameTooLong }
        return nil
    }

    // MARK: - 解绑

    /// 解绑一台（IMP-7 解绑确认 alert 的确认按钮调）。按档案状态分流（DD-10）：
    /// - `needsRepair` → 不发请求，直接删手机这边并提示「已解绑」；
    /// - 在线（当前已连接 / 正在连接，或非当前档案最近探测成功）→ `POST /devices/unpair`（8 秒预算）：
    ///   2xx 两边解除；401 `auth/revoked` 同 needsRepair；404 / 网络失败 / 超时 → 只删手机这边并提示「仍记得本手机」；
    /// - 离线 → 直接「仍记得本手机」。
    /// 删当前这台：`link.unbind()` → `purgeUserData` → 切到 `lastUsedAt` 次大者；没有档案了 → 停在配对页。
    /// 真值：store（档案 + 分区数据 + token）、`link.boundProfileId`、`current`、`toast` / `pendingAlert`。
    func unpair(id: UUID) async {
        guard !isUnpairing, let profile = store.profile(id: id) else { return }
        let name = profile.displayName
        let wasCurrent = current?.id == id
        isUnpairing = true
        defer { isUnpairing = false }

        let result: MacUnpairResult
        if profile.lastOutcome == .needsRepair {
            result = .localOnly
        } else if isOnline(profile) {
            result = await remoteUnpair(for: profile)
        } else {
            result = .remembered(.offline)
        }

        if wasCurrent {
            onCurrentWillChange?(nil)
            if link.boundProfileId == id { link.unbind() }
            store.purgeUserData(id: id)
            syncFromStore()
            if let next = current {
                link.bind(profile: next)
                syncFromStore()
            }
        } else {
            store.purgeUserData(id: id)
            probe.markOffline(id)
            syncFromStore()
        }
        onCurrentDidChange?(current)

        if profiles.isEmpty {
            showPairingSheet = false
            pairingOutcome = nil
        }
        switch result {
        case .localOnly, .both, .revoked:
            showToast(MacToast(kind: .unpaired, text: Texts.unpaired(name)))
        case .remembered(let reason):
            pendingAlert = MacProfileAlert(
                title: Texts.rememberedTitle,
                message: Texts.rememberedMessage(name, reason: reason),
                dismissTitle: Texts.ok
            )
        }
    }

    /// 点掉系统弹窗（RootView 的「好」）。
    func dismissAlert() {
        pendingAlert = nil
    }

    /// 这台 Mac 现在是否在线（解绑确认文案三选一 + 解绑分流共用同一个判定）：
    /// 当前档案：已连接或正在连接 / 重连；非当前档案：最近一次探测成功。
    func isOnline(_ profile: MacProfile) -> Bool {
        if profile.id == current?.id {
            return link.phase.isConnected || link.phase.isBusy
        }
        return probe.isOnline(profile.id)
    }

    /// 解绑确认文案用的「状态类别」（IMP-7 的 AC-19 三种确认文案据此选）。
    func unpairConfirmationKind(for profile: MacProfile) -> UnpairConfirmationKind {
        if profile.lastOutcome == .needsRepair { return .needsRepair }
        return isOnline(profile) ? .online : .offline
    }

    // MARK: - 推送落地（DD-09）

    /// 点开通知：payload 带 `hostId` 且命中档案 → 不是当前就切过去 → 等它连上再打开会话；无 `hostId`（旧插件）
    /// 或找不到档案 → 沿用现状（在当前连接里打开）。调用：`AppModel`（通知点击 / 冷启动停放回放）。
    func handlePushTap(hostId: String?, sessionId: String?) {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty, let target = profile(byHostId: trimmed) else {
            onOpenSession?(sessionId)
            return
        }
        if target.id != current?.id {
            switchTo(id: target.id)
        }
        if link.phase.isConnected, link.boundProfileId == target.id {
            onOpenSession?(sessionId)
        } else {
            pendingCrossMacDeepLink = (target.id, sessionId)
        }
    }

    // MARK: - 查询 / 展示

    /// 按 hostId 找档案（推送 payload 用）。
    func profile(byHostId hostId: String) -> MacProfile? {
        profiles.first { $0.credentials.hostId == hostId }
    }

    func profile(id: UUID) -> MacProfile? {
        profiles.first { $0.id == id }
    }

    /// 展示名：别名 → 电脑名 → 「Mac」（DEC-24）。
    func displayName(for profile: MacProfile) -> String {
        store.profile(id: profile.id)?.displayName ?? profile.displayName
    }

    /// 状态词（DEC-16 / DD-17）：当前这台按「档案 outcome + 当前轮 reason」决定，不再有「重连中·N」；
    /// 非当前档案只有 在线 / 已断开（从未在线：离线）；`needsRepair` 一律「需要重新配对」。
    func statusWord(for profile: MacProfile) -> String {
        if isDemoMode { return L10n.t("Demo") }
        let fresh = store.profile(id: profile.id) ?? profile
        if fresh.lastOutcome == .needsRepair { return Texts.needsRepair }
        if fresh.id == current?.id {
            return Self.currentStatusWord(phase: link.phase, outcome: fresh.lastOutcome, roundReason: link.activeRoundReason)
        }
        if probe.isOnline(fresh.id) { return Texts.online }
        return fresh.lastSeenAt == nil ? Texts.offline : Texts.disconnected
    }

    /// 当前这台在飞的轮次是否向用户呈现「连接中」（DD-17）：只有首轮（绑定 / 切换 / 冷启动后的第一次尝试）
    /// 与用户主动点「重连」起的轮（reason `manual`）；其它轮（backoff / sceneActive / pageEnter / pathChange）
    /// 进行中不改档案状态。档案还是 `never`（首轮尚未结束，哪怕被前台 / 进页请求重起）也算「连接中」。
    /// 头部胶囊 / 菜单状态点 / 底部横幅共用这一个判定。
    var currentConnectingRound: Bool {
        guard let current, link.phase.isBusy else { return false }
        let outcome = store.profile(id: current.id)?.lastOutcome ?? current.lastOutcome
        return Self.isConnectingRound(reason: link.activeRoundReason, outcome: outcome)
    }

    /// `needsRepair` 永远不是「连接中」（优先于一切：Mac 离线时冷启动仍显示「需要重新配对」）。
    nonisolated static func isConnectingRound(reason: String?, outcome: MacProfileOutcome) -> Bool {
        guard outcome != .needsRepair else { return false }
        return reason == "manual" || outcome == .never
    }

    /// 当前这台的状态词（纯函数，单测直接调；`needsRepair` 由调用方先行分流）。已连上 → 在线；未绑定 → 未配对；
    /// 轮次进行中：「连接中」类轮 → 连接中，其它轮按档案结果（online → 在线，否则已断开，DD-17 不改状态）；
    /// 空闲（手动断开 / 相位已断开）→ 已断开。
    nonisolated static func currentStatusWord(
        phase: LinkService.Phase,
        outcome: MacProfileOutcome,
        roundReason: String?
    ) -> String {
        if outcome == .needsRepair { return Texts.needsRepair }
        if phase.isConnected { return Texts.online }
        if case .needsRepair = phase { return Texts.needsRepair }
        if case .unpaired = phase { return Texts.unpairedWord }
        if phase.isBusy {
            if isConnectingRound(reason: roundReason, outcome: outcome) { return Texts.connecting }
            return outcome == .online ? Texts.online : Texts.disconnected
        }
        return Texts.disconnected
    }

    /// 最近在线的相对时间（「刚刚」「3 天前」…）；从未在线或 `needsRepair` 为 nil（DEC-16：被撤销的不显示时间）。
    func lastOnlineText(for profile: MacProfile) -> String? {
        let fresh = store.profile(id: profile.id) ?? profile
        guard fresh.lastOutcome != .needsRepair, let seen = fresh.lastSeenAt else { return nil }
        return Self.relativeTime(from: seen, to: now())
    }

    /// 相对时间（纯函数，单测直接调）。
    nonisolated static func relativeTime(from date: Date, to reference: Date, calendar: Calendar = .current) -> String {
        let seconds = max(0, reference.timeIntervalSince(date))
        if seconds < 60 { return Texts.justNow }
        if seconds < 3600 { return Texts.minutesAgo(Int(seconds / 60)) }
        if seconds < 86_400 { return Texts.hoursAgo(Int(seconds / 3600)) }
        let days = calendar.dateComponents([.day], from: date, to: reference).day ?? Int(seconds / 86_400)
        if days < 7 { return Texts.daysAgo(days) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        return formatter.string(from: date)
    }

    // MARK: - 探测调度（DD-03）

    /// 对每个非当前档案发一次 `/health` 探测（并行，各自 3 秒预算）。成功 → `MacHealthProbe` 写 `lastSeenAt` 并经
    /// `onProbeSuccess` 补报 token（IMP-4）；失败只置灰。真值：`probeOnline`、`lastSeenAt`、Mac 侧 `devices.json` 的 pushToken。
    func probeNonCurrentProfiles() {
        let currentId = current?.id
        for profile in profiles where profile.id != currentId {
            let latest = store.profile(id: profile.id) ?? profile
            Task { [probe] in await probe.probe(profile: latest) }
        }
    }

    // MARK: - 内部：同步 / 观察

    /// 把 store 的最新状态刷到内存镜像（link / probe 写过 store 之后、本类每次改动之后）。
    func syncFromStore() {
        // Demo 档案只在内存：不能被 store 镜像覆盖（连接状态变化会高频触发这里）。
        if let demoProfile {
            if profiles != [demoProfile] { profiles = [demoProfile] }
            if current != demoProfile { current = demoProfile }
            return
        }
        let latest = store.loadOrMigrate()
        if latest != profiles { profiles = latest }
        let latestCurrent = store.current
        if latestCurrent != current { current = latestCurrent }
    }

    private func observeLink() {
        link.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncFromStore()
                self.replayCrossMacDeepLinkIfNeeded()
            }
            .store(in: &cancellables)
        // 连接成功后 `refreshHostName()` 才异步写电脑名（IMP-4）：晚一点再同步一次，头部就能从「Mac」换成电脑名（DEC-24）。
        link.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self, phase.isConnected else { return }
                for delay in [0.4, 1.2] {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        self?.syncFromStore()
                    }
                }
                self.replayCrossMacDeepLinkIfNeeded()
            }
            .store(in: &cancellables)
    }

    private func observeProbe() {
        probe.onProbeSuccess = { [weak self] profile in
            guard let self else { return }
            Task { await self.link.retryPendingPushToken(for: profile) }
        }
        probe.$onlineProfileIds
            .receive(on: RunLoop.main)
            .sink { [weak self] online in
                guard let self else { return }
                if online != self.probeOnline { self.probeOnline = online }
                self.syncFromStore()
            }
            .store(in: &cancellables)
    }

    /// 推送落地：等目标档案连上后再打开会话（沿用现有「未连接时挂起、连上回放」）。
    private func replayCrossMacDeepLinkIfNeeded() {
        guard let pending = pendingCrossMacDeepLink,
              link.phase.isConnected, link.boundProfileId == pending.profileId else { return }
        pendingCrossMacDeepLink = nil
        onOpenSession?(pending.sessionId)
    }

    private func startProbeTimer() {
        guard probeTimerTask == nil else { return }
        let interval = max(1, probeInterval)
        probeTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isForeground else { continue }
                self.probeNonCurrentProfiles()
            }
        }
    }

    private func stopProbeTimer() {
        probeTimerTask?.cancel()
        probeTimerTask = nil
    }

    private func showToast(_ toast: MacToast) {
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            let duration = (self?.toastDuration ?? 3) * 1_000_000_000
            try? await Task.sleep(nanoseconds: UInt64(max(0, duration)))
            guard let self, !Task.isCancelled, self.toast == toast else { return }
            self.toast = nil
        }
    }

    private func beginTransition() {
        isTransitioning = true
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.transitionDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.isTransitioning = false
        }
    }

    // MARK: - 内部：解绑请求

    /// 取 token + POST，整体 8 秒预算；token 阶段的 `auth/revoked` 也算 Mac 早已撤销本手机。
    private func remoteUnpair(for profile: MacProfile) async -> MacUnpairResult {
        do {
            return try await withDeadline(unpairTimeout) { [self] in
                try await postUnpair(profile, forceRefresh: false)
            }
        } catch {
            if case UnpairError.timedOut = error { return .remembered(.timedOut) }
            if LinkService.isAuthRevoked(error) { return .revoked }
            return .remembered(.unreachable)
        }
    }

    /// `POST /devices/unpair`（Bearer api token，无正文）。401 非 revoked → 重新取一次 token 再试一次（DD-10）。
    private func postUnpair(_ profile: MacProfile, forceRefresh: Bool) async throws -> MacUnpairResult {
        let credentials = profile.credentials
        guard let origin = credentials.originURL else { return .remembered(.unreachable) }
        let apiToken: String
        do {
            apiToken = try await link.oneTimeAPIToken(for: credentials, forceRefresh: forceRefresh)
        } catch {
            if LinkService.isAuthRevoked(error) { return .revoked }
            throw error
        }
        let (status, json) = try await deliver(origin: origin, apiToken: apiToken, credentials: credentials)
        let code = json?["error"]?.stringValue ?? ""
        if (200..<300).contains(status) { return .both }
        if status == 401 {
            if code == "auth/revoked" { return .revoked }
            if !forceRefresh { return try await postUnpair(profile, forceRefresh: true) }
            return .remembered(.unreachable)
        }
        if status == 404 { return .remembered(.oldPlugin) }
        return .remembered(.unreachable)
    }

    /// 真实传输：`HTTPSClient` 直发（插件成功回 204 无正文，`unaryJSON` 的 JSON 解析会把 204 当成非 JSON 报错，
    /// 所以这里不走它）；单测走 `unpairTransport` seam。
    private func deliver(origin: URL, apiToken: String, credentials: PairingCredentials) async throws -> (status: Int, json: JSONValue?) {
        if let seam = unpairTransport {
            return try await seam(origin, apiToken)
        }
        guard let host = origin.host, !host.isEmpty else {
            throw LinkError.transport(L10n.f("origin 无可解析 host: %@", origin.absoluteString))
        }
        let request = HTTPRequest(
            method: "POST",
            path: "/devices/unpair",
            headers: [
                "accept": "application/json",
                "authorization": "Bearer \(apiToken)",
            ],
            body: Data()
        )
        let response = try await HTTPSClient(
            host: host,
            port: UInt16(origin.port ?? 443),
            leafPin: credentials.leafPin,
            caCertBase64: credentials.caCertBase64
        ).perform(request, timeout: unpairTimeout)
        return (response.status, try? JSONValue.jsonObject(from: response.body))
    }

    /// 给一段 async 操作加总预算；超时抛 `UnpairError.timedOut`，先完成的赢、另一个被取消。
    private func withDeadline<T>(_ seconds: TimeInterval, _ operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                throw UnpairError.timedOut
            }
            guard let first = try await group.next() else { throw UnpairError.timedOut }
            group.cancelAll()
            return first
        }
    }
}
