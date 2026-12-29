import SwiftUI

/// List title-row search entry (spec §1).
/// 30×30pt visual circle inside a 44×44pt hit target; only built when the current Mac's
/// capacity probe says `session/searchStream` exists (no disabled state / placeholder).
struct WorkspaceSearchEntryButton: View {
    @ObservedObject var model: SessionSearchModel
    @EnvironmentObject private var app: AppModel

    var body: some View {
        if model.supportsSessionSearch {
            Button {
                app.openSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(Theme.Palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.Palette.border, lineWidth: 1))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("搜索会话"))
            .accessibilityIdentifier("workspace-search")
            // Keep the header row height unchanged: the 44pt hit target overhangs the
            // 30pt visual / layout box symmetrically above and below (7pt each side).
            .padding(.vertical, -7)
        }
    }
}

/// Search page (design/spec.md v1 + AMEND A-01/A-02/A-03).
/// Pure SwiftUI, Theme tokens only; the model is owned by AppModel so pushing a session
/// detail keeps the same in-flight search alive.
struct SessionSearchView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: SessionSearchModel
    @Environment(\.locale) private var locale
    @FocusState private var inputFocused: Bool
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollState = SessionSearchScrollState()
    @State private var didAutoFocus = false

    /// Content coordinate space for measuring stable (content-relative) card frames.
    private static let contentSpace = "session-search-content"
    private static let instantTransaction: Transaction = {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        return transaction
    }()

    var body: some View {
        let _ = locale
        VStack(spacing: 0) {
            header
            searchField
            contentScroll
        }
        .background(Theme.Palette.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .background(SystemEdgePopBridge())
        .onAppear {
            // A view rebuilt on pop may miss the path change notification; the anchor
            // serial makes restoration run exactly once per open/return.
            restoreOnReturnIfNeeded()
            handleAppear()
        }
        .onChange(of: app.sessionNavPath()) { oldPath, newPath in
            // Returning from a session detail pushed on top of search: restore the saved
            // anchor (or top when it is missing / its result no longer exists).
            if newPath == [.search], oldPath.count > 1 {
                restoreOnReturnIfNeeded()
            }
        }
        .onChange(of: model.query) { _, _ in
            // A new keyword (or clear) invalidates the saved result position.
            scrollState.pendingAnchor = nil
            scrollState.cardFrames.removeAll()
            scrollToTopInstantly()
        }
    }

    // MARK: Header / search field

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                app.closeSearch()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(Theme.Palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.Palette.border, lineWidth: 1))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Visual/layout 32pt circle, 44pt hit target (6pt transparent overhang each side).
            .padding(.vertical, -6)
            .accessibilityLabel(L10n.t("返回"))
            .accessibilityIdentifier("search-back")

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.t("搜索会话"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("search-title")
                Text(L10n.t("仅搜索未归档的会话"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)

            TextField(
                "",
                text: Binding(
                    get: { model.rawInput },
                    set: { model.updateInput($0) }
                ),
                prompt: Text(L10n.t("搜索标题、消息与工具…"))
                    .foregroundColor(Theme.Palette.textTertiary)
            )
            .font(.system(size: 15))
            .foregroundStyle(Theme.Palette.textPrimary)
            .tint(Theme.Palette.accent)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .submitLabel(.search)
            .focused($inputFocused)
            .onSubmit { model.submit() }
            .accessibilityLabel(L10n.t("搜索会话"))
            .accessibilityIdentifier("search-input")

            if !model.rawInput.isEmpty {
                Button {
                    model.clearInput()
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("清空搜索内容"))
                .accessibilityIdentifier("search-clear")
            }
        }
        .padding(.leading, 14)
        .frame(height: 44)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(inputFocused ? Theme.Palette.accentBorder : Theme.Palette.border, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: Content (the only scroll area)

    private var contentScroll: some View {
        ScrollView {
            contentBody
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.horizontal, 20)
                .padding(.bottom, 48)
                .coordinateSpace(.named(Self.contentSpace))
        }
        .scrollPosition($scrollPosition)
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y
        } action: { _, newValue in
            scrollState.contentOffsetY = newValue
            attemptPendingAnchorRestore()
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.contentSize.height - geometry.containerSize.height)
        } action: { _, newValue in
            scrollState.maxOffsetY = newValue
        }
        .accessibilityIdentifier("search-results-scroll")
    }

    @ViewBuilder
    private var contentBody: some View {
        switch model.primaryState {
        case .initial:
            centeredState(
                icon: AnyView(
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 44, weight: .regular))
                        .foregroundStyle(Theme.Palette.textTertiary)
                ),
                title: L10n.t("搜索未归档的会话"),
                message: L10n.t("可按标题、提问、回复、思考、工具调用和工具结果查找。搜索不会启动会话。"),
                buttonTitle: nil,
                action: {}
            )
        case .loading:
            loadingState
        case .unavailable:
            centeredState(
                icon: AnyView(searchOffIcon(size: 40)),
                title: L10n.t("这台 Mac 未启用会话搜索"),
                message: L10n.t("在 Mac 上启用会话搜索后，再回来试一次。"),
                buttonTitle: L10n.t("重新搜索"),
                action: { model.retry() }
            )
        case .incompleteEmpty:
            centeredState(
                icon: AnyView(
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 40, weight: .regular))
                        .foregroundStyle(Theme.Palette.warning)
                ),
                title: L10n.t("暂时没有找到匹配的会话"),
                message: L10n.t("历史尚未全部整理，结果可能不完整。稍后可以重新搜索。"),
                buttonTitle: L10n.t("重新搜索"),
                action: { model.retry() }
            )
        case .empty:
            centeredState(
                icon: AnyView(
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 40, weight: .regular))
                        .foregroundStyle(Theme.Palette.textTertiary)
                ),
                title: L10n.t("没有找到匹配的会话"),
                message: L10n.t("试试更短的关键词，或换一种说法。"),
                buttonTitle: nil,
                action: {}
            )
        case .errorEmpty:
            centeredState(
                icon: AnyView(
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36, weight: .regular))
                        .foregroundStyle(Theme.Palette.danger)
                ),
                title: L10n.t("搜索失败"),
                message: L10n.t("连接已断开，或暂时无法连接到这台 Mac。请检查连接后重试。"),
                buttonTitle: L10n.t("重试"),
                action: { model.retry() }
            )
        case .results, .errorResults, .retryingResults:
            resultsList
        }
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(Theme.Palette.accent)
            Text(L10n.t("正在搜索…"))
                .font(.system(size: 13))
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 118)
    }

    private func searchOffIcon(size: CGFloat) -> some View {
        ZStack {
            Image(systemName: "magnifyingglass")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
            Rectangle()
                .fill(Theme.Palette.textTertiary)
                .frame(width: size * 0.72, height: 1.6)
                .rotationEffect(.degrees(45))
        }
    }

    private func centeredState(
        icon: AnyView,
        title: String,
        message: String,
        buttonTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            icon
                .frame(width: 48, height: 48)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 12)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Theme.Palette.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .frame(maxWidth: 300)
                .padding(.top, 6)
            if let buttonTitle {
                Button(action: action) {
                    Text(buttonTitle)
                }
                .buttonStyle(SearchOutlineButtonStyle())
                .padding(.top, 18)
            }
        }
        .padding(.top, 86)
        .frame(maxWidth: .infinity)
    }

    // MARK: Results list

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.showsRetryingBanner {
                SearchBanner(kind: .retrying, text: L10n.t("正在重试…"))
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            } else if model.showsErrorResultsBanner {
                SearchBanner(
                    kind: .danger,
                    text: L10n.t("搜索中断，以下为已收到的结果"),
                    actionTitle: L10n.t("重试"),
                    action: { model.retry() }
                )
                .padding(.top, 4)
                .padding(.bottom, 4)
            }
            if model.showsIncompleteBanner {
                SearchBanner(kind: .warning, text: L10n.t("历史尚未全部整理，结果可能不完整"))
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            }

            Text(L10n.t("按相关度排序"))
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 2)
                .padding(.top, 8)
                .padding(.bottom, 10)

            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(model.results) { result in
                    SearchResultCard(result: result) {
                        openResult(result)
                    }
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.contentSpace))
                    } action: { rect in
                        scrollState.cardFrames[result.sessionId] = rect
                        if scrollState.pendingAnchor?.resultId == result.sessionId {
                            attemptPendingAnchorRestore()
                        }
                    }
                }
            }
            .padding(.top, 12)

            if model.showsStreamingFooter {
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                        .tint(Theme.Palette.textTertiary)
                    Text(L10n.t("正在继续搜索…"))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
                .padding(.bottom, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("search-streaming-footer")
            }

            if model.showsHasMoreNote {
                Text(L10n.t("仅显示最相关的结果。输入更精确的关键词，可缩小范围。"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .background(
                        Theme.Palette.surfaceRaised,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.Palette.border, lineWidth: 1)
                    )
                    .padding(.top, 14)
                    .accessibilityIdentifier("search-hasmore-note")
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Appear / scroll anchor

    private func handleAppear() {
        guard !didAutoFocus else { return }
        didAutoFocus = true
        guard model.query.isEmpty, model.rawInput.isEmpty else { return }
        // Entering the page: focus the field after the push transition starts so the
        // system keyboard comes up (design/spec §2).
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            inputFocused = true
        }
    }

    /// Consumes the model's saved anchor when the search page is back on top. Runs once
    /// per recorded anchor (serial), so both onChange and onAppear can call it safely.
    /// A missing anchor, or one whose result no longer exists (retry replaced the list),
    /// restores to the top instead.
    private func restoreOnReturnIfNeeded() {
        let serial = model.resultScrollAnchorSerial
        guard scrollState.handledAnchorSerial != serial else { return }
        scrollState.handledAnchorSerial = serial
        guard scrollState.pendingAnchor == nil else { return }
        if let anchor = model.takeRestorableScrollAnchor() {
            scrollState.pendingAnchor = anchor
            attemptPendingAnchorRestore()
        } else {
            scrollToTopInstantly()
        }
    }

    private func attemptPendingAnchorRestore() {
        guard let anchor = scrollState.pendingAnchor else { return }
        guard model.results.contains(where: { $0.sessionId == anchor.resultId }) else {
            scrollState.pendingAnchor = nil
            scrollToTopInstantly()
            return
        }
        guard let rect = scrollState.cardFrames[anchor.resultId] else { return }
        scrollState.pendingAnchor = nil
        let raw = rect.minY - CGFloat(anchor.offset)
        let target = min(max(0, raw), max(0, scrollState.maxOffsetY))
        withTransaction(Self.instantTransaction) {
            scrollPosition.scrollTo(y: target)
        }
    }

    private func scrollToTopInstantly() {
        withTransaction(Self.instantTransaction) {
            scrollPosition.scrollTo(edge: .top)
        }
    }

    private func openResult(_ result: SearchResult) {
        let anchor = topVisibleAnchor(fallbackId: result.sessionId)
        model.recordResultScrollAnchor(resultId: anchor.id, offset: Double(anchor.offset))
        app.openSearchResult(sessionId: result.sessionId)
    }

    /// Top visible result card = first card in arrival order still intersecting the viewport top.
    private func topVisibleAnchor(fallbackId: String) -> (id: String, offset: CGFloat) {
        let offsetY = scrollState.contentOffsetY
        for result in model.results {
            guard let rect = scrollState.cardFrames[result.sessionId] else { continue }
            if rect.maxY > offsetY + 0.5 {
                return (result.sessionId, rect.minY - offsetY)
            }
        }
        if let rect = scrollState.cardFrames[fallbackId] {
            return (fallbackId, rect.minY - offsetY)
        }
        return (model.results.first?.sessionId ?? fallbackId, 0)
    }
}

/// Per-view scroll bookkeeping (reference type on purpose: geometry callbacks on every
/// scroll tick must not invalidate the SwiftUI body).
final class SessionSearchScrollState {
    var contentOffsetY: CGFloat = 0
    var maxOffsetY: CGFloat = 0
    var cardFrames: [String: CGRect] = [:]
    var pendingAnchor: SessionSearchModel.SearchScrollAnchor?
    /// Last anchor serial whose on-return restore already ran.
    var handledAnchorSerial: UInt64 = 0
}

// MARK: - Banner

struct SearchBanner: View {
    enum Kind {
        case warning
        case danger
        case retrying
    }

    let kind: Kind
    let text: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            icon
                .frame(width: 16, height: 16)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13))
                .lineSpacing(4)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.Palette.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Text stays visually inline; the 44×44 hit target overhangs without
                // growing the banner height / width (spec §5 / AMEND A-01).
                .padding(.vertical, -13)
                .padding(.trailing, -8)
                .accessibilityIdentifier("search-banner-retry")
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(backgroundColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var icon: some View {
        switch kind {
        case .warning:
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Theme.Palette.warning)
        case .danger:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Theme.Palette.danger)
        case .retrying:
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.mini)
                .tint(Theme.Palette.accent)
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .warning, .retrying: return Theme.Palette.warningMuted
        case .danger: return Theme.Palette.dangerMuted
        }
    }

    private var borderColor: Color {
        switch kind {
        case .warning, .retrying: return Theme.Palette.warningBorder
        case .danger: return Theme.Palette.dangerBorder
        }
    }
}

// MARK: - Result card

struct SearchResultCard: View {
    let result: SearchResult
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            Group {
                if result.isTitleHit {
                    titleHitRow
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        titleRow
                        detailRow
                    }
                }
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SearchResultCardButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("search-result-\(result.sessionId)")
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(result.cardTitle ?? L10n.t("未命名会话"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            chevron
        }
    }

    private var detailRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Chip(text: L10n.t(result.field.copyKey))
                .padding(.top, 1)
            highlightedText(
                result.snippet,
                spans: result.highlights,
                font: .system(size: 14),
                baseColor: Theme.Palette.textSecondary
            )
            .lineSpacing(4)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var titleHitRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Chip(text: L10n.t(result.field.copyKey))
            highlightedText(
                displayTitleText,
                spans: result.titleHitText.isEmpty ? [] : result.highlights,
                font: .system(size: 15, weight: .semibold),
                baseColor: Theme.Palette.textPrimary
            )
            .lineSpacing(3)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            chevron
        }
    }

    private var displayTitleText: String {
        result.titleHitText.isEmpty ? L10n.t("未命名会话") : result.titleHitText
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.Palette.textTertiary)
    }

    private func highlightedText(
        _ text: String,
        spans: [SearchHighlightSpan],
        font: Font,
        baseColor: Color
    ) -> Text {
        let segments = SearchHighlighting.segments(in: text, spans: spans)
        var attributed = AttributedString()
        for segment in segments {
            var piece = AttributedString(segment.text)
            piece.font = font
            if segment.highlighted {
                piece.foregroundColor = Theme.Palette.accent
                piece.backgroundColor = Theme.Palette.accentSoft
            } else {
                piece.foregroundColor = baseColor
            }
            attributed.append(piece)
        }
        return Text(attributed)
    }

    /// VoiceOver order: session title → hit type → full excerpt (highlight runs never add
    /// characters). Title hits have no separate excerpt, so the snippet-title is followed
    /// by its "Title" chip label.
    private var accessibilityText: String {
        let fieldLabel = L10n.t(result.field.copyKey)
        if result.isTitleHit {
            return "\(displayTitleText), \(fieldLabel)"
        }
        let title = result.cardTitle ?? L10n.t("未命名会话")
        return "\(title), \(fieldLabel), \(result.snippet)"
    }
}

// MARK: - Styles

struct SearchResultCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Theme.Palette.surfaceRaised : Theme.Palette.surface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.Palette.border, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .animation(Theme.Motion.quick, value: configuration.isPressed)
    }
}

struct SearchOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .background(
                configuration.isPressed ? Theme.Palette.surfaceRaised : Theme.Palette.surface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.Palette.borderStrong, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .animation(Theme.Motion.quick, value: configuration.isPressed)
    }
}
