import SwiftUI

/// Pairing entry (M2a, design §5.6): QR scanner first, then the 8-digit pairing
/// code flow and the remote-relay server config; the legacy manual form lives
/// under 「高级 / 排障」.
struct PairingView: View {
    @EnvironmentObject private var app: AppModel

    @State private var showManual = false
    @State private var showCodeEntry = false
    @State private var showRelayConfig = false
    @State private var manualPrefill: String?
    @State private var manualCurrentOrigin: String?
    @State private var isPairing = false
    @State private var errorText: String?
    @State private var infoText: String?
    @State private var cameraUnavailable = false
    @State private var advancedExpanded = false
    @State private var relayConfig: RelayServerConfig? = RelayConfigStore.load()
    @State private var relayEntries: [RelayServerEntry] = RelayConfigStore.loadList()
    @State private var showRelayPicker = false
    /// 「DSH 插件安装」指引（AC-02 / DD-05）：本页自己的入口状态，不碰连接与配对状态；
    /// 与首页菜单入口各自独立，互不驱动（AC-16）。
    @State private var showSetupGuide = false

    private var scannerUnavailable: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return cameraUnavailable
        #endif
    }

 /// 多 Mac（AC-14）：已有档案时本页以 sheet 呈现（RootView）——显示「取消」、不显示品牌标、状态行只讲本面板的事；
 /// 没有档案时是首次配对整页（#first-run），没有取消。
    private var isSheet: Bool { !app.macController.profiles.isEmpty && !app.isDemoMode }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                if !isSheet {
                    BrandMark()
                        .padding(.top, Theme.Spacing.xs)
                } else {
                    HStack {
                        Spacer()
                        Button(L10n.t("取消")) { app.macController.dismissPairingSheet() }
                            .font(Theme.Typography.bodyMedium)
                            .foregroundStyle(Theme.Palette.accent)
                            .accessibilityIdentifier("pair-cancel")
                    }
                    .padding(.top, Theme.Spacing.xs)
                }

                ScreenTitle(title: "连接 Mac", subtitle: "扫描 Mac 上 DSH 的配对二维码，或输入 8 位配对码")

                // AC-02 / DD-11：提示卡只在「还没有任何 Mac 档案」的首次配对整页出现；
                // 有档案时的配对 sheet 不显示（老用户走首页菜单入口）。
                if !isSheet {
                    guideHintCard
                }

                scannerCard

                HStack(spacing: Theme.Spacing.xs) {
                    StatusDot(color: statusColor, size: 6, pulsing: isPairing)
                    Text(statusText)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("pair-status")

                if let errorText {
                    InlineErrorView(message: errorText)
                        .accessibilityIdentifier("pair-error")
                }
                if let infoText {
                    InlineInfoView(message: infoText)
                        .accessibilityIdentifier("pair-info")
                }

 // 多 Mac（AC-16 / AC-17）：配对结果卡片按稿内嵌在面板里（#add-rejected 红色 / #add-dup 黄色），
 // 面板保持打开；主按钮「重试」/「切换到它」，「取消」收起面板。
                if let outcome = app.macController.pairingOutcome {
                    PairingOutcomeCardView(outcome: outcome)
                }

                VStack(spacing: Theme.Spacing.s) {
                    Button {
                        showCodeEntry = true
                    } label: {
                        HStack(spacing: Theme.Spacing.xxs) {
                            Image(systemName: "number.square")
                                .font(.system(size: 14, weight: .semibold))
                            Text("输入 8 位配对码")
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle(glow: true))
                    .accessibilityIdentifier("pair-code-entry")

                    relayRow

                    // App Review Demo：没有 Mac 也能浏览核心界面。只在首启配对页
                    //（没有真实档案）出现；不写凭据、不发网络请求。
                    if !isSheet {
                        Button {
                            app.enterDemoMode()
                        } label: {
                            HStack(spacing: Theme.Spacing.xxs) {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 14, weight: .semibold))
                                Text(L10n.t("体验 Demo"))
                            }
                        }
                        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textSecondary, border: Theme.Palette.border))
                        .accessibilityIdentifier("demo.enter")

                        Text(L10n.t("用示例数据浏览核心界面，不需要 Mac。"))
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .multilineTextAlignment(.center)
                    }
                }

                advancedSection

                Text("添加后可以随时在设置里解绑；一台手机可以连接多台 Mac。")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, Theme.Spacing.pageInset)
            .padding(.bottom, Theme.Spacing.xxl)
        }
        .background(Theme.Palette.background.ignoresSafeArea())
        .sheet(isPresented: $showManual) {
            ManualPairingView(
                prefill: manualPrefill,
                onPaired: { credentials, hostName in
                    app.macController.didPair(credentials: credentials, hostName: hostName)
                },
                currentOrigin: manualCurrentOrigin
            )
            .environmentObject(app)
        }
        .sheet(isPresented: $showCodeEntry) {
            PairingCodeEntryView()
                .environmentObject(app)
        }
        .sheet(isPresented: $showRelayConfig) {
            RelayServerConfigView { config in
                relayConfig = config ?? RelayConfigStore.load()
                relayEntries = RelayConfigStore.loadList()
                infoText = config.map { L10n.f("已保存远程服务器配置：%@", $0.displayTarget) }
                errorText = nil
            }
        }
        .sheet(isPresented: $showRelayPicker) {
            RelayServerPickerView(
                profiles: app.macController.profiles,
                onPicked: { config in
                    relayConfig = config
                    relayEntries = RelayConfigStore.loadList()
                    infoText = L10n.f("远程服务器：%@", config.displayTarget)
                    errorText = nil
                },
                onConfigured: { config in
                    relayConfig = config ?? RelayConfigStore.load()
                    relayEntries = RelayConfigStore.loadList()
                    infoText = config.map { L10n.f("已保存远程服务器配置：%@", $0.displayTarget) }
                    errorText = nil
                }
            )
        }
        // AC-02：提示卡打开与首页菜单入口同一个「DSH 插件安装」弹层（DD-05：本页自己的 `@State`）。
        .sheet(isPresented: $showSetupGuide) {
            SetupGuideView()
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .presentationBackground(Theme.Palette.background)
        }
        .onAppear {
 // E2E scaffolding (env-gated, no product behavior): DSHM_E2E=1
 // expands the advanced/troubleshooting fold so the existing
 // real-device pairing test reaches the manual form.
            if app.isE2EMode || app.envPairingPayload != nil {
                advancedExpanded = true
            }
            relayConfig = RelayConfigStore.load()
            relayEntries = RelayConfigStore.loadList()
 // DEF-026 repro scaffolding (DEBUG, env-gated only): DSHM_AUTOPAIR_ADD=1 lets the
 // second launch add another Mac from the payload while profiles already exist.
            let autopairAdd = ProcessInfo.processInfo.environment["DSHM_AUTOPAIR_ADD"] == "1"
            guard let payload = app.envPairingPayload,
                  app.macController.profiles.isEmpty || autopairAdd else { return }
 // E2E scaffolding (env-gated, no product behavior): DSHM_AUTOPAIR=1
 // pairs directly from the launch payload for simulator smoke runs.
            if ProcessInfo.processInfo.environment["DSHM_AUTOPAIR"] == "1" {
                autoPair(text: payload)
            } else {
                openManual(prefill: payload)
            }
        }
 // 多 Mac：不再盯 `link.phase`——配对成功的收尾由 `macController.didPair` 一次做完（归并 / 绑定 / 路由），
 // 旧写法「连上就 didPair」在 sheet 模式下会被当前 Mac 的连接状态误触发。
    }

 // MARK: - 远程服务器行（DD-16 / AC-18）

 /// 0 台 → 可点去配置；1 台 → 不可点、直接显示地址；≥ 2 台 → 可点开选择面板（每台标注哪些 Mac 在用）。
    @ViewBuilder
    private var relayRow: some View {
        let label = relayConfig.map { L10n.f("远程服务器 · %@", $0.displayTarget) } ?? L10n.t("配置远程服务器")
        let canPick = relayEntries.count >= 2
        let canConfigure = relayEntries.isEmpty
        Button {
            if canPick {
                showRelayPicker = true
            } else if canConfigure {
                showRelayConfig = true
            }
        } label: {
            HStack(spacing: Theme.Spacing.xxs) {
                Image(systemName: "network")
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                Spacer(minLength: 0)
                if canPick || canConfigure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
        }
        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textSecondary, border: Theme.Palette.border))
        .disabled(!canPick && !canConfigure)
        .opacity(canPick || canConfigure ? 1 : 0.9)
        .accessibilityIdentifier("relay-config-entry")
        .accessibilityValue(relayConfig?.displayTarget ?? L10n.t("未配置"))
        .accessibilityHint(canPick ? L10n.t("选择服务器") : (canConfigure ? L10n.t("配置服务器") : ""))
    }

 // MARK: - 首启提示卡（AC-02 / DD-11；稿 main.png 中间屏，对应 prototype `.hint-link`）

 /// 首次配对整页的「DSH 插件安装」入口：accent-soft 底 + accent-border 描边，左侧下载图标盒、
 /// 中间文案、右侧 chevron；点击只置本页 `@State`（DD-05 / AC-16，不在视图层碰连接与配对）。
 private var guideHintCard: some View {
     Button {
         showSetupGuide = true
     } label: {
         HStack(spacing: 9) {
             Image(systemName: "arrow.down.to.line")
                 .font(.system(size: 14, weight: .semibold))
                 .foregroundStyle(Theme.Palette.accent)
                 .frame(width: 26, height: 26)
                 .background(
                     Theme.Palette.accent.opacity(0.16),
                     in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                 )
             guideHintText
                 .font(.system(size: 12.5, weight: .medium))
                 // prototype `.hint-link .tx` 的浅青文字色（无对应 token）。
                 .foregroundStyle(Color(hex: 0xCFE9F2))
                 .multilineTextAlignment(.leading)
                 .fixedSize(horizontal: false, vertical: true)
             Spacer(minLength: 0)
             Image(systemName: "chevron.right")
                 .font(.system(size: 11, weight: .semibold))
                 .foregroundStyle(Theme.Palette.accent.opacity(0.85))
         }
         .padding(.horizontal, 13)
         .padding(.vertical, 12)
         .background(
             Theme.Palette.accentSoft,
             in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
         )
         .overlay(
             RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                 .strokeBorder(Theme.Palette.accentBorder, lineWidth: 1)
         )
         .contentShape(Rectangle())
     }
     .buttonStyle(.plain)
     .accessibilityIdentifier("pairing-guide-hint")
 }

 /// 首启提示卡文案：整句仍是 AC-02 原文；设计稿把「安装 DSH 插件」加亮加粗（prototype `.hint-link .tx b`），
 /// 这里在同一串里只强化该片段——不为一句文案拆两份本地化 key。
 private var guideHintText: Text {
     var text = AttributedString(L10n.t(Self.guideHintKey))
     if let range = text.range(of: Self.guideHintEmphasis) {
         text[range].foregroundColor = Theme.Palette.textPrimary
         text[range].font = .system(size: 12.5, weight: .semibold)
     }
     return Text(text)
 }

 /// 首启提示卡文案（需求 AC-02 原文），整句与加亮片段都走词表（AC-14）。
 private static let guideHintKey = "第一次使用？先在 Mac 上安装 DSH 插件"
 /// 设计稿里加亮加粗的片段（prototype `.hint-link .tx b`）；片段同样按当前语言取，
 /// 英文下才能在高亮句里命中对应子串（AC-14 / AC-22）。
 private static var guideHintEmphasis: String { L10n.t("安装 DSH 插件") }

 // MARK: - Scanner card

    private var scannerCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.xl, style: .continuous)
                .fill(Theme.Palette.surface)
            if scannerUnavailable {
                placeholder
            } else {
                QRScannerView(
                    onCode: { code in handleScan(code) },
                    onUnavailable: { cameraUnavailable = true }
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.xl, style: .continuous))
                ScannerCorners()
                    .padding(Theme.Spacing.xl)
            }
        }
        .frame(height: 300)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.xl, style: .continuous)
                .strokeBorder(Theme.Palette.border, lineWidth: 1)
        )
        .accessibilityIdentifier("pair-scanner")
    }

    private var placeholder: some View {
        VStack(spacing: Theme.Spacing.s) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Theme.Palette.textTertiary)
            Text("相机不可用")
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textSecondary)
            Text("模拟器没有摄像头：请使用「输入 8 位配对码」，或在「高级 / 排障」里粘贴配对载荷。")
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Button {
                withAnimation(Theme.Motion.quick) {
                    advancedExpanded.toggle()
                }
            } label: {
                HStack(spacing: Theme.Spacing.xxs) {
                    Text("高级 / 排障")
                        .font(Theme.Typography.captionMedium)
                        .foregroundStyle(Theme.Palette.textSecondary)
                    Spacer(minLength: 0)
                    Image(systemName: advancedExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pair-advanced-toggle")

            if advancedExpanded {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Button {
                        openManual(prefill: nil)
                    } label: {
                        HStack(spacing: Theme.Spacing.xxs) {
                            Image(systemName: "keyboard")
                                .font(.system(size: 12, weight: .semibold))
                            Text("手动配对（配对载荷 / 一次性配对码）")
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textSecondary, border: Theme.Palette.border))
                    .accessibilityIdentifier("pair-manual-button")

                    Text("排障用：粘贴 dsh-m.pair 配对载荷 JSON，或手填 origin + 一次性配对码。")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            }
        }
    }

    private var statusColor: Color {
        if isPairing { return Theme.Palette.warning }
        if case .needsRepair = app.link.phase { return Theme.Palette.danger }
        return Theme.Palette.accent
    }

    private var statusText: String {
        if isPairing { return L10n.t("正在配对…") }
 // Spec §3 A4/A5: after a failed attempt the scanner is armed again (it
 // resets 1.25 s after each delivery); tell the user, generically, that a
 // rescan is possible — no link-type wording.
        if errorText != nil { return L10n.t("可重新扫描二维码") }
 // 多 Mac（AC-14）：sheet 模式下当前 Mac 的连接状态与本面板无关（它一直连着），只讲面板自己的状态。
        if isSheet { return L10n.t("等待扫描") }
        switch app.link.phase {
        case .connected: return L10n.t("已配对，正在进入工作区")
        case .reconnecting: return L10n.t("已配对，正在重连")
        case .connecting: return L10n.t("已配对，正在连接")
        case .needsRepair(let reason): return reason
        default: return L10n.t("等待扫描")
        }
    }

 // MARK: - Actions

    private func openManual(prefill: String?) {
 // 多 Mac：地址预填取当前档案的 origin。
        manualPrefill = prefill
        manualCurrentOrigin = app.macController.current?.credentials.origin
        showManual = true
    }

    private func autoPair(text: String) {
        guard let payload = PairingPayload.parse(text) else {
            errorText = L10n.t("启动参数中的配对载荷不是合法 JSON")
            return
        }
        pair(payload: payload)
    }

    private func handleScan(_ code: String) {
        guard !isPairing else { return }
        if RelayServerConfig.looksLikeRelayConfig(code) {
            saveRelayConfig(text: code)
            return
        }
        guard let payload = PairingPayload.parse(code) else {
            errorText = L10n.t("二维码不是 DSH-m 配对载荷")
            return
        }
        pair(payload: payload)
    }

    private func saveRelayConfig(text: String) {
        switch RelayServerConfig.parse(text) {
        case .success(let config):
 // 多 Mac（DD-16）：列表语义——扫到的这台设为当前使用，其余保留。
            RelayServerPicker.makeActive(config)
            relayConfig = config
            relayEntries = RelayConfigStore.loadList()
            errorText = nil
            infoText = L10n.f("已保存远程服务器配置：%@", config.displayTarget)
        case .failure(let error):
            errorText = error.message
        case .none:
            errorText = L10n.t("不是 dshm-relay:// 服务器配置")
        }
    }

    private func pair(payload: PairingPayload) {
        isPairing = true
        errorText = nil
        infoText = nil
        Task {
            do {
                let credentials = try await app.link.pair(payload: payload, deviceName: AppSettings.deviceName)
                isPairing = false
                relayConfig = RelayConfigStore.load()
                relayEntries = RelayConfigStore.loadList()
 // 多 Mac（DD-06 / DD-08）：`pair()` 内部已 adopt（拆旧连接），这里把它归并成档案并绑到正确的 Mac。
 // 电脑名：这条路径拿不到 redeem 响应的 `server.hostName`（`pair()` 只返回凭据），取签名载荷的 `host.name`
 //（与 `server.hostName` / `/health.hostName` 同值，IMP-2），连上后连接层再用 `/health` 覆盖。
                _ = app.macController.didPair(credentials: credentials, hostName: payload.host?.name)
            } catch {
                isPairing = false
 // 多 Mac（AC-16）：`/pair/redeem` 只会为 `pair/bound` 回 409（IMP-2）→ 出被拒卡片、不写档案。
                if case LinkError.httpStatus(409, _) = error {
                    app.macController.didRejectPairing(.bound)
                } else {
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - 多 Mac：配对结果卡片（设计稿 #add-rejected / #add-dup）

/// 配对面板里的结果卡片：被拒（红）/ 已添加过（黄）；「取消」收起面板，主按钮「重试」/「切换到它」。
struct PairingOutcomeCardView: View {
    @EnvironmentObject private var app: AppModel
    let outcome: PairingOutcomeCard

    private var isRejected: Bool { outcome.kind == .rejected }

    private var stroke: Color {
        isRejected ? Theme.Palette.dangerBorder : Theme.Palette.warning
    }

    private var fill: Color {
        isRejected ? Theme.Palette.danger.opacity(0.12) : Theme.Palette.warning.opacity(0.10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(outcome.title)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(outcome.message)
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Spacing.s) {
                Button(outcome.cancelTitle) {
                    app.macController.cancelPairingOutcome()
                }
                .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.border))
                .accessibilityIdentifier("pair-outcome-cancel")
                Button(outcome.confirmTitle) {
                    app.macController.confirmPairingOutcome()
                }
                .buttonStyle(PrimaryButtonStyle(glow: false))
                .accessibilityIdentifier("pair-outcome-confirm")
            }
        }
        .padding(Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(stroke, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isRejected ? "pair-outcome-rejected" : "pair-outcome-duplicate")
    }
}

/// Lightweight positive/informational banner (sibling of InlineErrorView).
struct InlineInfoView: View {
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.Palette.accent)
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.s)
        .background(Theme.Palette.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .strokeBorder(Theme.Palette.accentBorder, lineWidth: 1)
        )
    }
}

/// Four corner brackets framing the QR viewfinder (no scan-line noise, per baseline).
struct ScannerCorners: View {
    var color: Color = Theme.Palette.accent.opacity(0.7)
    var length: CGFloat = 22
    var lineWidth: CGFloat = 2

    var body: some View {
        GeometryReader { geometry in
            let rect = CGRect(origin: .zero, size: geometry.size)
            Path { path in
 // top-left
                path.move(to: CGPoint(x: rect.minX, y: rect.minY + length))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.minX + length, y: rect.minY))
 // top-right
                path.move(to: CGPoint(x: rect.maxX - length, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + length))
 // bottom-right
                path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - length))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.maxX - length, y: rect.maxY))
 // bottom-left
                path.move(to: CGPoint(x: rect.minX + length, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - length))
            }
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        }
    }
}

#Preview {
    PairingView().environmentObject(AppModel())
}
