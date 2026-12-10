import SwiftUI

/// 会话详情底部毛玻璃面板容器（DD-01 / DD-02 / DD-03 / DD-04）。
///
/// 只做三件事，业务内容（作答提示 + 输入组件）由调用方注入：
/// 1. **视觉**：`.ultraThinMaterial` 材质、只圆上缘（`Theme.Radius.dock`）、上缘 1px 白色 10%
///    高光，材质背景铺到屏幕底边；面板内不画任何贯穿整宽的分割线或竖线分格（AC-01 / DD-02）。
/// 2. **安全区**：底部安全区底带由面板自己画 —— 内容内边距 = 窗口 bottom safe area；
///    键盘可见时归零，让面板下缘贴合键盘上沿（DD-03 / DD-04 / AC-07）。
/// 3. **度量**：把面板高度回写给调用方，作为表视图 `contentInset.bottom` 与
///    `verticalScrollIndicatorInsets.bottom`（DD-01 / DD-05）。
///
/// 注意：**不给容器加 `accessibilityIdentifier`** —— DEF-007 的教训是容器级标识会向子元素
/// 传播并覆盖子元素自己的标识（`permission-chip` / `model-chip` 等是必须保留的回归锚点）。
struct BottomDockPanel<Content: View>: View {
    /// 键盘是否可见（来源：`keyboardWillShow/Hide` 通知；见 `SessionDetailView`）。
    var isKeyboardVisible: Bool
    /// 面板高度回写（DD-01）：包含底部安全区底带，与列表需要让位的高度一致。
    var onHeightChange: (CGFloat) -> Void
    @ViewBuilder var content: Content

    /// 底部安全区底带：键盘可见时归零（DD-04）；否则取窗口 bottom safe area（不硬编码 34）。
    private var bottomBand: CGFloat {
        isKeyboardVisible ? 0 : WindowSafeArea.bottom
    }

    private var panelShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: Theme.Radius.dock,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: Theme.Radius.dock,
            style: .continuous
        )
    }

    var body: some View {
        content
            .padding(.horizontal, Theme.Spacing.s)
            .padding(.bottom, bottomBand)
            .frame(maxWidth: .infinity)
            .background { panelBackground }
            // 面板自己铺到屏幕底边：只忽略**容器**安全区，不忽略键盘区域 ——
            // 键盘弹起时仍按 SwiftUI 默认让位贴到键盘上沿（DD-04 / AC-07）。
            .ignoresSafeArea(.container, edges: .bottom)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                // 技术方案 §4：非法值（≤0 或大于屏幕高度）直接忽略，保留上一次值。
                let screenHeight = UIScreen.main.bounds.height
                guard height > 0, screenHeight <= 0 || height <= screenHeight else { return }
                onHeightChange(height)
            }
    }

    /// 材质 + 上缘高光。材质背景用 `ignoresSafeArea(edges: .bottom)` 铺到屏幕底边
    /// （等价于 `background(_:ignoresSafeAreaEdges: .bottom)`，但这里还要按上缘形状裁切）。
    private var panelBackground: some View {
        panelShape
            .fill(.ultraThinMaterial)
            .overlay(alignment: .top) {
                // DD-02：上缘 1px 白色 10% 高光（面板唯一的“线”）。
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 1)
            }
            .clipShape(panelShape)
            .ignoresSafeArea(edges: .bottom)
    }
}
