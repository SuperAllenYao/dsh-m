import SwiftUI
import UIKit

/// 「DSH 插件安装」指引的全屏弹层（design v2；AC-03/AC-14/AC-15）。
///
/// 视图契约（入口 T3 的固定用法，不得要求外部 binding / 回调）：
/// ```swift
/// .fullScreenCover(isPresented: $showGuide) { SetupGuideView() }
/// ```
/// 无参初始化、内部用 `@Environment(\.dismiss)` 自行关闭。
///
/// 只依赖 `SetupGuideContent`（内容结构 + key）与 `Theme`（视觉 token）：
/// - 内容全部内嵌，不发任何网络请求、不读连接层（AC-13/AC-16）；
/// - 步骤与复制态是本视图 `@State`，弹层重开即回到第 1 步（数据与状态 §4）；
/// - 关闭路径四条：× 按钮、内容顶部下拉 >90pt、第 3 步「稍后再配」与「去 Mac 上部署」
///   （后两者只 `dismiss()`，不做任何部署动作；AC-08/AC-14）。
struct SetupGuideView: View {

    // MARK: - 度量常量
    //
    // 设计稿（本地设计资产，不入库）
    // 里不在 Theme 词汇表中的只有布局高度/宽度；颜色取 Palette、圆角取 Radius、间距取 Spacing：
    //   `.sheet-head` 高 62 · `.sheet-head .x` 30 · `.step-item .bar` 高 3 / 圆角 2
    //   `.copy` 高 30 / 最小宽 62 · `.step .n` 22 · `.sect-head .idx` 24
    //   `.btn-ghost` / `.btn-cta` 高 50 · 第 2 步「上一步」宽 108 · 第 3 步「上一步」宽 84
    private static let headerHeight: CGFloat = 62
    private static let closeButtonDiameter: CGFloat = 30
    private static let stepBarHeight: CGFloat = 3
    private static let stepBarFillRadius: CGFloat = 2
    private static let copyButtonHeight: CGFloat = 30
    private static let copyButtonMinWidth: CGFloat = 62
    private static let stepNumberDiameter: CGFloat = 22
    private static let sectionBadgeSize: CGFloat = 24
    private static let footerButtonHeight: CGFloat = 50
    private static let regularGhostWidth: CGFloat = 108
    private static let compactGhostWidth: CGFloat = 84

    /// 下拉关闭阈值（DD-01）：与图片预览同口径 90pt（`ImagePreviewView.swift:107`）。
    private static let dismissThreshold: CGFloat = 90
    /// 复制反馈停留时长（DD-06/DD-16：2 秒复原）。
    private static let copyResetNanoseconds: UInt64 = 2_000_000_000
    /// 步骤内容滚动态的测量坐标空间（与 `.coordinateSpace` 成对出现）。
    private static let scrollCoordinateSpace = "setup-guide-scroll"

    // MARK: - 状态

    @Environment(\.dismiss) private var dismiss

    /// 当前步骤：打开即第 1 步；`next` / `back` / 点进度条都只改这里。
    @State private var step: SetupGuideStep = .install
    /// 复制按钮的三态（DD-16）：待复制 / 已复制 / 复制失败。
    @State private var copyState: CopyState = .idle
    /// 复制反馈的计时标记：每次点复制 +1，`.task(id:)` 据此重排 2 秒复位。
    @State private var copyResetToken = 0
    /// 下拉跟手位移（松手未过阈值即回弹）。
    /// 当前步骤内容是否已滚到顶部：只有顶部才跟手下拉（避免与内容滚动抢手势）。
    /// 只存 Bool 而不是滚动偏移——位移变化不该逐帧重算整个弹层（滚动掉帧）。
    @State private var isContentAtTop = true

    private enum CopyState {
        case idle
        case copied
        case failed
    }

    // MARK: - Body

    var body: some View {
        ZStack(alignment: .top) {
            Theme.Palette.background.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                stepBar
                stepContent
                footer
            }
            // 下拉关闭由系统 sheet 负责（自研手势会被 ScrollView 吞掉，实测不触发）。
        }
        // 与 `RootView` 的固定深色一致：`.fullScreenCover` 是独立呈现层，不继承根视图的
        // `preferredColorScheme`，状态栏文字色需要在这里再声明一次。
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(Identifier.sheet)
        .task(id: copyResetToken) { await resetCopyFeedbackLater() }
    }

    // MARK: - 头部（× / 标题 / 副标题）

    private var header: some View {
        ZStack {
            VStack(spacing: Theme.Spacing.xxs) {
                Text(L10n.t(SetupGuideContent.headerTitleKey))
                    .font(Theme.Typography.title)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier(Identifier.title)
                Text(L10n.t(SetupGuideContent.headerSubtitleKey))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            // 左右各让出一个关闭按钮 + 间距，标题不会压到 × 上。
            .padding(.horizontal, Self.closeButtonDiameter + Theme.Spacing.l)
            .frame(maxWidth: .infinity)

            HStack {
                closeButton
                Spacer(minLength: 0)
            }
        }
        .frame(height: Self.headerHeight)
        .padding(.horizontal, Theme.Spacing.pageInset)
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: Self.closeButtonDiameter, height: Self.closeButtonDiameter)
                .background(Circle().fill(Theme.Palette.surface))
                .overlay(Circle().strokeBorder(Theme.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        // key 已在 String Catalog（设置页同一句「关闭」/ Close）。
        .accessibilityLabel(L10n.t("关闭"))
        .accessibilityIdentifier(Identifier.close)
    }

    // MARK: - 下拉关闭（AC-14）

    // MARK: - 进度条（3 段）

    private var stepBar: some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(SetupGuideStep.allCases) { item in
                Button {
                    jumpBack(to: item)
                } label: {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        RoundedRectangle(cornerRadius: Self.stepBarFillRadius, style: .continuous)
                            .fill(barColor(for: item))
                            .frame(height: Self.stepBarHeight)
                            // 稿 `.step-item.now .bar` 的外发光；其它段无阴影。
                            .shadow(
                                color: item == step ? Theme.Palette.accent.opacity(0.5) : .clear,
                                radius: 6
                            )
                        Text(stepTitle(for: item))
                            .font(Theme.Typography.label)
                            .fontWeight(item == step ? .semibold : .medium)
                            .foregroundStyle(barLabelColor(for: item))
                            // 英文「Relay (optional)」在三等分里可能放不下：稿用 nowrap，
                            // 实现改成单行 + 轻微缩放，避免撑出列宽（DD-17）。
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(Identifier.stepBar(item.rawValue - 1))
                .accessibilityLabel(stepTitle(for: item))
                // TC-07/TC-08 的「选中索引」读的就是这个选中语义。
                .accessibilityAddTraits(item == step ? .isSelected : [])
            }
        }
        .padding(.horizontal, Theme.Spacing.pageInset)
        .padding(.top, Theme.Spacing.xs)
    }

    private func barColor(for item: SetupGuideStep) -> Color {
        if item == step { return Theme.Palette.accent }
        if item.rawValue < step.rawValue { return Theme.Palette.accent.opacity(0.55) }
        return Theme.Palette.borderStrong
    }

    private func barLabelColor(for item: SetupGuideStep) -> Color {
        if item == step { return Theme.Palette.accent }
        if item.rawValue < step.rawValue { return Theme.Palette.textSecondary }
        return Theme.Palette.textTertiary
    }

    /// 进度条标签：英文取 String Catalog 的 en 值（Install / Connect /
    /// Relay (optional)），中文取源语言；两种语言都经 `L10n` 从同一词表取值
    /// （AC-14），这里不再硬编码英文旁路。
    private func stepTitle(for item: SetupGuideStep) -> String {
        L10n.t(SetupGuideContent.stepTitles[item.rawValue - 1])
    }

    /// 进度条交互（DD-07/AC-15）：只允许点回已完成步骤，点未完成段无动作。
    private func jumpBack(to target: SetupGuideStep) {
        guard target.rawValue < step.rawValue else { return }
        step = target
    }

    // MARK: - 内容（每步独立 ScrollView）

    private var content: SetupGuideStepContent {
        SetupGuideContent.content(for: step)
    }

    private var stepContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                scrollTopAnchor

                Text(L10n.t(content.kicker))
                    .font(Theme.Typography.label)
                    .fontWeight(.bold)
                    .tracking(1.1)
                    .foregroundStyle(Theme.Palette.accent)
                    .padding(.top, Theme.Spacing.m)

                Text(L10n.t(content.title))
                    .font(Theme.Typography.title)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    // 标题与正文不设 lineLimit：英文标题会自然折到第二行（DD-17）。
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.Spacing.xs)

                Text(L10n.t(content.lead))
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineSpacing(Theme.Spacing.xxs)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.Spacing.xs)

                ForEach(Array(content.blocks.enumerated()), id: \.offset) { index, block in
                    blockRow(block, index: index, blocks: content.blocks)
                        .padding(.top, topSpacing(for: block))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.pageInset)
            .padding(.bottom, Theme.Spacing.xl)
        }
        // DD-08：每步一个独立 ScrollView 实例，切步即重建、滚动位置回到顶部。
        .id(step)
        .coordinateSpace(.named(Self.scrollCoordinateSpace))
    }

    /// 内容顶部的零高锚点：读它在滚动视口里的位置，判断「是否已滚到顶部」。
    private var scrollTopAnchor: some View {
        Color.clear
            .frame(height: 0)
            .accessibilityHidden(true)
            .onGeometryChange(for: Bool.self) { proxy in
                // 内容顶部相对滚动视口的 minY >= 0（含顶部回弹）即视为已滚到顶部。
                // 只在「进入/离开顶部」时触发一次 action，滚动过程中不产生状态更新。
                proxy.frame(in: .named(Self.scrollCoordinateSpace)).minY >= -0.5
            } action: { atTop in
                isContentAtTop = atTop
            }
    }

    // MARK: - 块渲染

    @ViewBuilder
    private func blockRow(_ block: SetupGuideBlock, index: Int, blocks: [SetupGuideBlock]) -> some View {
        switch block {
        case .steps(let keys):
            numberedRows(keys)
        case .repoAddress(let address):
            repositoryCard(address)
        case .screenshot(let asset, let caption):
            screenshotBlock(asset: asset, caption: caption)
        case .note(let key):
            noteBlock(key)
        case .section(let title, let keys):
            sectionBlock(title: title, steps: keys, ordinal: sectionOrdinal(at: index, in: blocks))
        }
    }

    /// 块间距按稿：截图下方的语言注记紧跟截图（`.shot-note` 8pt），其余块 14–18pt 统一取 m。
    private func topSpacing(for block: SetupGuideBlock) -> CGFloat {
        if case .note(let key) = block, key == SetupGuideContent.screenshotLanguageNoteKey {
            return Theme.Spacing.xs
        }
        return Theme.Spacing.m
    }

    /// 小节序号：稿里第 2 步的两个方式分别是 A / B（`.sect-head .idx`）；
    /// 内容模型没有序号字段，按块的出现顺序推导。
    private func sectionOrdinal(at index: Int, in blocks: [SetupGuideBlock]) -> Int {
        var ordinal = 0
        for prior in blocks.prefix(index) {
            if case .section = prior { ordinal += 1 }
        }
        return ordinal
    }

    /// A/B/C…（本方案最多两个小节；越界给数字兜底，不崩溃）。
    private func sectionBadge(_ ordinal: Int) -> String {
        let letters = ["A", "B", "C", "D"]
        guard letters.indices.contains(ordinal) else { return "\(ordinal + 1)" }
        return letters[ordinal]
    }

    /// 编号操作行（`.steps` / `.step`）：左侧 22pt 圆号，右侧正文。
    private func numberedRows(_ keys: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                HStack(alignment: .top, spacing: Theme.Spacing.s) {
                    Text("\(index + 1)")
                        .font(Theme.Typography.label)
                        .fontWeight(.bold)
                        .foregroundStyle(Theme.Palette.accent)
                        .frame(width: Self.stepNumberDiameter, height: Self.stepNumberDiameter)
                        .background(Circle().fill(Theme.Palette.accentSoft))
                        .overlay(Circle().strokeBorder(Theme.Palette.accentBorder, lineWidth: 1))
                        .accessibilityHidden(true)
                    Text(L10n.t(key))
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// A/B 小节（`.sect-head` + 自己的编号行）。
    private func sectionBlock(title: String, steps: [String], ordinal: Int) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(sectionBadge(ordinal))
                    .font(Theme.Typography.label)
                    .fontWeight(.bold)
                    .foregroundStyle(Theme.Palette.accent)
                    .frame(width: Self.sectionBadgeSize, height: Self.sectionBadgeSize)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                            .fill(Theme.Palette.accentSoft)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                            .strokeBorder(Theme.Palette.accentBorder, lineWidth: 1)
                    )
                    .accessibilityHidden(true)
                Text(L10n.t(title))
                    .font(Theme.Typography.workspaceName)
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
            numberedRows(steps)
        }
    }

    /// 仓库地址卡（`.repo-card`）：展示串在 `/` 后插零宽空格，复制用原串（DD-15）。
    private func repositoryCard(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(L10n.t(SetupGuideContent.repositoryAddressLabelKey))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
            HStack(alignment: .center, spacing: Theme.Spacing.xs) {
                Text(Self.displayedAddress(address))
                    .font(Theme.Typography.mono)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    // 文字优先占宽：复制按钮保持自身宽度，地址只按 `/` 后断行。
                    .layoutPriority(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // 无障碍标签用不含 U+200B 的原串：VoiceOver 不念零宽字符，
                    // 按地址精确匹配读到的也是真值（展示串只差 U+200B，DD-15）。
                    .accessibilityLabel(address)
                copyButton
            }
        }
        .padding(Theme.Spacing.s)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .fill(Theme.Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Theme.Palette.borderStrong, lineWidth: 1)
        )
    }

    /// 展示串：每个 `/` 后插 U+200B，让断行只落在 `/` 之后（DD-15；AC-04 禁止「-m」残行）。
    /// 复制与判等仍用 `SetupGuideContent.repositoryAddress` 原串，两者只差 U+200B。
    private static func displayedAddress(_ address: String) -> String {
        address.replacingOccurrences(of: "/", with: "/\u{200B}")
    }

    // MARK: - 复制按钮

    private var copyButtonTitle: String {
        switch copyState {
        case .idle: return L10n.t(SetupGuideContent.copyButtonKey)
        case .copied: return L10n.t(SetupGuideContent.copiedKey)
        case .failed: return L10n.t(SetupGuideContent.copyFailedKey)
        }
    }

    private var copyButtonSymbol: String {
        switch copyState {
        case .idle: return "doc.on.doc"
        case .copied: return "checkmark"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var copyButtonTint: Color {
        switch copyState {
        case .idle: return Theme.Palette.accent
        // 稿 `.copy.done` 的成功绿；Theme 里唯一的成功绿是 stepSuccess（单一 accent 基线的既定例外）。
        case .copied: return Theme.Palette.stepSuccess
        case .failed: return Theme.Palette.danger
        }
    }

    private var copyButtonFill: Color {
        switch copyState {
        case .idle: return Theme.Palette.accentSoft
        case .copied: return Theme.Palette.stepSuccess.opacity(0.16)
        case .failed: return Theme.Palette.dangerMuted
        }
    }

    private var copyButtonBorder: Color {
        switch copyState {
        case .idle: return Theme.Palette.accentBorder
        case .copied: return Theme.Palette.stepSuccess.opacity(0.4)
        case .failed: return Theme.Palette.dangerBorder
        }
    }

    private var copyButton: some View {
        Button(action: copyRepositoryAddress) {
            HStack(spacing: Theme.Spacing.xxs) {
                Image(systemName: copyButtonSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(copyButtonTitle)
                    .font(Theme.Typography.label)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .foregroundStyle(copyButtonTint)
            .padding(.horizontal, Theme.Spacing.s)
            .frame(minWidth: Self.copyButtonMinWidth, minHeight: Self.copyButtonHeight)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .fill(copyButtonFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .strokeBorder(copyButtonBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(Identifier.copy)
        .accessibilityLabel(copyButtonTitle)
    }

    /// 复制（DD-06/DD-16）：写系统剪贴板 → 读回比对 → 一致「已复制」+ 成功触感，
    /// 不一致「复制失败」+ 失败触感，2 秒后复原。写入的是不含 U+200B 的原串。
    private func copyRepositoryAddress() {
        let address = SetupGuideContent.repositoryAddress
        UIPasteboard.general.string = address
        let matched = UIPasteboard.general.string == address
        copyState = matched ? .copied : .failed
        UINotificationFeedbackGenerator().notificationOccurred(matched ? .success : .error)
        copyResetToken += 1
    }

    /// 复制反馈 2 秒后复原：`.task(id:)` 换 id 会取消上一轮，连点不会互相干扰。
    private func resetCopyFeedbackLater() async {
        guard copyState != .idle else { return }
        try? await Task.sleep(nanoseconds: Self.copyResetNanoseconds)
        guard !Task.isCancelled else { return }
        copyState = .idle
    }

    // MARK: - 截图与注记

    private func screenshotBlock(asset: String, caption: String) -> some View {
        VStack(spacing: Theme.Spacing.xs) {
            Image(Self.localizedScreenshotAsset(asset))
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                        .strokeBorder(Theme.Palette.border, lineWidth: 1)
                )
                // 契约：按块出现顺序全局编号（setup-guide-asset-0…4）。
                .accessibilityIdentifier(Identifier.asset(Self.screenshotIndex(of: asset)))
                .accessibilityLabel(L10n.t(caption))
            // 图注已作为图片的无障碍标签，视觉上再显示一次，避免 VoiceOver 重复朗读。
            Text(L10n.t(caption))
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        }
    }

    /// 截图资源按 App 语言选择（DD-09）：中文沿用现有资源名，英文用 `En`
    /// 后缀。英文资源尚未随包发布时回退中文资源，保证指引不留白、不崩溃。
    private static func localizedScreenshotAsset(_ asset: String) -> String {
        guard L10n.effectiveLanguage == .english else { return asset }
        let englishAsset = asset + "En"
        return UIImage(named: englishAsset) == nil ? asset : englishAsset
    }

    private static func screenshotIndex(of asset: String) -> Int {
        screenshotIndices[asset] ?? 0
    }

    /// asset → 全局出现序号（5 张按 1/3/1 分布在三步里，AC-10）。
    private static let screenshotIndices: [String: Int] = {
        var indices: [String: Int] = [:]
        var next = 0
        for stepContent in SetupGuideContent.steps {
            for block in stepContent.blocks {
                guard case .screenshot(let asset, _) = block else { continue }
                indices[asset] = next
                next += 1
            }
        }
        return indices
    }()

    @ViewBuilder
    private func noteBlock(_ key: String) -> some View {
        // 稿里 `.note` 有两种画法：截图位下方的语言注记是居中小字（`.shot-note`），
        // 其余（配对收尾、中转安全）是琥珀色提示卡（`.hint-note`）。内容模型里能区分
        // 这两者的只有 `screenshotLanguageNoteKey`，故按该 key 选样式。
        if key == SetupGuideContent.screenshotLanguageNoteKey {
            Text(L10n.t(key))
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .top, spacing: Theme.Spacing.xs) {
                Image(systemName: "info.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Palette.warning)
                    .accessibilityHidden(true)
                Text(L10n.t(key))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(Theme.Spacing.s)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(Theme.Palette.warningMuted)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.warningBorder, lineWidth: 1)
            )
        }
    }

    // MARK: - 页脚（固定）

    private var footer: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if step != .install {
                ghostButton(
                    L10n.t(SetupGuideContent.backKey),
                    leadingSymbol: "chevron.left",
                    width: step == .connect ? Self.regularGhostWidth : Self.compactGhostWidth
                ) {
                    goBack()
                }
                .accessibilityIdentifier(Identifier.back)
            }

            if step == .relay {
                ghostButton(L10n.t(SetupGuideContent.laterKey)) {
                    dismiss()
                }
                .accessibilityIdentifier(Identifier.later)

                ctaButton(L10n.t(SetupGuideContent.doOnMacKey)) {
                    dismiss()
                }
                .accessibilityIdentifier(Identifier.mac)
            } else {
                ctaButton(
                    L10n.t(SetupGuideContent.nextKey),
                    trailingSymbol: "chevron.right"
                ) {
                    goNext()
                }
                .accessibilityIdentifier(Identifier.next)
            }
        }
        .padding(.horizontal, Theme.Spacing.pageInset)
        .padding(.top, Theme.Spacing.s)
        .padding(.bottom, Theme.Spacing.xl)
    }

    /// 页脚前进：第 1→2、2→3；第 3 步没有「下一步」（数据与状态 §4）。
    private func goNext() {
        guard let next = SetupGuideStep(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    /// 页脚后退：第 2→1、3→2。
    private func goBack() {
        guard let previous = SetupGuideStep(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    /// 页脚次按钮（稿 `.btn-ghost`）：50pt 高、borderStrong 描边、textSecondary 文字。
    /// 宽度自适应（第 3 步的「稍后再配」与主按钮按稿 1 : 1.15 近似等分），文案允许两行（DD-17）。
    private func ghostButton(
        _ title: String,
        leadingSymbol: String? = nil,
        width: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.xxs) {
                if let leadingSymbol {
                    Image(systemName: leadingSymbol)
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(Theme.Typography.button)
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, Theme.Spacing.xs)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .frame(width: width, height: Self.footerButtonHeight)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(Theme.Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .strokeBorder(Theme.Palette.borderStrong, lineWidth: 1)
            )
        }
        .buttonStyle(GuideFooterPressStyle())
    }

    /// 页脚主按钮（稿 `.btn-cta`）：accent 填充 + accentInk 文字。
    private func ctaButton(
        _ title: String,
        trailingSymbol: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.xxs) {
                Text(title)
                    .font(Theme.Typography.button)
                    .lineLimit(2)
                    .minimumScaleFactor(0.9)
                    .multilineTextAlignment(.center)
                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(Theme.Palette.accentInk)
            .padding(.horizontal, Theme.Spacing.xs)
            .frame(maxWidth: .infinity)
            .frame(height: Self.footerButtonHeight)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                    .fill(Theme.Palette.accent)
            )
        }
        .buttonStyle(GuideFooterPressStyle())
    }

    // MARK: - 下拉关闭

    /// 下拉关闭（DD-01/AC-14）：只在步骤内容已滚到顶部时跟手；
    /// 松手 >90pt 关闭，不足回弹；竖直位移需大于横向，避免横滑误触。

    // MARK: - 测试标识

    /// 测试标识（任务卡与测试方案逐字约定，不得改名）。
    private enum Identifier {
        static let sheet = "setup-guide-sheet"
        static let title = "setup-guide-title"
        static let close = "setup-guide-close"
        static let copy = "setup-guide-copy"
        static let next = "setup-guide-next"
        static let back = "setup-guide-back"
        static let later = "setup-guide-later"
        static let mac = "setup-guide-mac"

        static func stepBar(_ index: Int) -> String {
            "setup-guide-step-bar-\(index)"
        }

        static func asset(_ index: Int) -> String {
            "setup-guide-asset-\(index)"
        }
    }
}

/// 页脚按钮按压缩放（稿 `.btn-cta:active` / `.btn-ghost:active` 的 `scale(.985)`）。
private struct GuideFooterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(Theme.Motion.quick, value: configuration.isPressed)
    }
}
