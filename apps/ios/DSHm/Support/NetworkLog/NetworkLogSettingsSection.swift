import SwiftUI

/// Settings page row for the always-on network log (design v1 state machine, AC-09 / AC-10 row spec).
///
/// 本组件只渲染「数据与诊断」卡片里的**一行**（卡片、分隔线与脚注由 `SettingsView` 统一排版，
/// 行规范见 `SettingsRow`）：标签「导出网络日志」，右侧「最近 72 小时」+ chevron。
/// 状态机与 v1 设计一致：
/// - idle: 行可点，值「最近 72 小时」，右侧 chevron
/// - empty: 行灰掉，值「暂无网络日志记录」，无 chevron，点击无效
/// - generating: 行内 spinner + 值「正在生成…」，重复点击忽略
/// - sharing: 归档生成完毕 → 系统分享面板；取消 / 完成后丢弃文件回到 idle
/// - error: 值「生成失败，请重试。」（红色），行可再点
///
/// 只有这一行与 `NetworkLog` 交互；`settings-netlog-export` 标识保持在行上（既有用例锚点）。
struct NetworkLogSettingsSection: View {
    private enum ExportState: Equatable {
        case idle
        case empty
        case generating
        case sharing
        case error
    }

    @State private var state: ExportState = .idle
    @State private var shareURL: URL?
    @State private var isSharing = false

    var body: some View {
        SettingsRow(
            label: "导出网络日志",
            value: valueText,
            muted: state == .empty,
            danger: state == .error,
            chevron: state == .idle || state == .error,
            busy: state == .generating,
            onTap: startExport
        )
        .disabled(state == .empty || state == .generating)
        .opacity(state == .empty ? 0.45 : 1)
        .accessibilityIdentifier("settings-netlog-export")
        .task { await refreshAvailability() }
        .sheet(isPresented: $isSharing, onDismiss: finishSharing) {
            if let shareURL {
                ActivityView(items: [shareURL]) {
                    // Shared or cancelled: dismiss the wrapper, cleanup follows in
                    // `onDismiss`. Hop to main explicitly so the state change is
                    // never applied from a background callback.
                    DispatchQueue.main.async { isSharing = false }
                }
                .ignoresSafeArea()
            }
        }
    }

    /// 行值：随导出状态机的状态切换（文案与 v1 设计一致）。
    private var valueText: String {
        switch state {
        case .empty:
            return L10n.t("暂无网络日志记录")
        case .generating:
            return L10n.t("正在生成…")
        case .error:
            return L10n.t("生成失败，请重试。")
        case .idle, .sharing:
            return L10n.t("最近 72 小时")
        }
    }

    // MARK: - Actions

    private func startExport() {
        guard state == .idle || state == .error else { return }
        state = .generating
        Task {
            do {
                let url = try await NetworkLog.exportZip()
                await MainActor.run {
                    shareURL = url
                    state = .sharing
                    isSharing = true
                }
            } catch {
                NSLog("[NetworkLog] export failed: \(error)")
                await MainActor.run { state = .error }
            }
        }
    }

    /// Runs when the share sheet is dismissed (shared, cancelled, or swiped away):
    /// delete the temporary archive and return the row to idle.
    private func finishSharing() {
        if let url = shareURL {
            NetworkLogExport.discard(url)
        }
        shareURL = nil
        state = .idle
        Task { await refreshAvailability() }
    }

    /// Background availability probe (DD-16): disables the row when the log is empty.
    @MainActor
    private func refreshAvailability() async {
        guard state == .idle || state == .empty else { return }
        let hasEvents = await Task.detached(priority: .utility) {
            NetworkLog.hasEvents()
        }.value
        let next: ExportState = hasEvents ? .idle : .empty
        if state != next { state = next }
    }
}
