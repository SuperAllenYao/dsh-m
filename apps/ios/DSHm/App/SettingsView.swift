import SwiftUI
import UIKit
import UserNotifications

/// Settings (v5.1+ / 体验收尾 task-2): connection management + diagnostics,
/// remote relay server, push permission/registration, local cache, language,
/// version/device info, and destructive-action confirmations.
struct SettingsView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var showRelayConfig = false
    /// 远程服务器列表（IMP-1 `RelayConfigStore.loadList()`）；配置页返回后刷新。
    @State private var relayEntries: [RelayServerEntry] = RelayConfigStore.loadList()

 // MARK: - Phase 2 (设置页完善) local UI state

    // 多 Mac（IMP-7；读 `app.macController`）
    /// 正在看详情的那台（稿 #mac-detail #mac-detail-other #mac-detail-repair）；空 = 设置首页。
    @State private var macPath: [MacDetailRoute] = []
    #if DEBUG
    /// IMP-7 截图自测：设置页出现后直接推进到这台的详情（`-DSHM_DEBUG_SCENE mac-detail*`）。
    private let debugInitialRoute: MacDetailRoute?
    #endif

    init() {
        #if DEBUG
        debugInitialRoute = nil
        #endif
    }
    #if DEBUG
    init(debugInitialRoute: MacDetailRoute?) {
        self.debugInitialRoute = debugInitialRoute
    }
    #endif
    /// 改名弹窗目标（稿 #rename / #rename-alias）。
    @State private var renameTarget: MacProfile?
    @State private var renameDraft = ""
    /// 解绑确认弹窗目标（稿 #unpair / #unpair-offline-confirm / #unpair-repair-confirm）。
    @State private var unpairTarget: MacProfile?
    /// DEF-014：设置页叠放的配对面板打开时的「配对成功计数」，收起时与当前值比较，不同 = 这次是配对成功。
    @State private var pairingSuccessCountAtOpen = 0
    /// 改名提示（视图自己计时约 3 秒）。
    @State private var localToast: String?
    @State private var localToastTask: Task<Void, Never>?
    @State private var showClearCacheConfirm = false
 /// System notification authorization, read via getNotificationSettings().
    @State private var notificationAuthorization: UNAuthorizationStatus?
 /// Bytes on disk under the current profile's cache partition; nil = not readable yet.
    @State private var cacheBytes: Int64?

    var body: some View {
        NavigationStack(path: $macPath) {
            ScrollView {
                // AC-09 / DD-10：七个分组并成四个（连接 / 通知 / 数据与诊断 / 语言与关于），入口一个不删。
                VStack(alignment: .leading, spacing: SettingsMetrics.groupSpacing) {
                    connectionSection
                    notificationSection
                    dataSection
                    languageAboutSection
                }
                .padding(Theme.Spacing.pageInset)
            }
            .background(Theme.Palette.background.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .accessibilityIdentifier("settings-close")
                }
            }
            // 多 Mac：点某台进详情（DEC-19）；按 id 重新找档案，被解绑时自动回设置首页。
            .navigationDestination(for: MacDetailRoute.self) { route in
                MacDetailView(
                    route: route,
                    renameTarget: $renameTarget,
                    renameDraft: $renameDraft,
                    unpairTarget: $unpairTarget
                )
                .environmentObject(app)
            }
        }
        .presentationDetents([.large])
        .sheet(isPresented: $showRelayConfig) {
            RelayServerConfigView { _ in
                relayEntries = RelayConfigStore.loadList()
            }
        }
        // DEF-014：从设置页「添加 Mac」/ 详情「重新配对」进入的配对面板由设置页自己叠放呈现——根层（RootView）的 sheet
        // 在设置 sheet 在场时呈现不了，只会等设置收起后才弹。取消 / 下拉 → 留在设置（TC-14 / TC-27）；
        // 配对成功 → 面板收起后连设置一起收起，回列表看「已添加」提示（稿 #add-success）。
        .sheet(isPresented: settingsPairingSheetPresented, onDismiss: {
            if app.macController.pairingSheetOrigin == .settings,
               app.macController.pairingSuccessCount != pairingSuccessCountAtOpen {
                dismiss()
            }
        }) {
            PairingView()
                .environmentObject(app)
        }
        .onChange(of: app.macController.showPairingSheet) { _, shown in
            // 面板打开那一刻记下成功计数，收起时据此区分「配对成功」与「取消」。
            if shown, app.macController.pairingSheetOrigin == .settings {
                pairingSuccessCountAtOpen = app.macController.pairingSuccessCount
            }
        }
        .onAppear {
            relayEntries = RelayConfigStore.loadList()
        }
        .task {
            await refreshNotificationAuthorization()
            refreshCacheSize()
        }
        #if DEBUG
        .task {
            // IMP-7 截图自测：等设置首页画出后再推进到详情。
            guard let route = debugInitialRoute else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            macPath = [route]
        }
        #endif
        // 改名弹窗（AC-23，稿 #rename）：与列表页「···」里那个同一套（DEF-016：空 / 超 30 字提示进正文、「保存」禁用）。
        .alert(
            L10n.t("给这台 Mac 起个名字"),
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            ),
            presenting: renameTarget
        ) { profile in
            TextField(L10n.t("名字"), text: $renameDraft)
                .accessibilityIdentifier("rename-field")
            Button(L10n.t("取消"), role: .cancel) {}
                .accessibilityIdentifier("rename-cancel")
            if profile.alias != nil {
                Button(L10n.t("恢复为电脑名")) { restoreComputerName(profile) }
                    .accessibilityIdentifier("rename-restore")
            }
            Button(L10n.t("保存")) { saveRename(profile) }
                .disabled(!MacSwitcherPresentation.renameSaveEnabled(renameDraft))
                .accessibilityIdentifier("rename-save")
        } message: { _ in
            MacSwitcherPresentation.renameAlertMessage()
        }
        // 解绑确认（AC-19）：选型读 `controller.unpairConfirmationKind(for:)`，确认调 `controller.unpair(id:)`。
        .alert(
            L10n.f("解绑「%@」？", unpairTarget.map(app.macController.displayName(for:)) ?? ""),
            isPresented: Binding(
                get: { unpairTarget != nil },
                set: { if !$0 { unpairTarget = nil } }
            ),
            presenting: unpairTarget
        ) { profile in
            Button(L10n.t("取消"), role: .cancel) {}
                .accessibilityIdentifier("unpair-cancel")
            Button(L10n.t("解绑"), role: .destructive) {
                unpairTarget = nil
                macPath.removeAll()
                Task { await app.macController.unpair(id: profile.id) }
            }
            .accessibilityIdentifier("unpair-confirm")
        } message: { profile in
            Text(MacSwitcherPresentation.unpairConfirmationMessage(
                app.macController.unpairConfirmationKind(for: profile)
            ))
        }
        // 提示条（稿 #add-success #unpair-done）：设置页里改名 / 解绑后也能看到。
        .overlay(alignment: .top) {
            if let text = app.macController.toast?.text ?? localToast {
                MacToastCapsule(text: text)
                    .padding(.top, 40)
                    .onTapGesture { dismissLocalToast(); app.macController.toast = nil }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.macController.toast?.text)
        .animation(.easeInOut(duration: 0.2), value: localToast)
    }

    /// DEF-014：设置页叠放的配对面板的呈现绑定——控制器说「显示」、确实有档案、且来源是设置页（其余来源仍由
    /// RootView 呈现，两处绑定互斥）；用户下拉 / 点取消时经 `dismissPairingSheet()` 只收面板、不动当前连接。
    private var settingsPairingSheetPresented: Binding<Bool> {
        Binding(
            get: {
                let controller = app.macController
                return controller.showPairingSheet
                    && controller.pairingSheetOrigin == .settings
                    && !controller.profiles.isEmpty
            },
            set: { presented in
                if !presented { app.macController.dismissPairingSheet() }
            }
        )
    }

 // MARK: - 连接（AC-09 / DD-10，稿 renders/02-settings.png「规范后 · 连接」）

    /// 连接组 = Mac 列表（每台一行：当前打勾 + 状态点 + 名字 + 尾注）+「添加 Mac」
    /// + 远程服务器（每台服务器一行）+「配置远程服务器」+ 脚注。
    /// 原「Mac」「远程服务器」两个分组并入此组；入口一个不删（DD-10）。
    /// 单台档案时保留原引导句（`settings-mac-single-hint`，与现状一致）。
    private var connectionSection: some View {
        let controller = app.macController
        let profiles = controller.profiles
        let relayRows = RelayServerRows.build(entries: relayEntries, profiles: profiles)
        let relayMacCount = RelayServerRows.usedMacCount(entries: relayEntries, profiles: profiles)
        return VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "连接")
            SettingsCard {
                ForEach(profiles) { profile in
                    if profile.id != profiles.first?.id { SettingsDivider() }
                    // 整行可点、推进到这台的详情（走 NavigationStack 的 path；`navigationDestination(for:)` 解析目标页）。
                    MacRowView(profile: profile) {
                        macPath.append(MacDetailRoute(id: profile.id))
                    }
                }
                if !profiles.isEmpty { SettingsDivider() }
                SettingsRow(
                    label: "添加 Mac",
                    labelIcon: "plus",
                    labelTint: Theme.Palette.accent,
                    // DEF-014：面板由设置页叠放呈现，取消后回到这里。
                    onTap: { controller.addMac(from: .settings) }
                )
                .accessibilityIdentifier("settings-mac-add")
                ForEach(Array(relayRows.enumerated()), id: \.offset) { index, row in
                    SettingsDivider()
                    SettingsRow(
                        label: "远程服务器",
                        value: row.host,
                        mono: true,
                        chevron: true,
                        onTap: { showRelayConfig = true }
                    )
                    .accessibilityIdentifier("settings-relay-row-\(index)")
                }
                SettingsDivider()
                SettingsRow(
                    label: "配置远程服务器",
                    value: RelayServerRows.countLabel(relayMacCount),
                    muted: relayMacCount == 0,
                    chevron: true,
                    onTap: { showRelayConfig = true }
                )
                .accessibilityIdentifier("settings-relay-config")
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
            if profiles.count == 1 {
                SettingsFootnote(text: L10n.t("这台手机可以连接多台 Mac。点「添加 Mac」扫描另一台 Mac 上的配对二维码。"))
                    .padding(.top, SettingsMetrics.footnoteGap)
                    .accessibilityIdentifier("settings-mac-single-hint")
            }
            SettingsFootnote(text: L10n.t("公网配对需要：Mac 插件已连接自建中继服务器，且这里已保存服务器配置（dshm-relay://）。"))
                .padding(.top, SettingsMetrics.footnoteGap)
        }
    }

    // MARK: - 多 Mac：改名 / 解绑弹窗与提示（AC-19 / AC-23；稿 #rename #rename-alias #unpair-*）

    /// 「···」或设置 → Mac → 名称：预填 `alias ?? computerName ?? ""`。
    private func presentRename(for profile: MacProfile) {
        renameDraft = profile.alias ?? profile.computerName ?? ""
        renameTarget = profile
    }

    /// 保存：trim 后非空且 ≤30 字才生效（`controller.rename` 同样校验，false 时把弹窗弹回去让用户改）；
    /// 与电脑名相同 = 恢复为电脑名。
    private func saveRename(_ profile: MacProfile) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let backToComputerName = profile.computerName != nil && trimmed == profile.computerName
        guard app.macController.rename(id: profile.id, alias: backToComputerName ? nil : trimmed) else {
            renameDraft = trimmed
            renameTarget = profile
            return
        }
        renameTarget = nil
        showLocalToast(backToComputerName ? L10n.t("已恢复为电脑名") : L10n.f("已改名为「%@」", trimmed))
    }

    /// 「恢复为电脑名」：别名清空（`controller.rename(alias: nil)`），显示回落到 `computerName`。
    private func restoreComputerName(_ profile: MacProfile) {
        _ = app.macController.rename(id: profile.id, alias: nil)
        renameTarget = nil
        showLocalToast(L10n.t("已恢复为电脑名"))
    }

    /// 改名提示由视图自己计时约 3 秒（controller.toast 只管添加 / 解绑两种）。
    private func showLocalToast(_ text: String) {
        localToast = text
        localToastTask?.cancel()
        localToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(app.macController.toastDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if localToast == text { localToast = nil }
        }
    }

    private func dismissLocalToast() {
        localToastTask?.cancel()
        localToast = nil
    }

 // MARK: - Remote relay server (M2a §5.4)

 // MARK: - 通知（AC-09 / AC-12，稿 renders/02-settings.png「规范后 · 通知与数据」）

    /// 通知组：APNs 状态 / 通知权限 / 审批通知（原「审批动作分类」改称，取值口径不变）/ 设备 token
    /// + 注册模式 / topic / token 指纹（后三行只在已注册时出现）+ 两枚等宽按钮 + 脚注。
    /// 技术值（设备 token / topic / token 指纹）按行规范走堆叠行。
    private var notificationSection: some View {
        let tokenText = app.push.deviceTokenHex.map { String($0.prefix(8)) + "…" } ?? "—"
        return VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "通知")
            SettingsCard {
                SettingsRow(label: "APNs 状态", value: app.push.status.label)
                SettingsDivider()
                SettingsRow(label: "通知权限", value: notificationAuthorizationLabel)
                    .accessibilityIdentifier("settings-notif-permission")
                SettingsDivider()
                SettingsRow(label: "审批通知", value: L10n.t("已注册（允许 / 拒绝）"))
                    .accessibilityIdentifier("settings-notif-category")
                SettingsDivider()
                SettingsRow(label: "设备 token", value: tokenText, mono: true, stack: true)
                    .accessibilityIdentifier("settings-notif-token")
                if let registration = app.push.registration {
                    SettingsDivider()
                    SettingsRow(
                        label: "注册模式",
                        value: (registration.mode ?? "—") + " · " + (registration.environment ?? "—")
                    )
                    .accessibilityIdentifier("settings-notif-mode")
                    SettingsDivider()
                    SettingsRow(label: "topic", value: registration.topic ?? "—", mono: true, stack: true)
                        .accessibilityIdentifier("settings-notif-topic")
                    SettingsDivider()
                    SettingsRow(label: "token 指纹", value: registration.tokenFingerprint ?? "—", mono: true, stack: true)
                        .accessibilityIdentifier("settings-notif-fingerprint")
                }
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
            // 两枚并列按钮等宽（DEC-09 / AC-15）：被拒态换成「去系统设置」。
            HStack(spacing: SettingsMetrics.actionGap) {
                if notificationAuthorization == .denied {
                    SettingsActionButton(title: L10n.t("去系统设置"), action: openSystemSettings)
                        .accessibilityIdentifier("settings-notif-open-settings")
                } else {
                    SettingsActionButton(title: L10n.t("请求通知权限"), action: requestNotificationAuthorization)
                        .accessibilityIdentifier("settings-push-permission")
                }
                SettingsActionButton(
                    title: L10n.t("重新注册"),
                    action: { app.push.reRegister() }
                )
                .disabled(app.push.deviceTokenHex == nil)
                .accessibilityIdentifier("settings-push-reregister")
            }
            .padding(.top, SettingsMetrics.actionGap)
            if notificationAuthorization == .denied {
                Text(L10n.t("系统通知权限已被拒绝，App 内无法再次弹窗授权；请在系统设置中开启通知。"))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, SettingsMetrics.actionGap)
                    .accessibilityIdentifier("settings-notif-denied-hint")
            }
            SettingsFootnote(text: L10n.t("通知仅含类型/工具名与会话 id，不含正文；点击通知打开对应会话。模拟器无法接收真实 APNs（仅真机验证）。"))
                .padding(.top, SettingsMetrics.actionGap)
        }
    }

 // MARK: - 数据与诊断（AC-09 / AC-10，稿 renders/02-settings.png「规范后 · 通知与数据」）

    /// 数据与诊断组：缓存占用 / 清除缓存（值红色「清除」）/ 导出网络日志（组件自带状态机）+ 脚注。
    private var dataSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "数据与诊断")
            SettingsCard {
                SettingsRow(label: "缓存占用", value: cacheSizeText)
                    .accessibilityIdentifier("settings-cache-size")
                SettingsDivider()
                SettingsRow(
                    label: "清除缓存",
                    value: L10n.t("清除"),
                    danger: true,
                    onTap: { showClearCacheConfirm = true }
                )
                .accessibilityIdentifier("settings-cache-clear")
                .confirmationDialog(
                    L10n.t("清除本地缓存？"),
                    isPresented: $showClearCacheConfirm,
                    titleVisibility: .visible
                ) {
                    Button(L10n.t("清除"), role: .destructive) {
                        clearLocalCache()
                    }
                    .accessibilityIdentifier("settings-cache-clear-confirm")
                    Button(L10n.t("取消"), role: .cancel) {}
                        .accessibilityIdentifier("settings-cache-clear-cancel")
                } message: {
                    Text(L10n.t("将清除列表快照与会话窗口快照，不影响配对凭据和远程服务器配置；下次启动会重新从 Mac 加载。"))
                }
                SettingsDivider()
                NetworkLogSettingsSection()
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
            SettingsFootnote(text: L10n.t("仅本机保存，72 小时后自动清理；不含会话内容，不上传。"))
                .padding(.top, SettingsMetrics.footnoteGap)
        }
    }

 // MARK: - 语言与关于（AC-09 / AC-12，稿 renders/02-settings.png「规范后 · 语言与关于」）

    /// 语言与关于组：语言分段控件 + DSH-m / 构建 / 安全连接 / 系统 / 设备名称。
    /// AC-12：Link 协议与传输合并为「安全连接」（只保留 `settings-link-protocol`，原「传输」行连同其标识一起删除）；
    /// 配对设备 / 配对时间移出关于（配对信息保留在 Mac 详情）。
    private var languageAboutSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "语言与关于")
            SettingsCard {
                Picker("语言", selection: $app.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings-language")
                .padding(.vertical, SettingsMetrics.cardPadding - 4)
                SettingsDivider()
                SettingsRow(label: "DSH-m", value: appVersion)
                    .accessibilityIdentifier("settings-app-version")
                SettingsDivider()
                SettingsRow(label: "构建", value: buildConfiguration)
                    .accessibilityIdentifier("settings-build")
                SettingsDivider()
                SettingsRow(label: "安全连接", value: "dsh-m/1 · TLS pin", mono: true)
                    .accessibilityIdentifier("settings-link-protocol")
                SettingsDivider()
                SettingsRow(label: "系统", value: systemVersionText)
                    .accessibilityIdentifier("settings-system")
                SettingsDivider()
                SettingsRow(label: "设备名称", value: AppSettings.deviceName)
                    .accessibilityIdentifier("settings-device-name")
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
        }
    }

 // MARK: - About values

    private var notificationAuthorizationLabel: String {
        guard let status = notificationAuthorization else { return "—" }
        switch status {
        case .authorized: return L10n.t("已允许")
        case .denied: return L10n.t("已拒绝")
        case .notDetermined: return L10n.t("未询问")
        case .provisional, .ephemeral: return L10n.t("临时允许")
        @unknown default: return L10n.t("未知")
        }
    }

    private var cacheSizeText: String {
        guard let cacheBytes else { return "—" }
        guard cacheBytes > 0 else { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    private var buildConfiguration: String {
        #if DEBUG
        return "Debug"
        #else
        return "Release"
        #endif
    }

    private var systemVersionText: String {
        "iOS \(UIDevice.current.systemVersion)"
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return version + " (" + build + ")"
    }

 // MARK: - Actions

    private func requestNotificationAuthorization() {
        app.push.requestAuthorization()
 // The system prompt result is not awaitable here; re-read the settings once
 // the user has had time to answer so the authorization row updates.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await refreshNotificationAuthorization()
        }
    }

    @MainActor
    private func refreshNotificationAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationAuthorization = settings.authorizationStatus
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func refreshCacheSize() {
        cacheBytes = Self.directorySize(at: currentCachePartition)
    }

 /// Removes every file in `Caches/DSHmCache` (list snapshot + render snapshot +
 /// session-window snapshots, across every Mac partition). Pairing credentials
 /// (Keychain) and UserDefaults settings are untouched; these caches are
 /// accelerators and reload from the Mac.
    /// 多 Mac（DD-05）：「清除缓存」只清**当前档案**的分区目录（草稿分区也在里面），其它 Mac 的缓存不动。
    private func clearLocalCache() {
        let directory = currentCachePartition
        if let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for url in items {
                CacheIO.remove(url)
            }
        }
        refreshCacheSize()
    }
    /// 当前档案的分区目录 `Caches/DSHmCache/<id>/`；没有档案时退回缓存根（与 IMP-1 的分区 API 同口径）。
    private var currentCachePartition: URL {
        guard let profileId = app.macController.current?.id else { return CacheIO.cacheRoot() }
        return CacheIO.partitionDirectory(for: profileId)
    }

    private static func directorySize(at directory: URL) -> Int64 {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else { return 0 }
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}

// MARK: - 设置行规范（DD-11 / AC-10；稿 design/index.html 的 `.row-post` / `.card.post`）

/// 设置类页面（设置首页 + Mac 详情）专属度量。**不写进 `Theme`**：本迭代 `Theme.swift` 属于另一任务的写文件白名单；
/// 取值来自已确认稿（`renders/02-settings.png`、`renders/06-macdetail.png` 的 CSS）：
/// 标签列 96、卡内边距 16、行高 ≥40、行内上下 8、堆叠行上下 12、分节标题与卡内文字同一条左边缘。
enum SettingsMetrics {
    /// 标签列定宽（稿 `.row-post .lab{width:96px}`）。
    static let labelWidth: CGFloat = 96
    /// 标签与值的水平间距（稿 `gap:12px`）。
    static let labelValueGap: CGFloat = 12
    /// 卡片内边距（稿 `.card.post{padding:0 16px}`）。
    static let cardPadding: CGFloat = 16
    /// 普通行上下内边距与最小行高（稿 `.row-post{min-height:40px;padding:8px 0}`）。
    static let rowVerticalPadding: CGFloat = 8
    static let rowMinHeight: CGFloat = 40
    /// 堆叠行上下内边距、标签与值间距（稿 `.row-post.stack{padding:12px 0}` + `margin-bottom:4px`）。
    static let stackVerticalPadding: CGFloat = 12
    static let stackLabelGap: CGFloat = 4
    /// 分节标题 → 卡片（稿 `margin-top:8px`）。
    static let sectionCardGap: CGFloat = 8
    /// 分组之间（稿 `.set{gap:12px}`）。
    static let groupSpacing: CGFloat = 12
    /// 卡片 → 脚注（稿 `margin-top:8px`）。
    static let footnoteGap: CGFloat = 8
    /// 卡片 → 并列按钮、按钮 → 说明（稿 `margin-top:12px`、DEC-09 控件与说明 ≥12）。
    static let actionGap: CGFloat = 12
    /// 并列按钮：等高、圆角、等宽（稿 `.pbtn` + `flex:1 1 0`）。
    static let buttonHeight: CGFloat = 32
    static let buttonRadius: CGFloat = 8
    /// 值 → chevron 间距（稿 `.chev{margin-left:6px}`）。
    static let chevronGap: CGFloat = 6
    /// 可点行右侧为 chevron 预留的宽度（chevron 宽约 8 + 间距 6）。
    static let chevronReserve: CGFloat = 14
    /// 生成中行右侧为 spinner 预留的宽度。
    static let busyReserve: CGFloat = 20
}

/// 分节标题：缩进 16，与卡内文字同一条左边缘（稿 `.sect{padding-left:16px}`）。
struct SettingsSectionLabel: View {
    var text: String

    var body: some View {
        SectionLabel(text: text)
            .padding(.leading, SettingsMetrics.cardPadding)
    }
}

/// 设置卡片：surface 底 + 1pt 描边 + 14 圆角，内容左右各 16。
/// 行间分隔线由调用方用 `SettingsDivider` 显式插入（分隔线从标签起点开始，不贯穿卡片）。
struct SettingsCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, SettingsMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
    }
}

/// 行间分隔线：与卡内内容同宽（起点 = 标签起点，不贯穿卡片）。
struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Theme.Palette.border)
            .frame(height: 1)
    }
}

/// 脚注：与卡内文字同一条左边缘（稿 `padding-left:16px`）。
struct SettingsFootnote: View {
    var text: String

    var body: some View {
        Text(text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, SettingsMetrics.cardPadding)
    }
}

/// 统一的「标签—值」行（DD-11 / AC-10）：标签列定宽 96、值 14pt（技术值 12pt 等宽）、值右对齐、
/// 标签与值基线对齐、行高 ≥40；长技术值用堆叠行（标签一行 + 值一行，等宽 12、可换行、不截断）。
/// 可点行保留 chevron 与点击语义（整行命中）。
struct SettingsRow: View {
    var label: String
    var value: Text
    var labelIcon: String?
    var labelTint: Color?
    var mono: Bool
    var muted: Bool
    var danger: Bool
    var stack: Bool
    var chevron: Bool
    var busy: Bool
    var onTap: (() -> Void)?

    init(
        label: String,
        value: String = "",
        mono: Bool = false,
        muted: Bool = false,
        danger: Bool = false,
        labelIcon: String? = nil,
        labelTint: Color? = nil,
        stack: Bool = false,
        chevron: Bool = false,
        busy: Bool = false,
        onTap: (() -> Void)? = nil
    ) {
        self.label = label
        self.value = Text(value)
        self.labelIcon = labelIcon
        self.labelTint = labelTint
        self.mono = mono
        self.muted = muted
        self.danger = danger
        self.stack = stack
        self.chevron = chevron
        self.busy = busy
        self.onTap = onTap
    }

    @ViewBuilder
    var body: some View {
        if let onTap {
            Button(action: onTap) { rowBody }
                .buttonStyle(SettingsRowButtonStyle())
        } else {
            rowBody
        }
    }

    private var rowBody: some View {
        Group {
            if stack {
                stackRow
            } else {
                normalRow
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 普通行：标签与值同一基线，值贴右边缘（有 chevron / spinner 时为其预留）。
    private var normalRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: SettingsMetrics.labelValueGap) {
            labelView
                .frame(width: SettingsMetrics.labelWidth, alignment: .leading)
            valueView
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, SettingsMetrics.rowVerticalPadding)
        .frame(minHeight: SettingsMetrics.rowMinHeight)
        .padding(.trailing, trailingReserve)
        .overlay(alignment: .trailing) { trailingAccessory }
    }

    /// 堆叠行：标签一行 + 值一行（等宽 12、可换行、不截断）。
    private var stackRow: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.stackLabelGap) {
            labelView
            valueView
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, SettingsMetrics.stackVerticalPadding)
    }

    private var labelView: some View {
        HStack(spacing: 6) {
            if let labelIcon {
                Image(systemName: labelIcon)
                    .font(.system(size: 12, weight: .semibold))
            }
            Text(L10n.t(label))
                .font(Theme.Typography.caption)
                .lineLimit(2)
        }
        .foregroundStyle(labelTint ?? Theme.Palette.textSecondary)
    }

    private var valueView: some View {
        value
            .font(mono ? Theme.Typography.mono : Theme.Typography.body)
            .foregroundStyle(danger ? Theme.Palette.danger : (muted ? Theme.Palette.textTertiary : Theme.Palette.textPrimary))
    }

    private var trailingReserve: CGFloat {
        if chevron { return SettingsMetrics.chevronReserve }
        if busy { return SettingsMetrics.busyReserve }
        return 0
    }

    @ViewBuilder
    private var trailingAccessory: some View {
        if chevron {
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
                .accessibilityHidden(true)
        } else if busy {
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.Palette.accent)
        }
    }
}

/// 可点行的按压反馈（行底色轻微提亮，裁到卡片圆角内）。
private struct SettingsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Theme.Palette.surfaceRaised : Color.clear)
    }
}

/// 并列按钮（稿 `.pbtn` + `flex:1 1 0`）：等高 32、圆角 8、等宽；用于通知组两枚按钮与 Mac 详情动作。
struct SettingsActionButton: View {
    var title: String
    var tint: Color = Theme.Palette.textPrimary
    var border: Color = Theme.Palette.borderStrong
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typography.captionMedium)
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .frame(height: SettingsMetrics.buttonHeight)
                .background(
                    Theme.Palette.surfaceRaised,
                    in: RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous)
                        .strokeBorder(border, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous))
        }
        .buttonStyle(SettingsActionButtonStyle())
    }
}

private struct SettingsActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

// MARK: - 多 Mac：设置「远程服务器」分组的行（稿 #settings）

/// 读 `RelayConfigStore.loadList()` 与 `controller.profiles`：每台服务器一行（主机名 + 在用它的 Mac 数），
/// 计数复用 IMP-6 `RelayServerPicker.usedBy` 的推导（候选地址主机名相同即算在用），不另写一套。
enum RelayServerRows {
    struct Row: Equatable {
        var host: String
        var macCount: Int
    }

    static func build(entries: [RelayServerEntry], profiles: [MacProfile]) -> [Row] {
        entries.map { entry in
            Row(host: entry.host, macCount: RelayServerPicker.usedBy(entry, profiles: profiles).count)
        }
    }

    /// 在用到任一台已保存服务器的 Mac 数（去重：同一台 Mac 的候选地址命中多台服务器只算一次）。
    /// 「配置远程服务器」行的值用它，口径与 `build` 的逐项计数同源（`RelayServerPicker.usedBy`）。
    static func usedMacCount(entries: [RelayServerEntry], profiles: [MacProfile]) -> Int {
        var ids = Set<UUID>()
        for entry in entries {
            for profile in RelayServerPicker.usedBy(entry, profiles: profiles) {
                ids.insert(profile.id)
            }
        }
        return ids.count
    }

    /// 「N 台 Mac 在用」；1 台写「1 台 Mac 在用」（英文单复数分开）；0 台写「未配置」（与稿的连接屏副文案一致）。
    static func countLabel(_ count: Int) -> String {
        if count <= 0 { return L10n.t("未配置") }
        return count == 1 ? L10n.t("1 台 Mac 在用") : L10n.f("%lld 台 Mac 在用", count)
    }
}

// MARK: - 多 Mac：设置「Mac」分组的一行（稿 #settings）

/// 读 `controller.current`（打勾）、`controller.statusWord(for:)` + `lastOnlineText(for:)`（尾注）、
/// `controller.probeOnline`（状态点）、`displayName(for:)` 与 `computerName`（副标题：有别名时写电脑名，没拿到写「连上后显示」）。
struct MacRowView: View {
    @EnvironmentObject private var app: AppModel
    let profile: MacProfile
    /// 可选点击（在 `NavigationLink` 里时为 nil，让链接自己接手势）。
    var onTap: (() -> Void)? = nil
    var body: some View {
        let row = rowBody
            .padding(.vertical, SettingsMetrics.rowVerticalPadding)
            // 整行可点：`.plain` 的 NavigationLink 默认只有标签有内容的地方响应点击，行中间的 Spacer 要靠 contentShape 补上。
            .contentShape(Rectangle())
            .accessibilityIdentifier("settings-mac-row-\(profile.id.uuidString)")
        if let onTap {
            row.onTapGesture(perform: onTap)
        } else {
            row
        }
    }

    private var rowBody: some View {
        let controller = app.macController
        let isCurrent = controller.current?.id == profile.id
        let word = controller.statusWord(for: profile)
        let trail = MacSwitcherPresentation.settingsTrail(
            statusWord: word,
            lastOnlineText: controller.lastOnlineText(for: profile)
        )
        let dot = MacSwitcherPresentation.dot(
            isCurrent: isCurrent,
            phase: app.link.phase,
            probeOnline: controller.probeOnline.contains(profile.id),
            lastOutcome: profile.lastOutcome,
            isConnectingRound: isCurrent && controller.currentConnectingRound
        )
        let computer = profile.computerName.flatMap { $0.isEmpty ? nil : $0 }
        return HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.Palette.accent)
                .frame(width: 18)
                .opacity(isCurrent ? 1 : 0)
                .accessibilityHidden(true)
            MacStatusDot(dot: dot, size: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.displayName(for: profile))
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let alias = profile.alias, !alias.isEmpty, let computer {
                    Text(L10n.f("电脑名：%@", computer))
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                } else if computer == nil {
                    Text(L10n.t("电脑名：连上后显示"))
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.xxs)
            if let trail {
                Text(trail)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
                .accessibilityHidden(true)
        }
    }
}

/// 设置 → Mac → 详情的导航目标（按档案 id 重新找档案；`MacProfile` 不是 Hashable，包一层）。
struct MacDetailRoute: Hashable {
    let id: UUID
}

/// Mac 详情（AC-24 / DEC-19，稿 #mac-detail #mac-detail-other #mac-detail-repair）。读 `controller.profile(id:)`、
/// `controller.current`、`controller.statusWord(for:)`（与头部同一套状态词）、`controller.lastOnlineText(for:)`、
/// `controller.isOnline(_:)`；「需要重新配对」的 Mac 不显示最近在线时间。当前这台的连接诊断读 `link`
/// （候选地址 / 连接标识 / 待处理 / 最近错误），其余只读档案凭据。改名 / 解绑弹窗由设置页统一呈现（binding 传上来）。
struct MacDetailView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let route: MacDetailRoute
    @Binding var renameTarget: MacProfile?
    @Binding var renameDraft: String
    @Binding var unpairTarget: MacProfile?
    @State private var showDiagnostics = false
    @State private var didCopyDiagnostics = false

    private var controller: MacProfileController { app.macController }
    private var profile: MacProfile? { controller.profile(id: route.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsMetrics.groupSpacing) {
                if let profile {
                    header(profile)
                    content(profile)
                }
            }
            .padding(Theme.Spacing.pageInset)
        }
        .background(Theme.Palette.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .onAppear { if profile == nil { dismiss() } }
        // 这台被解绑（档案不在了）→ 自动回设置首页。
        .onChange(of: controller.profiles) { _, _ in if profile == nil { dismiss() } }
    }

    /// 稿 `#mac-detail` 的大标题：圆形返回按钮 + Mac 名（26pt 粗体，过长省略号）。
    private func header(_ profile: MacProfile) -> some View {
        HStack(spacing: Theme.Spacing.m) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(Theme.Palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.Palette.border, lineWidth: 1))
            }
            .accessibilityIdentifier("mac-detail-back")
            Text(controller.displayName(for: profile))
                .font(Theme.Typography.display)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.bottom, Theme.Spacing.l)
    }

    /// 设置 → Mac 详情（AC-10 / AC-11 / AC-12；稿 `renders/06-macdetail.png` 左右两屏）。
    /// 行规范与设置首页同一套（`SettingsRow`）：Mac 摘要卡 → 连接诊断卡（收起 = 五行摘要，展开 = 追加五个堆叠行）
    /// → 「查看诊断详情 / 收起诊断详情」与「复制诊断信息」（两态都可见）→ 动作按钮 → 解绑（沿用现状）。
    @ViewBuilder
    private func content(_ profile: MacProfile) -> some View {
        let isCurrent = controller.current?.id == profile.id
        let needsRepair = profile.lastOutcome == .needsRepair
        let word = controller.statusWord(for: profile)
        let lastOnline = needsRepair ? nil : controller.lastOnlineText(for: profile)
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "Mac")
            SettingsCard {
                // 名称：点 → 改名弹窗（AC-23）。
                SettingsRow(label: "名称", value: controller.displayName(for: profile), chevron: true) {
                    renameDraft = profile.alias ?? profile.computerName ?? ""
                    renameTarget = profile
                }
                .accessibilityIdentifier("mac-detail-rename")
                SettingsDivider()
                SettingsRow(label: "电脑名", value: Self.computerName(of: profile) ?? L10n.t("连上后显示"))
                SettingsDivider()
                // 状态：与头部同一套状态词；需要重新配对不显示最近在线（稿 #mac-detail-repair）。
                SettingsRow(
                    label: "状态",
                    value: Self.statusValueText(
                        word: word,
                        lastOnline: lastOnlineText(word: word, lastOnline: lastOnline),
                        needsRepair: needsRepair
                    )
                )
                .accessibilityIdentifier("mac-detail-status")
                SettingsDivider()
                SettingsRow(label: "连接方式", value: Self.linkMethodText(profile))
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
        }
        // 起过别名：多一个「恢复为电脑名」（稿 #rename-alias）。
        if profile.alias != nil {
            Button(L10n.t("恢复为电脑名")) {
                renameDraft = ""
                _ = controller.rename(id: profile.id, alias: nil)
            }
            .font(Theme.Typography.captionMedium)
            .foregroundStyle(Theme.Palette.accent)
            .accessibilityIdentifier("mac-detail-restore-name")
        }
        diagnosticsSection(profile, isCurrent: isCurrent, needsRepair: needsRepair, word: word, lastOnline: lastOnline)
        // 非当前 → 「切换到此 Mac」（稿 #mac-detail-other）；当前且需要重新配对 → 「重新配对」（稿 #mac-detail-repair）；
        // 当前且正常 → 重新连接 / 断开（沿用现状，两枚等宽）。
        if !isCurrent {
            Button {
                controller.switchTo(id: profile.id)
                dismiss()
            } label: {
                Text(L10n.t("切换到此 Mac"))
            }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("mac-detail-switch")
        } else if needsRepair {
            Button {
                // DEF-014：面板由设置页叠放呈现（同「添加 Mac」）；先出详情页，让面板盖在设置首页上。
                controller.addMac(from: .settings)
                dismiss()
            } label: {
                Text(L10n.t("重新配对"))
            }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("mac-detail-repair")
        } else {
            HStack(spacing: SettingsMetrics.actionGap) {
                SettingsActionButton(title: L10n.t("重新连接")) { app.link.reconnectNow() }
                    .accessibilityIdentifier("settings-reconnect")
                SettingsActionButton(title: L10n.t("断开")) { app.link.disconnect(clearCredentials: false) }
                    .accessibilityIdentifier("settings-disconnect")
            }
        }
        // 解绑（AC-19）：红色，确认弹窗由设置页统一呈现；脚注与弹窗共用一份文案。
        Button(role: .destructive) {
            unpairTarget = profile
        } label: {
            Text(L10n.t("解绑这台 Mac"))
        }
        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.danger, border: Theme.Palette.dangerBorder))
        .padding(.top, SettingsMetrics.actionGap)
        .accessibilityIdentifier("mac-detail-unpair")
        Text(MacSwitcherPresentation.unpairConfirmationMessage(controller.unpairConfirmationKind(for: profile)))
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 连接诊断（AC-11 / DD-12）：收起 = 五行摘要；展开 = 追加五个堆叠行（完整地址 / 证书 pin / 完整候选地址 /
    /// 最近错误 / 设备 id），连接标识与配对时间仍是普通行（与确认稿一致）。
    /// 「复制诊断信息」移出展开分支，收起与展开两态都可见。
    private func diagnosticsSection(
        _ profile: MacProfile,
        isCurrent: Bool,
        needsRepair: Bool,
        word: String,
        lastOnline: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionLabel(text: "连接诊断")
            SettingsCard {
                SettingsRow(label: "最近在线", value: needsRepair ? "—" : lastOnlineText(word: word, lastOnline: lastOnline))
                SettingsDivider()
                SettingsRow(label: "候选地址", value: Self.candidateCountText(profile))
                SettingsDivider()
                SettingsRow(label: "连接标识", value: isCurrent ? Self.shortClientId(app.link.clientId) : "—", mono: true)
                SettingsDivider()
                SettingsRow(label: "待处理", value: isCurrent ? Self.pendingCountText(app.link) : "—")
                SettingsDivider()
                SettingsRow(
                    label: "键盘延迟",
                    value: isCurrent ? (KeyboardLatencyProbe.lastMetricsText ?? "—") : "—",
                    mono: true
                )
                if showDiagnostics {
                    SettingsDivider()
                    stackedDetailRows(profile, isCurrent: isCurrent)
                }
            }
            .padding(.top, SettingsMetrics.sectionCardGap)
            // 两态都可见（AC-11）：查看 / 收起诊断详情 与 复制诊断信息 并排（稿中为同一行两个入口）。
            HStack(spacing: SettingsMetrics.cardPadding) {
                Button(showDiagnostics ? L10n.t("收起诊断详情") : L10n.t("查看诊断详情")) {
                    withAnimation(.easeInOut(duration: 0.18)) { showDiagnostics.toggle() }
                }
                .accessibilityIdentifier("settings-diag-toggle")
                Button {
                    UIPasteboard.general.string = diagnosticText(profile)
                    didCopyDiagnostics = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { didCopyDiagnostics = false }
                } label: {
                    Text(didCopyDiagnostics ? L10n.t("已复制") : L10n.t("复制诊断信息"))
                }
                .accessibilityIdentifier("settings-diag-copy")
            }
            .font(Theme.Typography.captionMedium)
            .foregroundStyle(Theme.Palette.accent)
            .padding(.leading, SettingsMetrics.cardPadding)
            .padding(.top, SettingsMetrics.actionGap)
            Text(L10n.t("诊断信息仅包含本机保存的连接元数据（地址 / 证书 pin / 设备 id），不含会话内容。"))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, SettingsMetrics.cardPadding)
                .padding(.top, SettingsMetrics.footnoteGap)
        }
    }

    /// 展开态追加的行（`settings-diag-details`）：五个长技术值走堆叠行，等宽 12、可换行、不截断。
    private func stackedDetailRows(_ profile: MacProfile, isCurrent: Bool) -> some View {
        VStack(spacing: 0) {
            SettingsRow(label: "完整地址", value: profile.credentials.origin, mono: true, stack: true)
            SettingsDivider()
            SettingsRow(label: "证书 pin", value: profile.credentials.leafPin, mono: true, stack: true)
            SettingsDivider()
            SettingsRow(label: "完整候选地址", value: Self.candidateInlineText(profile), mono: true, stack: true)
            SettingsDivider()
            SettingsRow(label: "连接标识", value: isCurrent ? (app.link.clientId ?? "—") : "—", mono: true)
            SettingsDivider()
            SettingsRow(label: "配对时间", value: Self.pairedAtText(profile))
                .accessibilityIdentifier("settings-paired-time")
            SettingsDivider()
            SettingsRow(
                label: "最近错误",
                value: isCurrent && !app.link.statusDetail.isEmpty ? app.link.statusDetail : "—",
                mono: true,
                muted: !(isCurrent && !app.link.statusDetail.isEmpty),
                danger: isCurrent && !app.link.statusDetail.isEmpty,
                stack: true
            )
            SettingsDivider()
            SettingsRow(label: "设备 id", value: profile.credentials.deviceId, mono: true, stack: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-diag-details")
    }

    // MARK: - 取值

    private static func computerName(of profile: MacProfile) -> String? {
        profile.computerName.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 状态值：「<状态词> · <最近在线>」（如「在线 · 刚刚」，与确认稿的单行形态一致）；
    /// 需要重新配对时只显示状态词、不显示最近在线。
    private static func statusValueText(word: String, lastOnline: String?, needsRepair: Bool) -> String {
        guard !needsRepair else { return word }
        return word + " · " + (lastOnline ?? "—")
    }

    /// 最近在线：在线 → 「刚刚」（当前这台优先用 link 的最近连上时间）；其余用 controller 的相对时间；没有 → —。
    private func lastOnlineText(word: String, lastOnline: String?) -> String {
        if word == MacProfileTexts.online {
            if app.macController.current?.id == route.id, let date = app.link.lastConnectedAt {
                let formatter = RelativeDateTimeFormatter()
                formatter.locale = L10n.displayLocale
                formatter.unitsStyle = .short
                return formatter.localizedString(for: date, relativeTo: Date())
            }
            return lastOnline ?? L10n.t("刚刚")
        }
        return lastOnline ?? "—"
    }

    /// 连接方式：按主候选地址的角色判断——中继 = 「远程中转 · 主机名」，否则「局域网」（稿 `m.link` / `m.server`）。
    private static func linkMethodText(_ profile: MacProfile) -> String {
        let host = profile.credentials.originURL?.host
        let local = NetworkPathMonitor.shared.currentLocalIPv4Network()
        switch LinkService.candidateRole(host: host, local: local) {
        case .relay:
            return L10n.f("远程中转 · %@", host ?? "")
        case .lanOther, .lanSameSubnet:
            return L10n.t("局域网")
        }
    }

    private static func candidateCountText(_ profile: MacProfile) -> String {
        var candidates = Set(profile.credentials.originCandidates ?? [])
        candidates.insert(profile.credentials.origin)
        let count = candidates.count
        return count == 0 ? "—" : L10n.f("%lld 个地址", count)
    }

    private static func candidateListText(_ profile: MacProfile) -> String {
        let candidates = profile.credentials.originCandidates ?? []
        return candidates.isEmpty ? "—" : candidates.joined(separator: "\n")
    }

    /// 展开态的「完整候选地址」：一行内以 ` · ` 分隔（可换行，不截断）。
    private static func candidateInlineText(_ profile: MacProfile) -> String {
        let candidates = profile.credentials.originCandidates ?? []
        return candidates.isEmpty ? "—" : candidates.joined(separator: " · ")
    }

    private static func shortClientId(_ clientId: String?) -> String {
        guard let clientId, !clientId.isEmpty else { return "—" }
        return String(clientId.prefix(8)) + "…"
    }

    private static func pendingCountText(_ link: LinkService) -> String {
        L10n.f("审批 %lld · 作答 %lld", link.pendingApprovals.count, link.pendingUserQuestions.count)
    }

    private static func pairedAtText(_ profile: MacProfile) -> String {
        let date = Date(timeIntervalSince1970: Double(profile.credentials.pairedAt) / 1000)
        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.displayLocale)
        )
    }

    private func diagnosticText(_ profile: MacProfile) -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        var lines: [String] = []
        lines.append(L10n.t("连接诊断"))
        lines.append("App: \(version) (\(build))")
        lines.append("iOS: \(UIDevice.current.systemVersion) (\(UIDevice.current.model))")
        lines.append("\(L10n.t("名称")): \(app.macController.displayName(for: profile))")
        lines.append("\(L10n.t("状态")): \(app.macController.statusWord(for: profile))")
        lines.append("\(L10n.t("地址")): \(profile.credentials.origin)")
        lines.append("\(L10n.t("候选地址")): \(Self.candidateListText(profile).replacingOccurrences(of: "\n", with: ", "))")
        if app.macController.current?.id == profile.id {
            lines.append("\(L10n.t("连接标识")): \(app.link.clientId ?? "—")")
            lines.append("\(L10n.t("待处理")): \(Self.pendingCountText(app.link))")
            lines.append("\(L10n.t("键盘延迟")): \(KeyboardLatencyProbe.lastMetricsText ?? "—")")
            lines.append("\(L10n.t("最近错误")): \(app.link.statusDetail.isEmpty ? "—" : app.link.statusDetail)")
        }
        return lines.joined(separator: "\n")
    }
}
