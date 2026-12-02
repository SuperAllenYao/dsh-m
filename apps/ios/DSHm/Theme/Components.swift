import CoreText
import SwiftUI

// MARK: - Surfaces

/// Standard card surface: surface fill + hairline border + r-md radius.
struct CardSurface: ViewModifier {
    var emphasized: Bool = false
    var radius: CGFloat = Theme.Radius.lg
    var padding: CGFloat? = Theme.Spacing.m

    func body(content: Content) -> some View {
        content
            .padding(padding ?? 0)
            .background(Theme.Palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(emphasized ? Theme.Palette.accentBorder : Theme.Palette.border, lineWidth: 1)
            )
    }
}

extension View {
    func cardSurface(emphasized: Bool = false, radius: CGFloat = Theme.Radius.lg, padding: CGFloat? = Theme.Spacing.m) -> some View {
        modifier(CardSurface(emphasized: emphasized, radius: radius, padding: padding))
    }

 /// Applies the single-accent CTA glow (baseline §1: <=1 per screen, area <5%).
    func accentGlow(active: Bool = true) -> some View {
        shadow(color: active ? Theme.Palette.accent.opacity(0.35) : .clear, radius: 12, x: 0, y: 2)
    }
}

// MARK: - Status

struct StatusDot: View {
    var color: Color = Theme.Palette.accent
    var size: CGFloat = 6
    var pulsing: Bool = false

    @State private var visible = true

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(pulsing && !visible ? 0.35 : 1)
            .animation(pulsing ? .easeInOut(duration: 1.0).repeatForever(autoreverses: true) : .default, value: visible)
            .onAppear {
                if pulsing { visible = false }
            }
            .accessibilityHidden(true)
    }
}

/// Small pill chip (approval badge, permission chip, counts).
struct Chip: View {
    var text: String
    var color: Color = Theme.Palette.textSecondary
    var background: Color = Theme.Palette.surfaceRaised
    var borderColor: Color = Theme.Palette.border
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(Theme.Typography.label)
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(background, in: Capsule())
        .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
    }
}

struct SectionLabel: View {
    var text: String

    var body: some View {
        Text(L10n.t(text))
            .font(Theme.Typography.captionMedium)
            .foregroundStyle(Theme.Palette.textTertiary)
            .textCase(nil)
    }
}

// MARK: - Buttons

/// Primary CTA: accent fill, accent-ink label. Glow is opt-in per screen.
struct PrimaryButtonStyle: ButtonStyle {
    var glow: Bool = false
    var enabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.button)
            .foregroundStyle(enabled ? Theme.Palette.accentInk : Theme.Palette.textTertiary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(enabled ? Theme.Palette.accent : Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .accentGlow(active: glow && enabled)
            .opacity(configuration.isPressed ? 0.86 : 1)
    }
}

/// Secondary / destructive outline button.
struct OutlineButtonStyle: ButtonStyle {
    var tint: Color = Theme.Palette.textPrimary
    var border: Color = Theme.Palette.borderStrong
    var width: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.button)
            .foregroundStyle(tint)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .frame(width: width)
            .frame(height: 46)
            .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous).strokeBorder(border, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: - Tool glyphs (v5 05: tool-call rows use a glyph + name)

enum ToolGlyph {
    static func symbol(for toolName: String) -> String {
        switch toolName.lowercased() {
        case "bash", "run_code", "job_output", "job_kill", "job_list": return "terminal"
        case "read": return "doc.text"
        case "edit", "write": return "square.and.pencil"
        case "grep": return "magnifyingglass"
        case "glob": return "folder"
        case "web_search": return "globe"
        case "web_fetch": return "safari"
        case "read_image": return "photo"
        case "todo_write": return "checklist"
        case "subagent", "spawn_teammate", "send_message", "wait_agent", "interrupt_agent", "list_agents": return "person.2"
        case "agent", "task": return "person.2"
        case "present": return "shippingbox"
        case "ask_user_question": return "questionmark.bubble"
        default: return "wrench.and.screwdriver"
        }
    }

    static func displayName(for toolName: String) -> String {
        switch toolName.lowercased() {
        case "bash": return "Bash"
        case "run_code": return "Run code"
        case "read": return "Read"
        case "edit": return "Edit"
        case "write": return "Write"
        case "grep": return "Grep"
        case "glob": return "Glob"
        case "web_search": return "Web search"
        case "web_fetch": return "Web fetch"
        case "read_image": return "Read image"
        case "todo_write": return "Todo"
        case "present": return "Deliverables"
        case "ask_user_question": return "Ask"
        default: return toolName
        }
    }
}

// MARK: - Empty / error states

struct EmptyStateView: View {
    var icon: String
    var title: String
    var message: String?

    var body: some View {
        VStack(spacing: Theme.Spacing.s) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.Palette.textTertiary)
            Text(L10n.t(title))
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textSecondary)
            if let message {
                Text(L10n.t(message))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Spacing.xxl)
    }
}

struct InlineErrorView: View {
    var message: String
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.xs) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.Palette.danger)
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let retry {
                Button(L10n.t("重试"), action: retry)
                    .font(Theme.Typography.captionMedium)
                    .foregroundStyle(Theme.Palette.accent)
            }
        }
        .padding(Theme.Spacing.s)
        .background(Theme.Palette.dangerMuted, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Theme.Palette.dangerBorder, lineWidth: 1))
    }
}


// MARK: - Brand / screen chrome

/// App mark used in the top-left of screens ("DSH·m" with accent glyph).
struct BrandMark: View {
    var showWordmark: Bool = true

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .fill(Theme.Palette.accentSoft)
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Theme.Palette.accentBorder, lineWidth: 1))
                Text(">_")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.Palette.accent)
            }
            .frame(width: 30, height: 30)
            if showWordmark {
                Text("DSH·m")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("DSH-m")
    }
}

/// Connection state pill: dot + label (+ optional detail).
struct ConnectionStatusPill: View {
    var phase: LinkService.Phase
    var detail: String? = nil

    private var dotColor: Color {
        switch phase {
        case .connected: return Theme.Palette.accent
        case .connecting, .reconnecting: return Theme.Palette.warning
        case .unpaired, .disconnected: return Theme.Palette.textTertiary
        case .needsRepair: return Theme.Palette.danger
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: dotColor, size: 6, pulsing: phase.isBusy)
            Text(phase.label)
                .font(Theme.Typography.captionMedium)
                .foregroundStyle(phase.isConnected ? Theme.Palette.textSecondary : Theme.Palette.textTertiary)
 // The brand row now also carries the app version, so the pill must
 // stay single-line and let the host detail truncate instead.
                .lineLimit(1)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, Theme.Spacing.s)
        .padding(.vertical, 6)
        .background(Theme.Palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
        .accessibilityIdentifier("connection-status")
    }
}

/// Big screen title stack (display + subtitle).
struct ScreenTitle: View {
    var title: String
    var subtitle: String?
 /// workspace list: place the subtitle on the title's right on the
 /// same line (trailing-truncated) instead of stacking it underneath.
    var subtitleInline: Bool = false

    var body: some View {
        if subtitleInline {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
                titleText
                if let subtitle, !subtitle.isEmpty {
                    Text(L10n.t(subtitle))
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                titleText
                if let subtitle, !subtitle.isEmpty {
                    Text(L10n.t(subtitle))
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var titleText: some View {
        Text(L10n.t(title))
            .font(Theme.Typography.display)
            .foregroundStyle(Theme.Palette.textPrimary)
    }
}

/// Folder glyph for a workspace group header.
///
/// SF Symbols ships no open-folder glyph, so the glyph is self-drawn from one
/// fixed back plate (the closed folder silhouette) plus **one animatable front
/// cover**. On toggle the cover's outline morphs from the closed silhouette into
/// the tilted open position — revealing the back plate's tab/lid — while the
/// tint cross-fades from textTertiary to accent. Both directions are driven by
/// `Theme.Motion.folder`: it is a single icon changing shape, never a symbol
/// swap, and the 18x15 pt canvas keeps the row from shifting.
struct WorkspaceFolderIcon: View {
    var expanded: Bool

    private static let glyphSize = CGSize(width: 18, height: 15)

    private var progress: CGFloat { expanded ? 1 : 0 }

    var body: some View {
        ZStack {
 // Back plate = closed folder silhouette. It sits behind the closed
 // cover and is revealed above it once the cover swings open.
            WorkspaceFolderBackPlate()
                .fill(Theme.Palette.textTertiary.opacity(0.10))
                .overlay(WorkspaceFolderBackPlate().stroke(Theme.Palette.textTertiary, lineWidth: 1.1))
                .opacity(expanded ? 0 : 1)
            WorkspaceFolderBackPlate()
                .fill(Theme.Palette.accent.opacity(0.14))
                .overlay(WorkspaceFolderBackPlate().stroke(Theme.Palette.accent.opacity(0.65), lineWidth: 0.9))
                .opacity(expanded ? 1 : 0)
 // Front cover — the animated part. Gray outline fades out while the
 // accent fill fades in; the outline itself interpolates closed→open.
            WorkspaceFolderFrontCover(progress: progress)
                .stroke(Theme.Palette.textTertiary, lineWidth: 1.1)
                .opacity(expanded ? 0 : 1)
            WorkspaceFolderFrontCover(progress: progress)
                .fill(Theme.Palette.accent)
                .opacity(expanded ? 1 : 0)
        }
        .frame(width: Self.glyphSize.width, height: Self.glyphSize.height)
        .animation(Theme.Motion.folder, value: expanded)
        .accessibilityHidden(true)
    }
}

/// Back plate: tab + body silhouette; identical to the closed icon outline, so
/// the closed cover sits exactly on top of it.
private struct WorkspaceFolderBackPlate: Shape {
    func path(in rect: CGRect) -> Path {
        Self.polygon(Self.points, in: rect)
    }

    static let points: [CGPoint] = [
        CGPoint(x: 0.06, y: 0.24),
        CGPoint(x: 0.44, y: 0.24),
        CGPoint(x: 0.52, y: 0.34),
        CGPoint(x: 0.94, y: 0.34),
        CGPoint(x: 0.94, y: 0.88),
        CGPoint(x: 0.84, y: 0.94),
        CGPoint(x: 0.16, y: 0.94),
        CGPoint(x: 0.06, y: 0.88)
    ]

    static func polygon(_ points: [CGPoint], in rect: CGRect) -> Path {
        var path = Path()
        for (index, point) in points.enumerated() {
            let resolved = CGPoint(x: rect.minX + point.x * rect.width,
                                   y: rect.minY + point.y * rect.height)
            if index == 0 {
                path.move(to: resolved)
            } else {
                path.addLine(to: resolved)
            }
        }
        path.closeSubpath()
        return path
    }
}

/// Front cover outline: animates between the closed silhouette and the tilted
/// open cover position (top edge swings down/out, revealing the back plate).
private struct WorkspaceFolderFrontCover: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = min(max(progress, 0), 1)
        let points = zip(Self.closedPoints, Self.openPoints).map { closed, open in
            CGPoint(x: closed.x + (open.x - closed.x) * clamped,
                    y: closed.y + (open.y - closed.y) * clamped)
        }
        return WorkspaceFolderBackPlate.polygon(points, in: rect)
    }

 /// Closed: the front of the folder, coincident with the back plate.
    private static let closedPoints: [CGPoint] = [
        CGPoint(x: 0.06, y: 0.24),
        CGPoint(x: 0.44, y: 0.24),
        CGPoint(x: 0.52, y: 0.34),
        CGPoint(x: 0.94, y: 0.34),
        CGPoint(x: 0.94, y: 0.88),
        CGPoint(x: 0.84, y: 0.94),
        CGPoint(x: 0.16, y: 0.94),
        CGPoint(x: 0.06, y: 0.88)
    ]

 /// Open: the cover has swung down/out; its sloped top edge reveals the lid.
    private static let openPoints: [CGPoint] = [
        CGPoint(x: 0.02, y: 0.48),
        CGPoint(x: 0.36, y: 0.44),
        CGPoint(x: 0.52, y: 0.44),
        CGPoint(x: 0.96, y: 0.40),
        CGPoint(x: 0.96, y: 0.88),
        CGPoint(x: 0.84, y: 0.94),
        CGPoint(x: 0.16, y: 0.94),
        CGPoint(x: 0.02, y: 0.88)
    ]
}

// MARK: - Formatters

enum DisplayFormat {
    static func relativeTime(_ epochMillis: Int64?) -> String {
        guard let epochMillis else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(epochMillis) / 1000)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = L10n.displayLocale
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func clock(_ epochMillis: Int64?) -> String {
        guard let epochMillis else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(epochMillis) / 1000)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    static func bytes(_ count: Int?) -> String {
        guard let count else { return "" }
        if count < 1024 { return "\(count) B" }
        if count < 1024 * 1024 { return String(format: "%.1f KB", Double(count) / 1024) }
        return String(format: "%.1f MB", Double(count) / 1024 / 1024)
    }

    static func duration(_ millis: Int64?) -> String {
        guard let millis else { return "" }
        if millis < 1000 { return "\(millis)ms" }
        return String(format: "%.1fs", Double(millis) / 1000)
    }
}

// MARK: - 多 Mac：切换器 / 横幅 / 提示条（IMP-7；设计稿 #list #menu #offline #repair #add-success #unpair-done）

/// 多 Mac 界面的纯呈现逻辑：输入是 `MacProfileController` 已经算好的字段（档案数、当前连接相位、
/// 探测结果、档案连接结果），输出给列表头部菜单 / 底部横幅 / 设置行用。不读 controller，便于单测
/// （`MacSwitcherPresentationTests`）。状态词本身以 `controller.statusWord(for:)` 为准，这里不重复。
enum MacSwitcherPresentation {
    /// BASIS-40 兜底开关：模拟器实证（IMP-7 `evidence/impl/IMP-7/menu.png`）iOS 上下文菜单会把 SwiftUI 自定义圆点整个丢弃
    /// （连单色模板都不渲染），只认 SF Symbol → 置 true 用形状区分：实心圆 = 在线、空心圆 = 离线、
    /// 「需要重新配对」= 感叹圆（DEC-14 的二值状态点仍是二值，呈现级差异记 AMEND）。
    static let menuDotUsesSymbol = true

    /// 菜单项状态点用的 SF Symbol（`menuDotUsesSymbol` 为 true 时）。
    static func menuDotSymbol(_ dot: Dot) -> String {
        switch dot {
        case .online, .busy: return "circle.fill"
        case .offline: return "circle"
        case .needsRepair: return "exclamationmark.circle"
        }
    }

    /// 档案状态点（DEC-14：菜单里二值在线 / 灰；设置行与详情多一个「需要重新配对」的红点，稿 #settings）。
    enum Dot: Equatable {
        case online
        case offline
        case needsRepair
        case busy
    }

    /// 底部连接横幅的模型（DD-07 / DEC-16；稿 #connecting #offline #offline-stale #offline-single #repair）。
    struct Banner: Equatable {
        enum Kind: Equatable { case connecting, disconnected, needsRepair }
        var kind: Kind
        /// 整句文案（已本地化）。
        var text: String
        /// 「切换 Mac」只在档案 >1 且断开时出现（AC-09 / AC-10）；连接中 / 需要重新配对按稿不出现。
        var showsSwitchMac: Bool
        /// 断开时的「重连」；需要重新配对时换成「重新配对」（对被撤销的手机「重连」没有意义，DEC-16）。
        var showsReconnect: Bool
        var showsRepair: Bool
        var showsSpinner: Bool { kind == .connecting }
    }

    /// 文案集中在此，测试可与视图取同一份。
    struct Strings: Equatable {
        var connecting = L10n.t("正在连接 Mac…")
        var disconnected = L10n.t("连接已断开")
        var needsRepair = L10n.t("设备已被撤销，请重新配对")
        var switchMac = L10n.t("切换 Mac")
        var reconnect = L10n.t("重连")
        var repair = L10n.t("重新配对")
        init() {}
    }

    /// 读 `controller.profiles.count` / `link.phase` / 当前档案 `lastOutcome` / `controller.currentConnectingRound`（DD-17）。
    /// 已连上 → 没有横幅；需要重新配对（档案结果或相位任一）→ 稿 #repair，只有「重新配对」；
    /// 「连接中」类轮（首轮 / 用户主动重连）进行中 → 稿 #connecting「正在连接 Mac…」转圈、无按钮；
    /// 其它轮（backoff / sceneActive / pageEnter / pathChange）进行中不改档案状态：`online` 的 Mac 在第一轮
    /// 自动重试期间不出横幅，`disconnected` 的 Mac 后台轮保持稿 #offline；
    /// 断开 → 稿「连接已断开」，档案 >1 先「切换 Mac」再「重连」（#offline），只有一台就只有「重连」（#offline-single）。
    static func banner(
        profileCount: Int,
        phase: LinkService.Phase,
        outcome: MacProfileOutcome,
        isConnectingRound: Bool = false,
        strings: Strings = Strings()
    ) -> Banner? {
        if outcome == .needsRepair {
            return Banner(kind: .needsRepair, text: strings.needsRepair, showsSwitchMac: false, showsReconnect: false, showsRepair: true)
        }
        if case .needsRepair = phase {
            return Banner(kind: .needsRepair, text: strings.needsRepair, showsSwitchMac: false, showsReconnect: false, showsRepair: true)
        }
        guard !phase.isConnected else { return nil }
        if phase.isBusy {
            if isConnectingRound {
                return Banner(kind: .connecting, text: strings.connecting, showsSwitchMac: false, showsReconnect: false, showsRepair: false)
            }
            // 自动重试轮进行中不改档案状态：online 的 Mac 不出横幅；disconnected 的落到下面的 #offline
            guard outcome != .online else { return nil }
        }
        return Banner(
            kind: .disconnected,
            text: strings.disconnected,
            showsSwitchMac: profileCount > 1,
            showsReconnect: true,
            showsRepair: false
        )
    }

    /// 菜单 / 设置行的状态点：当前这台按「档案结果 + 当前轮」（DD-17，与状态词同一口径）——连上 = 在线、
    /// 「连接中」类轮进行中 = 黄点脉冲、其它轮进行中按档案结果（online = 在线、否则灰）、空闲 = 灰；
    /// 其它看 `controller.probeOnline`（探测成功 = 在线）；档案结果为「需要重新配对」一律红点（稿 #settings）。
    static func dot(
        isCurrent: Bool,
        phase: LinkService.Phase,
        probeOnline: Bool,
        lastOutcome: MacProfileOutcome,
        isConnectingRound: Bool = false
    ) -> Dot {
        if lastOutcome == .needsRepair { return .needsRepair }
        if isCurrent {
            if phase.isConnected { return .online }
            if phase.isBusy {
                if isConnectingRound { return .busy }
                return lastOutcome == .online ? .online : .offline
            }
            return .offline
        }
        return probeOnline ? .online : .offline
    }

    /// 设置「Mac」分组每行右侧的尾注（稿 #settings）：在线 / 连接中留空；需要重新配对显示「需要重新配对」且不显示时间；
    /// 已断开 / 离线显示「<最近在线>在线」。
    static func settingsTrail(statusWord: String, lastOnlineText: String?) -> String? {
        if statusWord == MacProfileTexts.needsRepair { return MacProfileTexts.needsRepair }
        guard statusWord == MacProfileTexts.disconnected || statusWord == MacProfileTexts.offline,
              let lastOnlineText else { return nil }
        return L10n.f("%@在线", lastOnlineText)
    }

    /// 解绑确认文案按 `controller.unpairConfirmationKind(for:)` 三选一（稿 `unpairCopy`；弹窗与详情脚注共用一份）：
    /// 在线 → 两边都解除；离线 → 写明这台 Mac 仍会记得本手机；已撤销本手机 → 只涉及这台手机。
    static func unpairConfirmationMessage(_ kind: MacProfileController.UnpairConfirmationKind) -> String {
        switch kind {
        case .online:
            return L10n.t("解绑后这台手机不再显示它的会话，已缓存的会话内容会被清除；同时会让这台 Mac 忘掉本手机。")
        case .offline:
            return L10n.t("这台 Mac 当前离线：解绑后这台手机不再显示它的会话，已缓存的会话内容会被清除；这台 Mac 仍会记得本手机，换新手机前要在那台 Mac 上点「撤销」。")
        case .needsRepair:
            return L10n.t("解绑后这台手机不再显示它的会话，已缓存的会话内容会被清除。")
        }
    }

    /// 横幅按钮顺序（稿 #offline：「切换 Mac」在「重连」前面），给视图与测试同一份。
    static func bannerButtons(_ banner: Banner, strings: Strings = Strings()) -> [(title: String, id: String, action: BannerAction)] {
        var buttons: [(String, String, BannerAction)] = []
        if banner.showsSwitchMac { buttons.append((strings.switchMac, "banner-switch-mac", .switchMac)) }
        if banner.showsRepair { buttons.append((strings.repair, "banner-repair", .repair)) }
        if banner.showsReconnect { buttons.append((strings.reconnect, "banner-reconnect", .reconnect)) }
        return buttons
    }

    /// 改名弹窗（稿 #rename / DEF-016，AMEND A-6）正文 = 固定说明 + 一行静态规则「名字须为 1–30 个字」。
    /// 系统 alert 的正文在呈现后不可变（模拟器实证），稿里的动态红字提示做不到；「保存」按
    /// `renameSaveEnabled(_:)` 禁用即是输入反馈，规则行常驻说明原因。列表页与设置详情页两处弹窗共用。
    static func renameAlertMessage() -> Text {
        Text(L10n.t("只在这台手机上显示，不会改变 Mac 的电脑名。"))
            + Text("\n")
            + Text(MacProfileTexts.renameRule)
    }

    /// 改名弹窗「保存」是否可用（DEF-016：trim 后为空 / 超过 30 字禁用）。
    static func renameSaveEnabled(_ draft: String) -> Bool {
        MacProfileController.renameValidation(draft) == nil
    }

    // MARK: - DEF-015：系统 Menu 菜单项标题的预截断

    /// iOS 26+ 的系统 `Menu` 把长标题换成多行，而菜单项标题由 UIKit 渲染，SwiftUI 的 `lineLimit` 管不到
    /// （模拟器实证：加了仍 3 行）。所以按可用宽度把**字符串**截成一行「…」；TC-10 的判定量读 a11y label，本就要字符串级截断。
    /// 宽度用 CoreText 按系统字体量（不引入 UIKit）；字号取 15pt（略大于菜单标题实际字号，宁可多截一个字也不换行）。
    static let menuTitleFontSize: CGFloat = 15
    /// 菜单弹出层比标签宽，扣掉状态点图标列与内边距后给标题的宽度余量（保守估计，各机型通用）。
    static let menuTitleWidthAllowance: CGFloat = 60
    static let menuTitleMinWidth: CGFloat = 110

    /// 头部菜单标签（名字 + 箭头）的实测宽度 → 菜单项标题可用宽度。
    static func menuTitleMaxWidth(labelWidth: CGFloat) -> CGFloat {
        max(menuTitleMinWidth, labelWidth - menuTitleWidthAllowance)
    }

    /// 单行尾截断：放得下原样返回；放不下取最长前缀 + 「…」（按字符数二分，宽度用 `textWidth`）。
    static func menuTitle(_ name: String, maxWidth: CGFloat, fontSize: CGFloat = menuTitleFontSize) -> String {
        guard maxWidth > 0, !name.isEmpty else { return name }
        if textWidth(name, fontSize: fontSize) <= maxWidth { return name }
        let chars = Array(name)
        var low = 0, high = chars.count - 1, best = 0
        while low <= high {
            let mid = (low + high) / 2
            let candidate = String(chars[0...mid]) + "…"
            if textWidth(candidate, fontSize: fontSize) <= maxWidth {
                best = mid + 1
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return String(chars[0..<best]) + "…"
    }

    /// 系统字体下单行文本宽度（CoreText 公有 API：`CTFontCreateUIFontForLanguage` + `kCTFontAttributeName`，不引入 UIKit）。
    nonisolated static func textWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName(".AppleSystemUIFont" as CFString, fontSize, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font]
        ))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    enum BannerAction: Equatable {
        /// 「切换 Mac」= 打开头部切换菜单（AC-09：点「切换 Mac」展开菜单）。
        case switchMac
        /// 「重新配对」= 配对 sheet（`controller.addMac()`）。
        case repair
        /// 「重连」= `link.reconnectNow()`。
        case reconnect
    }
}

/// 档案状态点（菜单行 / 设置行）：读 `MacSwitcherPresentation.dot(...)` 的结果上色——
/// 在线 = 强调色、离线 = 灰、需要重新配对 = 红、连接中 = 黄并脉冲（与头部胶囊同一套色）。
struct MacStatusDot: View {
    var dot: MacSwitcherPresentation.Dot
    var size: CGFloat = 7
    var body: some View {
        StatusDot(color: color, size: size, pulsing: dot == .busy)
    }
    private var color: Color {
        switch dot {
        case .online: return Theme.Palette.accent
        case .offline: return Theme.Palette.textTertiary
        case .needsRepair: return Theme.Palette.danger
        case .busy: return Theme.Palette.warning
        }
    }
}

/// 头部状态胶囊（多 Mac）：文案与颜色读 `controller.statusWord(for: current)` 的输入（当前档案结果 + `link.phase`），
/// 与底部横幅 / 设置详情同一套状态词（稿 #repair 的「需要重新配对」来自档案结果，不只是连接相位）。
struct MacStatusPill: View {
    var word: String
    var dot: MacSwitcherPresentation.Dot
    var body: some View {
        HStack(spacing: 6) {
            MacStatusDot(dot: dot, size: 6)
            Text(word)
                .font(Theme.Typography.captionMedium)
                .foregroundStyle(dot == .online ? Theme.Palette.textSecondary : Theme.Palette.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, Theme.Spacing.s)
        .padding(.vertical, 6)
        .background(Theme.Palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
        .accessibilityIdentifier("connection-status")
    }
}

/// 多 Mac 提示条（稿 #add-success #unpair-done #unpair-current）：读 `controller.toast.text`（或改名提示），
/// 头部下方居中的胶囊；约 3 秒自动消失（controller 侧计时）或点击消失。
struct MacToastCapsule: View {
    var text: String
    var body: some View {
        Text(text)
            .font(Theme.Typography.captionMedium)
            .foregroundStyle(Theme.Palette.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, Theme.Spacing.m)
            .padding(.vertical, 9)
            .background(Color(hex: 0x121C29), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.Palette.borderStrong, lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 15, y: 10)
            .accessibilityIdentifier("toast")
    }
}
