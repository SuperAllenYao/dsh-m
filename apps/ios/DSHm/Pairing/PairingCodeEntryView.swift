import SwiftUI

/// M2a pairing-code entry (design §5.3/§5.6): discovers `_dshm._tcp` Macs,
/// lets the user pick one when several are visible, takes exactly eight digits
/// with a number pad and auto-submits. Falls back to the configured relay server
/// when no Mac is discovered (public lookup flow, §5.4).
struct PairingCodeEntryView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var model = PairingCodeFlowModel()
    @State private var showRelayConfig = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    ScreenTitle(
                        title: "输入配对码",
                        subtitle: "在 Mac 的「设置 → DSH-m 手机连接」查看 8 位配对码"
                    )

                    discoveryCard

                    codeCard

                    Text("配对码 2 分钟有效，输错 5 次作废，仅可使用一次。")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                .padding(Theme.Spacing.pageInset)
                .padding(.bottom, Theme.Spacing.xxl)
            }
            .background(Theme.Palette.background.ignoresSafeArea())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .accessibilityIdentifier("pair-code-cancel")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .sheet(isPresented: $showRelayConfig) {
                RelayServerConfigView { config in
                    model.applyRelayConfig(config)
                }
            }
            .onAppear {
                model.onRedemption = { redemption in
 // 多 Mac（DD-06 / DD-08）：`adopt` 由控制器之后的 `bind` 替代——这里只把凭据与电脑名交给它归并 + 绑定。
 // 电脑名：redeem 响应的 `server.hostName`，空则签名载荷 `host.name`，仍空则 nil（连上后 `/health` 覆盖）。
                    app.macController.didPair(
                        credentials: redemption.credentials,
                        hostName: redemption.hostName ?? redemption.payload?.host?.name
                    )
                    dismiss()
                }
                model.start()
                #if DEBUG
                if let prefilled = E2EScaffolding.pairCode {
                    model.prefillCode(prefilled)
                }
                if E2EScaffolding.forcesRelayPairing {
 // Public relay path for the simulator E2E (design §5.4).
                    model.useRelay()
                }
                #endif
                codeFocused = true
            }
            .onDisappear {
                model.stop()
            }
 // 多 Mac（AC-16）：配对码兑换被拒（409 pair/bound）→ 收起本页，让配对面板出示被拒卡片（#add-rejected）。
            .onChange(of: model.phase) { phase in
                if case .failed(.bound) = phase {
                    app.macController.didRejectPairing(.bound)
                    dismiss()
                }
            }
        }
    }

 // MARK: - Discovery

    private var discoveryCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack {
                SectionLabel(text: "附近的 Mac")
                Spacer()
                Button {
                    model.rediscover()
                } label: {
                    Text("重新发现")
                }
                .font(Theme.Typography.captionMedium)
                .foregroundStyle(Theme.Palette.accent)
                .accessibilityIdentifier("pair-code-rediscover")
            }

            VStack(spacing: Theme.Spacing.xxs) {
                ForEach(model.macs) { mac in
                    macRow(mac)
                }
                if model.macs.isEmpty, let hint = model.discoveryHint {
                    Text(hint)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("pair-code-discovery-hint")
                }
            }
            .padding(Theme.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )

            relayRow
        }
    }

    private func macRow(_ mac: DiscoveredMac) -> some View {
        Button {
            model.selectMac(mac.id)
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.Palette.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.displayName)
                        .font(Theme.Typography.bodyMedium)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text(String(mac.hostId.prefix(8)) + " · " + (mac.protocolVersion ?? "dsh-m/1"))
                        .font(Theme.Typography.monoSmall)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                Spacer(minLength: 0)
                if model.selectedMacId == mac.id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.Palette.accent)
                }
            }
            .padding(Theme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pair-code-host-row")
    }

 /// Server-config entry only. Spec §3 A5: the old "pair through the remote
 /// server" toggle exposed the link type and is gone — the app decides the
 /// transport itself (LAN first, relay fallback). The manual config entry stays
 /// for troubleshooting; QR pairing refreshes the stored config automatically
 /// (spec §3 A3).
    private var relayRow: some View {
        Button {
            showRelayConfig = true
        } label: {
            HStack(spacing: Theme.Spacing.xxs) {
                Image(systemName: "network")
                    .font(.system(size: 12, weight: .semibold))
                Text(model.hasRelayConfig ? L10n.t("服务器配置") : L10n.t("配置远程服务器"))
                    .font(Theme.Typography.captionMedium)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pair-code-relay-config")
    }

 // MARK: - Code input

    private var codeCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            SectionLabel(text: "配对码")

            ZStack {
                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(0..<PairingCodeInput.length, id: \.self) { index in
                        codeDigitBox(index)
                    }
                }
 // Single invisible-caret UITextField over the boxes: keeps the
 // 8-box OTP look while giving XCUITest one stable `pair-code-field`.
                TextField("", text: codeBinding)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(height: 54)
                    .contentShape(Rectangle())
                    .focused($codeFocused)
                    .accessibilityIdentifier("pair-code-field")
                    .accessibilityValue(model.code.digits)
            }

            if let failure = model.failure {
                InlineErrorView(message: failure.message)
                    .accessibilityIdentifier("pair-code-error")
            }

            if let attempts = model.attemptsLeft {
                Text(L10n.f("剩余尝试次数：%lld", attempts))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.warning)
                    .accessibilityIdentifier("pair-code-attempts")
            }

            Button {
                model.submit()
            } label: {
                HStack(spacing: Theme.Spacing.xs) {
                    if model.phase.isSubmitting {
                        ProgressView().tint(Theme.Palette.accentInk)
                    }
                    Text(submitTitle)
                }
            }
            .buttonStyle(PrimaryButtonStyle(glow: true, enabled: model.canSubmit && !model.phase.isSubmitting))
            .disabled(!model.canSubmit || model.phase.isSubmitting)
            .accessibilityIdentifier("pair-code-submit")

            Text(model.phase.isSubmitting ? L10n.t("正在配对…") : L10n.t("输入满 8 位数字后自动提交"))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(Theme.Spacing.m)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.border, lineWidth: 1)
        )
    }

    private var submitTitle: String {
        if model.phase.isSubmitting { return L10n.t("正在配对…") }
        if model.failure != nil { return L10n.t("重试") }
        return L10n.t("配对")
    }

    private var codeBinding: Binding<String> {
        Binding(
            get: { model.code.digits },
            set: { model.updateCode($0) }
        )
    }

    private func codeDigitBox(_ index: Int) -> some View {
        let characters = Array(model.code.digits)
        let filled = index < characters.count
        let isError = model.failure != nil
        return ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                .fill(Theme.Palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                        .strokeBorder(
                            isError ? Theme.Palette.dangerBorder : (filled ? Theme.Palette.accentBorder : Theme.Palette.border),
                            lineWidth: 1
                        )
                )
            if filled {
                Text(String(characters[index]))
                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 54)
    }
}
