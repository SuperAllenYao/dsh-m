import SwiftUI

/// M2a 「远程服务器」配置 sheet: scan or paste the one-shot
/// `dshm-relay://<host>:<port>?pin=<b64url>&v=1` string printed by
/// `dshm-relay init` (design §5.4). Stored in UserDefaults; the pin is validated
/// when it is used for lookups, never trusted from the string alone.
struct RelayServerConfigView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var config: RelayServerConfig?
    @State private var text: String = ""
    @State private var errorText: String?
    @State private var showScanner = false
    @State private var cameraUnavailable = false
 /// Phase 2 (设置页完善): removing the saved relay config is destructive
 /// (public-network pairing stops working), so it needs a confirmation.
    @State private var showRemoveConfirm = false

 /// Called after save/removal with the new config (nil when removed).
    var onSaved: ((RelayServerConfig?) -> Void)?

    init(onSaved: ((RelayServerConfig?) -> Void)? = nil) {
        self.onSaved = onSaved
        _config = State(initialValue: RelayConfigStore.load())
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    ScreenTitle(
                        title: "远程服务器",
                        subtitle: "扫描或粘贴 dshm-relay init 打印的服务器配置，公网配对时用中继定位你的 Mac"
                    )

                    if let config {
                        configuredCard(config)
                    }

                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack {
                            SectionLabel(text: "服务器配置")
                            Spacer()
                            Button(showScanner ? L10n.t("收起扫码") : L10n.t("扫码填入")) {
                                showScanner.toggle()
                            }
                            .font(Theme.Typography.captionMedium)
                            .foregroundStyle(Theme.Palette.accent)
                            .accessibilityIdentifier("relay-config-scan")
                        }
                        if showScanner {
                            scannerCard
                        }
                        TextField(
                            "dshm-relay://203.0.113.10:443?pin=…&v=1",
                            text: $text,
                            axis: .vertical
                        )
                        .font(Theme.Typography.mono)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .lineLimit(2...4)
                        .padding(Theme.Spacing.s)
                        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Theme.Palette.border, lineWidth: 1))
                        .accessibilityIdentifier("relay-config-field")

                        if let errorText {
                            InlineErrorView(message: errorText)
                                .accessibilityIdentifier("relay-config-error")
                        }

                        Button {
                            save()
                        } label: {
                            Text(L10n.t(config == nil ? "保存服务器配置" : "更新服务器配置"))
                        }
                        .buttonStyle(PrimaryButtonStyle(glow: true, enabled: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("relay-config-save")

                        Text("配置非机密数据，保存在本机；连接时用其中的证书 pin 严格校验服务器身份。")
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }

                    if config != nil {
                        Button(role: .destructive) {
                            showRemoveConfirm = true
                        } label: {
                            Text("移除服务器配置")
                        }
                        .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.danger, border: Theme.Palette.dangerBorder))
                        .accessibilityIdentifier("relay-config-remove")
                        .confirmationDialog(
                            L10n.t("移除远程服务器配置？"),
                            isPresented: $showRemoveConfirm,
                            titleVisibility: .visible
                        ) {
                            Button(L10n.t("移除"), role: .destructive) {
                                remove()
                            }
                            .accessibilityIdentifier("relay-config-remove-confirm")
                            Button(L10n.t("取消"), role: .cancel) {}
                                .accessibilityIdentifier("relay-config-remove-cancel")
                        } message: {
                            Text(L10n.t("移除后公网/跨网配对将不可用，需要重新执行 dshm-relay init 获取配置。"))
                        }
                    }
                }
                .padding(Theme.Spacing.pageInset)
            }
            .background(Theme.Palette.background.ignoresSafeArea())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .accessibilityIdentifier("relay-config-close")
                }
            }
        }
    }

    private func configuredCard(_ config: RelayServerConfig) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            HStack(spacing: Theme.Spacing.xs) {
                StatusDot(color: Theme.Palette.accent)
                Text("已配置远程服务器")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Spacer()
                Text(config.displayTarget)
                    .font(Theme.Typography.monoSmall)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            Text(L10n.f("证书 pin：%@ · 配置版本 v%lld", config.shortPin, config.version))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(Theme.Spacing.s)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.accentBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-config-saved")
    }

    private var scannerCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(Theme.Palette.surface)
            if cameraUnavailable {
                Text("相机不可用，请粘贴服务器配置")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
            } else {
                QRScannerView(
                    onCode: { code in handleScan(code) },
                    onUnavailable: { cameraUnavailable = true }
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            }
        }
        .frame(height: 200)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.border, lineWidth: 1)
        )
        .accessibilityIdentifier("relay-config-scanner")
    }

    private func handleScan(_ code: String) {
        text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        errorText = nil
        showScanner = false
        save()
    }

    private func save() {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let result = RelayServerConfig.parse(raw) else {
            errorText = L10n.t("不是 dshm-relay:// 服务器配置")
            return
        }
        switch result {
        case .success(let parsed):
            errorText = nil
            config = parsed
 // 多 Mac（DD-16）：列表语义——用户刚配置的这台成为「当前使用」（第 1 项），其余服务器保留。
            RelayServerPicker.makeActive(parsed)
            onSaved?(parsed)
        case .failure(let error):
            errorText = error.message
        }
    }

    private func remove() {
 // 多 Mac（DD-16）：只移除正在展示的这台；列表里其它服务器不动。
        if let host = config?.host {
            RelayConfigStore.remove(host: host)
        }
        config = RelayConfigStore.load()
        errorText = nil
        onSaved?(nil)
    }
}

// MARK: - 多 Mac：服务器配置列表（DD-16 / AC-18）

/// 服务器配置列表的两个纯操作：设为当前使用、推导「哪些 Mac 在用」。
enum RelayServerPicker {
    /// 把一台服务器设为「当前使用」= 列表第 1 项（旧单槽 `RelayConfigStore.load()` 读它，配对码走服务器的流程用它）：
    /// 同主机替换并移到最前，其余服务器保序保留。写：配对面板选择 / 配对学到 / 手动配置。真值：UserDefaults `relayServerConfigs`。
    @discardableResult
    static func makeActive(_ config: RelayServerConfig, defaults: UserDefaults = .standard) -> Bool {
        var entries = RelayConfigStore.loadList(defaults: defaults)
        let entry = RelayServerEntry(config: config)
        entries.removeAll { $0.host == entry.host }
        entries.insert(entry, at: 0)
        return RelayConfigStore.saveList(entries, defaults: defaults)
    }

    /// 「哪些 Mac 在用这台服务器」（不落盘，DD-16）：档案凭据的候选地址里有任一 origin 的主机名与服务器主机名相同。
    /// 中转桥接端口按 Mac 各不相同（30000–30009），所以按主机名比对而不是整个 origin。
    static func usedBy(_ entry: RelayServerEntry, profiles: [MacProfile]) -> [MacProfile] {
        let host = entry.host.lowercased()
        func matches(_ origin: String) -> Bool {
            guard let url = URL(string: origin), let candidateHost = url.host else { return false }
            return candidateHost.lowercased() == host
        }
        return profiles.filter { profile in
            matches(profile.credentials.origin)
                || (profile.credentials.originCandidates ?? []).contains(where: matches)
        }
    }
}

/// 「远程服务器」选择面板（设计稿 `#add-server`）：列出已配置的服务器、标注哪些 Mac 在用、当前使用的打勾；
/// 底部「配置新的服务器…」进入手动配置。调用：配对面板「远程服务器」行（列表 ≥ 2 台时）。
struct RelayServerPickerView: View {
    @Environment(\.dismiss) private var dismiss

    let profiles: [MacProfile]
    /// 选中一台（已设为当前使用）后回调。
    var onPicked: (RelayServerConfig) -> Void
    /// 配置了新服务器后回调（nil = 没有保存 / 被移除）。
    var onConfigured: (RelayServerConfig?) -> Void

    @State private var entries: [RelayServerEntry] = RelayConfigStore.loadList()
    @State private var showConfig = false

    private var activeHost: String? { entries.first?.host }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    ScreenTitle(title: "远程服务器", subtitle: "选择这台 Mac 使用的远程服务器")

                    VStack(spacing: 0) {
                        ForEach(entries, id: \.host) { entry in
                            row(entry)
                            if entry.host != entries.last?.host {
                                Divider().overlay(Theme.Palette.border)
                            }
                        }
                    }
                    .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                            .strokeBorder(Theme.Palette.border, lineWidth: 1)
                    )
                    .accessibilityIdentifier("relay-picker-list")

                    Button {
                        showConfig = true
                    } label: {
                        Text(L10n.t("配置新的服务器…"))
                    }
                    .buttonStyle(OutlineButtonStyle(tint: Theme.Palette.textPrimary, border: Theme.Palette.border))
                    .accessibilityIdentifier("relay-picker-add")

                    Text("同一 Wi-Fi 下优先直连 Mac；直连不通时，经所选远程服务器连接。")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(Theme.Spacing.pageInset)
                .padding(.bottom, Theme.Spacing.xxl)
            }
            .background(Theme.Palette.background.ignoresSafeArea())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("取消")) { dismiss() }
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .accessibilityIdentifier("relay-picker-cancel")
                }
            }
            .sheet(isPresented: $showConfig) {
                RelayServerConfigView { config in
                    entries = RelayConfigStore.loadList()
                    onConfigured(config)
                }
            }
            .onAppear {
                entries = RelayConfigStore.loadList()
            }
        }
    }

    private func row(_ entry: RelayServerEntry) -> some View {
        let users = RelayServerPicker.usedBy(entry, profiles: profiles)
        let isActive = entry.host == activeHost
        return Button {
            RelayServerPicker.makeActive(entry.config)
            entries = RelayConfigStore.loadList()
            onPicked(entry.config)
            dismiss()
        } label: {
            HStack(spacing: Theme.Spacing.s) {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(entry.config.displayTarget)
                        .font(Theme.Typography.bodyMedium)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text(usersLabel(users))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer(minLength: 0)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.Palette.accent)
                }
            }
            .padding(Theme.Spacing.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("relay-picker-row")
        .accessibilityValue(isActive ? L10n.t("当前使用") : "")
    }

    private func usersLabel(_ users: [MacProfile]) -> String {
        guard !users.isEmpty else { return L10n.t("没有 Mac 在用") }
        return users.map(\.displayName)
            .joined(separator: L10n.t("、"))
            + L10n.t(" 在用")
    }
}

#Preview {
    RelayServerConfigView()
}
