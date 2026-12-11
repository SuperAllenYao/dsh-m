import SwiftUI

/// 会话详情底部输入区（v6 底部面板）：面板内的「入口行 + 输入行」+ 顶部条件条。
///
/// 结构（DD-09）：只读提示 / 排队条 → 入口行（`SessionStatusStrip`）→ 输入行；
/// 作答提示（`uq-answered`）在 `SessionDetailView` 里排在整块最上面，共用同一个面板。
/// 视觉（DD-02 / DD-06 / DD-08）按已确认的设计稿 v5：
/// - 面板内没有贯穿整宽的分割线，也没有竖线分格（AC-01）；
/// - 入口行四项同高 28（`Theme.Size.dockEntry`）同一水平线、命中区用垂直内边距扩到 44；
/// - 输入框最小高 44（圆角 16），发送 / 中断键 44 正圆，两者底边对齐（AC-06）。
///
/// Button rules are resolved by `ComposerButtonState` (pure, unit-tested):
/// text -> send (queues while a turn runs), empty + running -> abort, empty +
/// idle -> disabled send, prompt in flight -> spinner.
struct ComposerView: View {
    @Binding var draft: String
    var isConnected: Bool
    var isRunning: Bool
    var sending: Bool
    var queued: PromptQueue = PromptQueue()
 /// v5.4 task-13: one-shot/external subagents are read-only from the phone.
    var isReadOnly: Bool = false
    var readOnlyReason: String? = nil

 // MARK: 入口行数据（v6：原 `SessionStatusStrip` 随面板并入，位置在输入行上方）

    var permissionsValue: String?
    var contextPressure: ContextPressureValue?
 /// Model entry trigger state; nil hides the model cell (subagent sessions).
    var modelTrigger: ModelTriggerState?
 /// shared entry: subagent count + live (subagent or job) state.
    var backgroundCount: Int = 0
    var backgroundRunning: Bool = false
    var onPermissionTap: () -> Void = {}
    var onModelTap: (() -> Void)? = nil
    var onBackgroundTap: (() -> Void)? = nil

    var onSend: () -> Void
    var onAbort: () -> Void
    var onSteerFirst: () -> Void

    private var state: ComposerButtonState {
        ComposerButtonState.resolve(draft: draft, isRunning: isRunning, sending: sending)
    }

    private var isButtonEnabled: Bool {
        guard state.isEnabled, !isReadOnly else { return false }
        if state.action == .abort { return true }
 // M2a fix: a non-empty draft must always be actionable. When the transport
 // is reconnecting/offline the tap now queue the prompt locally (SessionViewModel
 // flushes it on the next connected phase) instead of showing a dead grey button.
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            if isReadOnly, let readOnlyReason {
                readonlyHint(readOnlyReason)
            }
            if !isReadOnly, let banner = queued.localizedBannerText {
                queueBar(isConnected ? banner : banner + L10n.t("（未连接，重连后自动发送）"), tappable: isConnected)
            }
            SessionStatusStrip(
                permissionsValue: permissionsValue,
                contextPressure: contextPressure,
                modelTrigger: modelTrigger,
                backgroundCount: backgroundCount,
                backgroundRunning: backgroundRunning,
                onPermissionTap: onPermissionTap,
                onModelTap: onModelTap,
                onBackgroundTap: onBackgroundTap
            )
            inputRow
        }
    }

 // MARK: - 顶部条件条（DD-09：排队条与只读提示互斥，答案提示在其上、由详情页承载）

 /// 只读子代理：输入不可用 + 锁提示。标识 `composer-readonly-hint` 保持不变。
 /// 视觉按设计稿 `.qbanner`：透明底、无分割线，靠间距与入口行区分（AC-01 / AC-06）。
    private func readonlyHint(_ reason: String) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "lock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
            Text(reason)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.s)
        .padding(.vertical, Theme.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("composer-readonly-hint")
    }

 /// v5.4 thin queue bar: `排队中 N 条 · <首行…> · 点击立即介入`; tapping steers
 /// the oldest queued prompt immediately. 标识 `composer-queue-bar` 保持不变。
    private func queueBar(_ banner: String, tappable: Bool = true) -> some View {
        Button(action: { if tappable { onSteerFirst() } }) {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: tappable ? "clock.arrow.circlepath" : "icloud.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tappable ? Theme.Palette.accent : Theme.Palette.textTertiary)
                Text(banner)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.s)
            .padding(.vertical, Theme.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer-queue-bar")
    }

 // MARK: - 输入行（DD-08）

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.xs) {
            inputField
            actionButton
        }
 // 入口行与输入行的间距必须等于入口行与面板上缘的间距（用户 2026-12-11 要求）：
 // 入口行视觉 28 居中在 44 命中区里（上下各 8），strip 顶部再有 4 → 上间距 = 12；
 // 输入行底部原本只有 8，这里补 4 → 下间距同样 = 12。间距过小会让模型胶囊的
 // 44pt 命中区紧贴输入框，容易误触切换模型。
        .padding(.top, Theme.Spacing.xxs)
        .padding(.bottom, Theme.Spacing.xs)
    }

    private var inputField: some View {
        TextField(
            isReadOnly ? L10n.t("只读子代理，不能发送消息") : L10n.t("发消息给会话…"),
            text: $draft,
            axis: .vertical
        )
        .font(Theme.Typography.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .lineLimit(1...6)
        .padding(.horizontal, Theme.Spacing.s)
        .padding(.vertical, Theme.Spacing.s)
        .frame(minHeight: Theme.Size.control)
        .background(
            DockStyle.pillFill,
            in: RoundedRectangle(cornerRadius: DockStyle.inputRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DockStyle.inputRadius, style: .continuous)
                .strokeBorder(DockStyle.fieldStroke, lineWidth: 1)
        )
        .disabled(isReadOnly)
 // 设计稿 `.dockB.dim .field{opacity:.45}`：只读态输入区降透明度（仅视觉，禁用语义不变）。
        .opacity(isReadOnly ? 0.45 : 1)
        .accessibilityIdentifier("composer-input")
 // v5.5 §14.1: a vertical-axis SwiftUI TextField exposes only
 // its text line (17pt) as the accessibility frame, so this
 // read-only element reports the real control height for the
 // UI-test regression assertion (== send/abort button height).
 // It must sit after the identifier so it is not overridden.
        .overlay(
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("composer-input-frame")
                .allowsHitTesting(false)
        )
    }

 /// 发送 / 中断键：44 正圆（DD-08）。发送态 = 青→深青渐变；中断态沿用危险色语义；
 /// 空草稿/不可发送 = 静默底（与现状同语义），发送键与输入框底边对齐。
    private var actionButton: some View {
        Button {
            switch state.action {
            case .send: onSend()
            case .abort: onAbort()
            }
        } label: {
            ZStack {
                actionBackground
                if state.showsSpinner {
                    ProgressView().tint(Theme.Palette.accentInk)
                } else {
                    Image(systemName: state.action == .abort ? "stop.fill" : "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(iconColor)
                }
            }
            .frame(width: Theme.Size.control, height: Theme.Size.control)
            .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
            .contentShape(Circle())
        }
        .disabled(!isButtonEnabled)
 // 设计稿 `.dockB.dim .send{opacity:.4}`：只读态发送/中断键降透明度。
        .opacity(isReadOnly ? 0.4 : 1)
        .accessibilityIdentifier(state.action == .abort ? "composer-abort" : "composer-send")
    }

    @ViewBuilder
    private var actionBackground: some View {
        if state.showsSpinner {
            Circle().fill(Theme.Palette.surfaceRaised)
        } else {
            switch state.action {
            case .send:
                if state.isEnabled {
                    Circle().fill(
                        LinearGradient(
                            colors: [DockStyle.sendTop, DockStyle.sendBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    Circle().fill(Theme.Palette.surfaceRaised)
                }
            case .abort:
                Circle().fill(Theme.Palette.dangerMuted)
            }
        }
    }

    private var iconColor: Color {
        if state.showsSpinner { return Theme.Palette.accentInk }
        switch state.action {
        case .send: return state.isEnabled ? Theme.Palette.accentInk : Theme.Palette.textTertiary
        case .abort: return Theme.Palette.danger
        }
    }

    private var borderColor: Color {
        if state.showsSpinner { return Theme.Palette.border }
        switch state.action {
        case .send: return state.isEnabled && isConnected ? .clear : Theme.Palette.border
        case .abort: return Theme.Palette.dangerBorder
        }
    }
}

/// 入口行（DD-06 / AC-17）：一行四项 —— 权限圆（仅盾牌）→ 模型胶囊（名称 + 强度徽标）→
/// 上下文占用文字 → 后台胶囊（融合图标 + 计数）。四项视觉同高 28、同一水平线、全圆角族；
/// 三个可点入口的命中区用垂直内边距扩到 44（视觉仍是 28）。
struct SessionStatusStrip: View {
    var permissionsValue: String?
 /// Context-window usage (`projections.values.contextPressure`); the cell shows
 /// the window value + a colour-coded percentage (e.g. `1M · 53%`), never the
 /// literal "上下文窗口" wording (v0.2.0 revision).
    var contextPressure: ContextPressureValue?
 /// Model entry trigger state; nil hides the cell (subagent sessions).
    var modelTrigger: ModelTriggerState?
 /// shared entry: subagent count + live (subagent or job) state.
    var backgroundCount: Int = 0
    var backgroundRunning: Bool = false
    var onPermissionTap: () -> Void
    var onModelTap: (() -> Void)? = nil
    var onBackgroundTap: (() -> Void)? = nil

    static func permissionLabel(_ value: String?) -> String {
        switch value {
        case "read-only": return L10n.t("只读")
        case "workspace-write": return L10n.t("工作区可写")
        case "danger-full-access": return L10n.t("完全访问")
        case .some(let other): return other
        case .none: return L10n.t("权限未知")
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.xs) {
            permissionCell
            if let modelTrigger, let onModelTap {
                modelCell(modelTrigger, tap: onModelTap)
            }
            Spacer(minLength: Theme.Spacing.xs)
            contextWindowCell
            if let onBackgroundTap {
                BackgroundEntryCapsule(
                    count: backgroundCount,
                    isRunning: backgroundRunning,
                    onTap: onBackgroundTap
                )
                .padding(.vertical, hitTargetPadding)
                .contentShape(Rectangle())
            }
        }
        .frame(height: Theme.Size.dockTapTarget)
        .padding(.top, Theme.Spacing.xxs)
    }

 /// 视觉 28 → 命中区 44 的垂直补白（上下各 8）。
    private var hitTargetPadding: CGFloat {
        max(0, (Theme.Size.dockTapTarget - Theme.Size.dockEntry) / 2)
    }

 // MARK: - Model entry (v0.2.0, always visible; v6 名称 + 强度徽标)

    private func modelCell(_ trigger: ModelTriggerState, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            modelPill(trigger)
                .padding(.vertical, hitTargetPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("model-chip")
        .accessibilityLabel(L10n.t("模型"))
        .accessibilityValue(trigger.text)
    }

    private func modelPill(_ trigger: ModelTriggerState) -> some View {
 // 设计稿 `.pill.model{max-width:210px}`：先按内容自适应（短名称贴合内容），
 // 超过 210pt 才截断模型名 —— 上下文与后台入口保持单行、不被挤走（AC-03 / DEC-03）。
 // 不能用 `frame(maxWidth:)`：它会撑满到上限，短名称也会被拉成 210pt。
        CappedIntrinsicWidth(maxWidth: DockStyle.modelPillMaxWidth) {
            HStack(spacing: 6) {
                if let name = trigger.name {
                    Text(name)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let effort = trigger.effortName, !effort.isEmpty {
                        effortBadge(effort)
                    }
                } else {
 // 加载中 / 未选模型：只有文案（DD-07 保留 `text` 作加载态与无障碍值）。
                    Text(trigger.text)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if trigger.isLoading {
                    ProgressView()
                        .tint(Theme.Palette.accent)
                        .scaleEffect(0.6)
                        .frame(width: 10, height: 10)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, Theme.Spacing.s)
            .frame(height: Theme.Size.dockEntry)
            .background(Capsule().fill(DockStyle.pillFill))
            .overlay(Capsule().strokeBorder(DockStyle.pillStroke, lineWidth: 1))
        }
    }

 /// 推理强度徽标（DD-03 / DD-18）：10pt、accent 10% 底 + 25% 描边、圆角 5。
 /// 只在模型有推理元数据时出现；内容跟随实际所选强度（不写死）。
    private func effortBadge(_ effort: String) -> some View {
        Text(effort)
            .font(Theme.Typography.effortBadge)
            .foregroundStyle(Theme.Palette.accent)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                DockStyle.badgeFill,
                in: RoundedRectangle(cornerRadius: DockStyle.badgeRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DockStyle.badgeRadius, style: .continuous)
                    .strokeBorder(Theme.Palette.accent.opacity(0.25), lineWidth: 1)
            )
            .padding(.leading, 6)
            .fixedSize()
            .accessibilityHidden(true)
    }

 // MARK: - Context window (v5.5: window value + percentage, no wording, 无占用线)

    private var contextWindowCell: some View {
        HStack(spacing: 0) {
            Text(contextPressure?.windowText ?? "—")
                .font(Theme.Typography.monoSmall)
                .foregroundStyle(Theme.Palette.textTertiary)
                .monospacedDigit()
                .lineLimit(1)
            if contextPressure?.windowText != nil, let percent = contextPressure?.percent {
                Text(" · ")
                    .font(Theme.Typography.monoSmall)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .monospacedDigit()
                    .lineLimit(1)
                Text("\(percent)%")
                    .font(Theme.Typography.monoSmall.weight(.semibold))
                    .foregroundStyle(usageColor(contextPressure?.usageLevel))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("context-window")
        .accessibilityLabel(L10n.t("上下文窗口"))
        .accessibilityValue(contextPressure?.displayText ?? "—")
    }

 /// Four severity buckets: <50 neutral, 50–79 accent, 80–89 warning, >=90 danger.
    private func usageColor(_ level: ContextPressureValue.UsageLevel?) -> Color {
        switch level {
        case .low: return Theme.Palette.textSecondary
        case .moderate: return Theme.Palette.accent
        case .high: return Theme.Palette.warning
        case .critical: return Theme.Palette.danger
        case .none: return Theme.Palette.textTertiary
        }
    }

 // MARK: - Permission entry (DD-06: 28 圆形软底 + 仅盾牌图标, 命中区 44)

 /// 视觉只留盾牌图标（文字只在无障碍标签/值里，AC-02）；点击仍打开权限面板。
    private var permissionCell: some View {
        Button(action: onPermissionTap) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.Palette.accent)
                .frame(width: Theme.Size.dockEntry, height: Theme.Size.dockEntry)
                .background(Circle().fill(DockStyle.softFill))
                .overlay(Circle().strokeBorder(DockStyle.softStroke, lineWidth: 1))
                .padding(.vertical, hitTargetPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("permission-chip")
        .accessibilityLabel(L10n.f("权限：%@", Self.permissionLabel(permissionsValue)))
        .accessibilityValue(Self.permissionLabel(permissionsValue))
    }
}

/// 设计稿 v5 底部面板的取色 / 度量（DD-06 / DD-08）。
///
/// 这些是设计稿内的半透明白层、发送键渐变与输入框圆角，不属于 `Theme.Palette`；
/// DD-18 只允许新增 `Radius.dock` / `Size.dockEntry` / `Size.dockTapTarget` / 强度徽标字号
/// 四个 token，其余复用既有 spacing / typography / motion，所以这些一次性取值集中在
/// 本文件常量里，不在视图表达式里散写。
private enum DockStyle {
 /// `.iconbtn`：权限圆形软底 + 描边。
    static let softFill = Color.white.opacity(0.06)
    static let softStroke = Color.white.opacity(0.09)
 /// `.dockB .pill` / `.dockB .field`：胶囊与输入框底。
    static let pillFill = Color.white.opacity(0.07)
    static let pillStroke = Color.white.opacity(0.10)
 /// `.dockB .field` 描边（白色 11%）。
    static let fieldStroke = Color.white.opacity(0.11)
 /// `.effbadge`：强度徽标 accent 10% 底。
    static let badgeFill = Theme.Palette.accent.opacity(0.10)
 /// `.field{border-radius:16px}`。
    static let inputRadius: CGFloat = 16
 /// `.effbadge{border-radius:5px}`。
    static let badgeRadius: CGFloat = 5
 /// `.pill.model{max-width:210px}`。
    static let modelPillMaxWidth: CGFloat = 210
 /// `.send{background:linear-gradient(180deg,#3BE3F7,#16BEDB)}`。
    static let sendTop = Color(hex: 0x3BE3F7)
    static let sendBottom = Color(hex: 0x16BEDB)
}

/// 「先贴合内容、超过上限才截断」的宽度布局。
///
/// SwiftUI 的 `frame(maxWidth:)` 是**弹性**的：可用宽度足够时会撑满到上限（短模型名也会
/// 被拉成 210pt，与设计稿 `.pill.model` 的「按内容宽 + max-width」不一致）。这里显式
/// 返回 `min(内容理想宽, min(maxWidth, 可用宽))`，再把该宽度作为提案交给子视图，
/// 超长名称这才由 `lineLimit(1)` + `.truncationMode(.tail)` 截断。
private struct CappedIntrinsicWidth: Layout {
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(.unspecified)
        let available = proposal.width ?? .infinity
        let width = min(ideal.width, min(maxWidth, available))
        let height = subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// shared entry for subagents + background jobs.
///
/// Fused icon (subagent top-left, terminal bottom-right, diagonal seam) inside
/// a 28pt-tall capsule (v6, DD-06/DD-18); the width follows the measured content
/// width so the left/right padding is exactly half of the former fixed 52pt
/// capsule padding (0 digits ≈34pt, 1 digit ≈38pt, 2 digits ≈41pt). The count is
/// the subagent count (hidden when 0). While any subagent or job is live the
/// existing 26%-perimeter beam animates along the border; Reduce Motion degrades
/// to a static accent border.
struct BackgroundEntryCapsule: View {
    var count: Int
    var isRunning: Bool
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

 /// Measured natural width of the content row (icon + optional digits).
 /// Defaults to the one-digit width (15 + 3 + ≈6.3) so the first layout pass
 /// starts near the final width instead of a visibly wrong one.
    @State private var contentWidth: CGFloat = 24.3

    private var tint: Color { Theme.Palette.accent }

 /// Width formula (AC-12/AC-13). The pre-fix capsule was 52pt wide with the
 /// content centred, so keeping exactly half of that padding gives
 /// `(52 + w) / 2`; the 0/1/2-digit states all stay on this exact formula.
    static let referenceWidth: CGFloat = 52
 /// Floor for very wide counts: the halving formula would otherwise let the
 /// digits touch the 1pt stroke (only 3+ digits with `w > 44` are affected).
    static let minSidePadding: CGFloat = 4

    static func width(contentWidth: CGFloat) -> CGFloat {
        let halvedPadding = (referenceWidth + contentWidth) / 2
        return max(halvedPadding, contentWidth + minSidePadding * 2)
    }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                Capsule()
                    .fill(tint.opacity(0.06))
                Capsule()
                    .strokeBorder(borderColor, lineWidth: borderWidth)
                if isRunning, !reduceMotion {
                    SubagentBeamOverlay()
                        .accessibilityHidden(true)
                }
                HStack(spacing: 3) {
                    FusedBackgroundIcon(size: 15, color: tint)
                    if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(tint)
                    }
                }
 // fixedSize keeps the reported width at the content's natural
 // size (never compressed by the capsule's current width), so a
 // wide count can't get the measurement stuck too small.
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { measured in
 // 未完成布局时可能上报 0，不能把胶囊宽度带偏。
                    guard measured > 0 else { return }
                    if measured != contentWidth {
                        contentWidth = measured
                    }
                    Self.probe(measured: measured, count: count)
                }
            }
            .frame(width: Self.width(contentWidth: contentWidth), height: Theme.Size.dockEntry)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("background-entry")
        .accessibilityLabel(L10n.t("后台任务"))
        .accessibilityValue("\(isRunning ? "running" : "idle"):\(count)")
    }

 /// 探针（设计 §7.1）：`DSHM_CAPSULE_PROBE=1` 时输出实测内容宽与胶囊宽，
 /// 验证段据此对照宽度公式；非 DEBUG 或未开启时零开销。
    private static func probe(measured: CGFloat, count: Int) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["DSHM_CAPSULE_PROBE"] == "1" else { return }
        NSLog("[CAPSULE] content=%.2f width=%.2f count=%d",
              measured, width(contentWidth: measured), count)
        #endif
    }

    private var borderColor: Color {
        isRunning && reduceMotion ? tint.opacity(0.65) : Theme.Palette.accentBorder
    }

    private var borderWidth: CGFloat {
        isRunning && reduceMotion ? 1.2 : 1
    }
}

/// Fused "subagent + terminal" icon approved on: both glyphs are
/// authored in the same 24-unit box, each clipped by the square's diagonal
/// (seam endpoints (3.4,20.4)-(19.4,4.5)); glyph stroke 1.25, seam 1.1.
struct FusedBackgroundIcon: View {
    var size: CGFloat = 15
    var color: Color

    private var glyphStroke: StrokeStyle { StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round) }

    var body: some View {
        ZStack {
            subagent
                .clipShape(FusedTopLeftHalf())
            terminal
                .clipShape(FusedBottomRightHalf())
            Path { path in
                path.move(to: CGPoint(x: 3.4, y: 20.4))
                path.addLine(to: CGPoint(x: 19.4, y: 4.5))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        }
        .frame(width: 24, height: 24)
        .scaleEffect(size / 24)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var subagent: some View {
        ZStack {
            Path(ellipseIn: CGRect(x: 5.3, y: 4.5, width: 6.2, height: 6.2))
                .stroke(color, style: glyphStroke)
            Path { path in
                path.addArc(
                    center: CGPoint(x: 8.9, y: 17.2),
                    radius: 5.5,
                    startAngle: .degrees(180),
                    endAngle: .degrees(0),
                    clockwise: false
                )
            }
            .stroke(color, style: glyphStroke)
            Path(ellipseIn: CGRect(x: 14.1, y: 8.4, width: 3.6, height: 3.6))
                .stroke(color, style: glyphStroke)
        }
    }

    private var terminal: some View {
        ZStack {
            Path(roundedRect: CGRect(x: 6.6, y: 12.2, width: 12.8, height: 8.2), cornerRadius: 2)
                .stroke(color, style: glyphStroke)
            Path { path in
                path.move(to: CGPoint(x: 9.9, y: 15.2))
                path.addLine(to: CGPoint(x: 12.3, y: 17))
                path.addLine(to: CGPoint(x: 9.9, y: 18.8))
            }
            .stroke(color, style: glyphStroke)
            Path { path in
                path.move(to: CGPoint(x: 14.6, y: 18.8))
                path.addLine(to: CGPoint(x: 17.4, y: 18.8))
            }
            .stroke(color, style: glyphStroke)
        }
    }
}

private struct FusedTopLeftHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct FusedBottomRightHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Traveling accent beam along the capsule outline (B, "边框流光").
private struct SubagentBeamOverlay: View {
    var duration: Double = 1.6
    var span: Double = 0.26

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: duration) / duration
            let shape = RoundedRectangle(cornerRadius: Theme.Size.dockEntry / 2, style: .continuous)
            ZStack {
                beam(shape: shape, progress: phase, color: Theme.Palette.accent.opacity(0.30), width: 4.5)
                    .blur(radius: 1.5)
                beam(shape: shape, progress: phase, color: Theme.Palette.accent, width: 1.8)
            }
        }
    }

    @ViewBuilder
    private func beam(shape: RoundedRectangle, progress: Double, color: Color, width: CGFloat) -> some View {
        let end = progress + span
        if end <= 1 {
            shape.trim(from: CGFloat(progress), to: CGFloat(end))
                .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
        } else {
            shape.trim(from: CGFloat(progress), to: 1)
                .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
            shape.trim(from: 0, to: CGFloat(end - 1))
                .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
    }
}
