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
                VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                    macSection
                    networkLogSection
                    relaySection
                    pushSection
                    cacheSection
                    languageSection
                    aboutSection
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

 // MARK: - Mac（AC-24 / DEC-19，稿 #settings #settings-single）

    /// 顶部「Mac」分组：读 `controller.profiles`（每台一行：当前打勾 + 状态点 + 名字 + 尾注）、档案数
    /// （只有一台时多一句引导，稿 #settings-single）；下方「添加 Mac」走配对 sheet（`controller.addMac(from: .settings)`，
    /// 由本页叠放呈现，DEF-014）。
    /// 原顶部的「连接」分组与连接诊断移入每台的详情页（`MacDetailView`）。
    private var macSection: some View {
        let controller = app.macController
        let profiles = controller.profiles
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "Mac")
            VStack(spacing: 0) {
                ForEach(profiles) { profile in
                    if profile.id != profiles.first?.id { Divider().overlay(Theme.Palette.border) }
                    // 整行可点、推进到这台的详情（走 NavigationStack 的 path；`navigationDestination(for:)` 解析目标页）。
                    MacRowView(profile: profile) {
                        macPath.append(MacDetailRoute(id: profile.id))
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.s)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )
            Button {
                // DEF-014：面板由设置页叠放呈现，取消后回到这里。
                controller.addMac(from: .settings)
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "plus")
                    Text(L10n.t("添加 Mac"))
                }
            }
            .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
            .accessibilityIdentifier("settings-mac-add")
            if profiles.count == 1 {
                Text(L10n.t("这台手机可以连接多台 Mac。点「添加 Mac」扫描另一台 Mac 上的配对二维码。"))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .accessibilityIdentifier("settings-mac-single-hint")
            }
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

 // MARK: - Network log export (v1 design, screen ①)

 /// Always-on connection log export row. State machine + copy live in the component
 /// (`Support/NetworkLog/NetworkLogSettingsSection.swift`); this page only places it
 /// after the connection section.
    private var networkLogSection: some View {
        NetworkLogSettingsSection()
    }

 /// Connection diagnostics (inline expand, no sheet): the four summary rows are
 /// always visible; the full detail list + copy button only when expanded.
 // MARK: - Remote relay server (M2a §5.4)

    /// 「远程服务器」分组（稿 #settings / #settings-single，DEC-13 / DEC-19）：按台列出——每台服务器一行
    /// 「<主机名>  N 台 Mac 在用」（不可点；N 复用 IMP-6 `RelayServerPicker.usedBy` 的推导），下方是现有的
    /// 「配置远程服务器」按钮与脚注。列表为空时不显示卡。原「状态 / 证书 pin」两行按稿拿掉（诊断已在 Mac 详情里）。
    private var relaySection: some View {
        let rows = RelayServerRows.build(entries: relayEntries, profiles: app.macController.profiles)
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "远程服务器")
            if !rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().overlay(Theme.Palette.border) }
                        HStack(spacing: Theme.Spacing.s) {
                            Text(row.host)
                                .font(Theme.Typography.monoSmallMedium)
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(RelayServerRows.countLabel(row.macCount))
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.textSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 7)
                        .accessibilityIdentifier("settings-relay-row-\(index)")
                    }
                }
                .padding(Theme.Spacing.s)
                .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                        .strokeBorder(Theme.Palette.border, lineWidth: 1)
                )
                .accessibilityIdentifier("settings-relay-list")
            }

            Button("配置远程服务器") { showRelayConfig = true }
                .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
                .accessibilityIdentifier("settings-relay-config")

            Text("公网配对需要：Mac 插件已连接自建中继服务器，且这里已保存服务器配置（dshm-relay://）。")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

 // MARK: - Push notifications

    private var pushSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "通知")
            VStack(spacing: 0) {
                infoRow(title: "APNs 状态", value: app.push.status.label)
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "通知权限", value: notificationAuthorizationLabel)
                    .accessibilityIdentifier("settings-notif-permission")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "审批动作分类", value: L10n.t("已注册（允许 / 拒绝）"))
                    .accessibilityIdentifier("settings-notif-category")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "设备 token", value: app.push.deviceTokenHex.map { String($0.prefix(8)) + "…" } ?? "—")
                    .accessibilityIdentifier("settings-notif-token")
                if let registration = app.push.registration {
                    Divider().overlay(Theme.Palette.border)
                    infoRow(title: "注册模式", value: (registration.mode ?? "—") + " · " + (registration.environment ?? "—"))
                        .accessibilityIdentifier("settings-notif-mode")
                    Divider().overlay(Theme.Palette.border)
                    infoRow(title: "topic", value: registration.topic ?? "—")
                        .accessibilityIdentifier("settings-notif-topic")
                    Divider().overlay(Theme.Palette.border)
                    infoRow(title: "token 指纹", value: registration.tokenFingerprint ?? "—")
                        .accessibilityIdentifier("settings-notif-fingerprint")
                }
            }
            .padding(Theme.Spacing.s)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )

            HStack(spacing: Theme.Spacing.s) {
                if notificationAuthorization == .denied {
                    Button("去系统设置") { openSystemSettings() }
                        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
                        .accessibilityIdentifier("settings-notif-open-settings")
                } else {
                    Button("请求通知权限") { requestNotificationAuthorization() }
                        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
                        .accessibilityIdentifier("settings-push-permission")
                }
                Button("重新注册") { app.push.reRegister() }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textSecondary, border: Theme.Palette.border))
                    .disabled(app.push.deviceTokenHex == nil)
                    .accessibilityIdentifier("settings-push-reregister")
            }

            if notificationAuthorization == .denied {
                Text("系统通知权限已被拒绝，App 内无法再次弹窗授权；请在系统设置中开启通知。")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
                    .accessibilityIdentifier("settings-notif-denied-hint")
            }

            Text("通知仅含类型/工具名与会话 id，不含正文；点击通知打开对应会话。模拟器无法接收真实 APNs（仅真机验证）。")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

 // MARK: - Local cache / data

    private var cacheSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "缓存与数据")
            VStack(spacing: 0) {
                infoRow(title: "缓存占用", value: cacheSizeText)
                    .accessibilityIdentifier("settings-cache-size")
            }
            .padding(Theme.Spacing.s)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )

            Button(role: .destructive) {
                showClearCacheConfirm = true
            } label: {
                Text("清除缓存")
            }
            .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.danger, border: Theme.Palette.dangerBorder))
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

            Text("缓存仅用于列表与会话秒开，最多保留 7 天，超期自动清理。")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

 // MARK: - Language

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "语言")
            Picker("语言", selection: $app.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.label).tag(language)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings-language")
            Text("切换后立即生效；英文翻译覆盖主要界面文案，工具/事件细节仍以中文展示。")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
    }

 // MARK: - About

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SectionLabel(text: "关于")
            VStack(spacing: 0) {
                infoRow(title: "DSH-m", value: appVersion)
                    .accessibilityIdentifier("settings-app-version")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "构建", value: buildConfiguration)
                    .accessibilityIdentifier("settings-build")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "Link 协议", value: "dsh-m/1")
                    .accessibilityIdentifier("settings-link-protocol")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "传输", value: "HTTPS + WSS · TLS pin")
                    .accessibilityIdentifier("settings-transport")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "系统", value: systemVersionText)
                    .accessibilityIdentifier("settings-system")
                Divider().overlay(Theme.Palette.border)
                infoRow(title: "设备名称", value: AppSettings.deviceName)
                    .accessibilityIdentifier("settings-device-name")
                if let credentials = app.link.credentials {
                    Divider().overlay(Theme.Palette.border)
                    infoRow(title: "配对设备", value: credentials.deviceName.isEmpty ? "—" : credentials.deviceName)
                        .accessibilityIdentifier("settings-paired-device")
                    Divider().overlay(Theme.Palette.border)
                    infoRow(title: "配对时间", value: pairedAtText)
                        .accessibilityIdentifier("settings-paired-time")
                }
            }
            .padding(Theme.Spacing.s)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )

            Text("远端 Mac 插件版本未在握手阶段返回，暂不展示。")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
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

    private var pairedAtText: String {
        guard let credentials = app.link.credentials else { return "—" }
        let date = Date(timeIntervalSince1970: Double(credentials.pairedAt) / 1000)
        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.displayLocale)
        )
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

 // MARK: - Rows

    private func infoRow(title: String, value: String, danger: Bool = false) -> some View {
        infoRow(title: title, value: value, danger: danger, lineLimit: 2)
    }

    private func detailRow(title: String, value: String, lineLimit: Int, danger: Bool = false) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            Text(L10n.t(title))
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(Theme.Typography.monoSmall)
                .foregroundStyle(danger ? Theme.Palette.danger : Theme.Palette.textPrimary)
                .lineLimit(lineLimit)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
    }

    private func infoRow(title: String, value: String, danger: Bool, lineLimit: Int) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            Text(L10n.t(title))
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(Theme.Typography.monoSmall)
                .foregroundStyle(danger ? Theme.Palette.danger : Theme.Palette.textPrimary)
                .lineLimit(lineLimit)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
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

    /// 「N 台 Mac 在用」；1 台写「1 台 Mac 在用」（英文单复数分开）。
    static func countLabel(_ count: Int) -> String {
        count == 1 ? L10n.t("1 台 Mac 在用") : L10n.f("%lld 台 Mac 在用", count)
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
            .padding(.vertical, Theme.Spacing.s)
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
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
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

    @ViewBuilder
    private func content(_ profile: MacProfile) -> some View {
        let isCurrent = controller.current?.id == profile.id
        let needsRepair = profile.lastOutcome == .needsRepair
        let word = controller.statusWord(for: profile)
        let lastOnline = needsRepair ? nil : controller.lastOnlineText(for: profile)
        let dot = MacSwitcherPresentation.dot(
            isCurrent: isCurrent,
            phase: app.link.phase,
            probeOnline: controller.probeOnline.contains(profile.id),
            lastOutcome: profile.lastOutcome,
            isConnectingRound: isCurrent && controller.currentConnectingRound
        )
        SectionLabel(text: "Mac")
        VStack(spacing: 0) {
            // 名称：点 → 改名弹窗（AC-23）。
            valueRow(title: "名称", value: controller.displayName(for: profile), chevron: true) {
                renameDraft = profile.alias ?? profile.computerName ?? ""
                renameTarget = profile
            }
            .accessibilityIdentifier("mac-detail-rename")
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "电脑名", value: Self.computerName(of: profile) ?? L10n.t("连上后显示"))
            Divider().overlay(Theme.Palette.border)
            // 状态：与头部同一套状态词；需要重新配对不显示最近在线（稿 #mac-detail-repair）。
            HStack(alignment: .top, spacing: Theme.Spacing.xs) {
                rowTitle("状态")
                HStack(spacing: 6) {
                    MacStatusDot(dot: dot)
                    Text(word)
                    if !needsRepair {
                        Text(L10n.f("· 最近在线 %@", lastOnlineText(word: word, lastOnline: lastOnline)))
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 7)
            .accessibilityIdentifier("mac-detail-status")
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "连接方式", value: Self.linkMethodText(profile))
        }
        .padding(Theme.Spacing.s)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.border, lineWidth: 1)
        )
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
        // 非当前 → 「切换到此 Mac」（稿 #mac-detail-other）；当前且需要重新配对 → 「重新配对」（稿 #mac-detail-repair）；
        // 当前且正常 → 重新连接 / 断开（沿用现状）。
        if !isCurrent {
            Button {
                controller.switchTo(id: profile.id)
                dismiss()
            } label: {
                Text(L10n.t("切换到此 Mac"))
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, Theme.Spacing.xxs)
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
            .padding(.top, Theme.Spacing.xxs)
            .accessibilityIdentifier("mac-detail-repair")
        } else {
            HStack(spacing: Theme.Spacing.s) {
                Button(L10n.t("重新连接")) { app.link.reconnectNow() }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
                    .accessibilityIdentifier("settings-reconnect")
                Button(L10n.t("断开")) { app.link.disconnect(clearCredentials: false) }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textSecondary, border: Theme.Palette.border))
                    .accessibilityIdentifier("settings-disconnect")
            }
            .padding(.top, Theme.Spacing.xxs)
        }
        SectionLabel(text: "连接诊断")
            .padding(.top, Theme.Spacing.l)
        VStack(spacing: 0) {
            valueRow(title: "最近在线", value: needsRepair ? "—" : lastOnlineText(word: word, lastOnline: lastOnline))
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "候选地址", value: Self.candidateCountText(profile))
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "连接标识", value: isCurrent ? Self.shortClientId(app.link.clientId) : "—")
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "待处理", value: isCurrent ? Self.pendingCountText(app.link) : "—")
            Divider().overlay(Theme.Palette.border)
            valueRow(title: "键盘延迟", value: isCurrent ? (KeyboardLatencyProbe.lastMetricsText ?? "—") : "—")
        }
        .padding(Theme.Spacing.s)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.border, lineWidth: 1)
        )
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { showDiagnostics.toggle() }
        } label: {
            HStack(spacing: Theme.Spacing.xxs) {
                Text(showDiagnostics ? L10n.t("收起诊断详情") : L10n.t("查看诊断详情"))
                Image(systemName: showDiagnostics ? "chevron.up" : "chevron.down")
                    .font(Theme.Typography.captionMedium)
            }
            .font(Theme.Typography.captionMedium)
            .foregroundStyle(Theme.Palette.accent)
        }
        .accessibilityIdentifier("settings-diag-toggle")
        if showDiagnostics {
            VStack(spacing: 0) {
                valueRow(title: "完整地址", value: profile.credentials.origin, lineLimit: 3)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "证书 pin", value: profile.credentials.leafPin, lineLimit: 3)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "设备 id", value: profile.credentials.deviceId, lineLimit: 3)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "候选地址", value: Self.candidateListText(profile), lineLimit: 4)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "连接标识", value: isCurrent ? (app.link.clientId ?? "—") : "—", lineLimit: 3)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "配对时间", value: Self.pairedAtText(profile), lineLimit: 2)
                Divider().overlay(Theme.Palette.border)
                valueRow(title: "最近错误", value: isCurrent && !app.link.statusDetail.isEmpty ? app.link.statusDetail : "—", lineLimit: 5, danger: isCurrent && !app.link.statusDetail.isEmpty)
            }
            .padding(Theme.Spacing.s)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )
            .accessibilityIdentifier("settings-diag-details")
            Button {
                UIPasteboard.general.string = diagnosticText(profile)
                didCopyDiagnostics = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { didCopyDiagnostics = false }
            } label: {
                Text(didCopyDiagnostics ? L10n.t("已复制") : L10n.t("复制诊断信息"))
            }
            .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.borderStrong))
            .accessibilityIdentifier("settings-diag-copy")
        }
        Text(L10n.t("诊断信息仅包含本机保存的连接元数据（地址 / 证书 pin / 设备 id），不含会话内容。"))
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
        // 解绑（AC-19）：红色，确认弹窗由设置页统一呈现；脚注与弹窗共用一份文案。
        Button(role: .destructive) {
            unpairTarget = profile
        } label: {
            Text(L10n.t("解绑这台 Mac"))
        }
        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.danger, border: Theme.Palette.dangerBorder))
        .padding(.top, Theme.Spacing.m)
        .accessibilityIdentifier("mac-detail-unpair")
        Text(MacSwitcherPresentation.unpairConfirmationMessage(controller.unpairConfirmationKind(for: profile)))
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
    }

    // MARK: - 行

    private func rowTitle(_ title: String) -> some View {
        Text(L10n.t(title))
            .font(Theme.Typography.caption)
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 76, alignment: .leading)
    }

    /// 「名称」行：值 + 右侧箭头，可点。
    private func valueRow(title: String, value: String, chevron: Bool = false, onTap: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            rowTitle(title)
            Spacer(minLength: 0)
            Text(value)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap ?? {})
    }

    private func valueRow(title: String, value: String, lineLimit: Int, danger: Bool = false) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            rowTitle(title)
            Text(value)
                .font(Theme.Typography.monoSmall)
                .foregroundStyle(danger ? Theme.Palette.danger : Theme.Palette.textPrimary)
                .lineLimit(lineLimit)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
    }

    // MARK: - 取值

    private static func computerName(of profile: MacProfile) -> String? {
        profile.computerName.flatMap { $0.isEmpty ? nil : $0 }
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
