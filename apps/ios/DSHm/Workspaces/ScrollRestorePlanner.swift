import CoreGraphics

/// 多 Mac 切回时恢复列表滚动位置的取值逻辑（DD-04 / DEC-23；DEF-023 根因修复）。
///
/// 根因（DEF-023）：切回后 120ms 固定延时调 `scrollPosition.scrollTo(y:)`，此刻列表还在过渡布局中——
/// 底部横幅 / 工具栏尚未就位，视口比稳定态高（bounds 更大、底部内嵌更大），**内容末尾可滚到的最大偏移
/// 比稳定态小**；目标偏移若靠近内容末尾就会被 UIKit 截到更小的值，且之后不再补滚，于是切回后停在
/// 比切走前靠上的位置（差值随布局时序变化：44–55pt）。含置顶区 / 草稿卡时内容高度还会在过渡期逐帧闪变
///（实测 1167→1209→1269→1270），同一时刻落地同样会落到未定稿的布局上。
///
/// 修法：恢复不再按固定延时一次落地，而是逐帧看**当前**几何——「几何已连续若干帧不变」才落地，落地值 =
/// min(原目标, 此刻可滚上限)；几何未稳定则下一帧再试（有上限，一直不稳定则放弃）。判定纯函数化，便于单测；
/// 视图层只负责按帧驱动。
enum ScrollRestorePlanner {
    /// 恢复时机判定结果。
    enum Decision: Equatable {
        /// 现在就滚到 `y`：目标在可滚范围内为原值；几何已稳定后仍超过上限（切走后内容真的变短）才截到上限。
        case apply(y: CGFloat)
        /// 布局还没稳定（几何在变 / 内容尺寸未知）→ 下一帧再试。
        case retry
        /// 到重试上限几何仍未稳定 → 放弃补滚，保持现状（不再改变滚动位置，避免抖动）。
        case giveUp
    }

    /// 一次恢复最多尝试的帧数（约 0.5s @60fps；过渡交叉淡入 0.2s，留足余量）。
    static let maxAttempts = 30
    /// 几何需连续不变的帧数（含当前帧）：过滤过渡期的逐帧闪变（实测过渡期 7–8 帧内几何每帧都在变）。
    static let stableFramesRequired = 2
    /// 判定「已到达 / 可到达」的几何容差（pt）：UIKit 截断后回传的值与理论最大值可能有亚像素误差。
    static let tolerance: CGFloat = 0.5

    /// 一帧的滚动视图几何快照（底层 UIScrollView；Equatable 用于逐帧比对是否稳定）。
    struct Geometry: Equatable {
        var contentHeight: CGFloat
        var boundsHeight: CGFloat
        var insetTop: CGFloat
        var insetBottom: CGFloat

        /// 可滚最大偏移 = contentHeight − boundsHeight + insetTop + insetBottom（不小于 0）。
        var maxOffset: CGFloat {
            max(0, contentHeight - boundsHeight + insetTop + insetBottom)
        }

        /// 几何是否已可用（内容与视口都已布局）。
        var isKnown: Bool { contentHeight > 0 && boundsHeight > 0 }
    }

    /// 给定目标偏移、**当前**几何与几何已连续不变的帧数，决定这一帧怎么恢复。
    ///
    /// - `targetY`：切走前记下的 `contentOffset.y`（≥ 0）。
    /// - `geometry`：当前底层滚动视图的几何快照。
    /// - `stableFrames`：几何连续不变的帧数（含当前帧；首次为 1）。
    /// - `attempt`：已尝试次数（首次为 0）。
    ///
    /// 判定顺序：几何未知 → retry；几何尚未连续稳定 `stableFramesRequired` 帧 → retry（到 `maxAttempts` 仍不稳定
    /// → giveUp）；几何已稳定后：`targetY ≤ max + tolerance` → apply(原值)；`targetY` 超过 max → 这是**稳定态**
    /// 的真实上限（切走后内容真的变短了）→ apply(max) 落到末尾，不再等。
    static func decision(
        targetY: CGFloat,
        geometry: Geometry,
        stableFrames: Int,
        attempt: Int,
        maxAttempts: Int = ScrollRestorePlanner.maxAttempts,
        stableFramesRequired: Int = ScrollRestorePlanner.stableFramesRequired
    ) -> Decision {
        guard geometry.isKnown else {
            return attempt + 1 >= maxAttempts ? .giveUp : .retry
        }
        guard stableFrames >= stableFramesRequired else {
            return attempt + 1 >= maxAttempts ? .giveUp : .retry
        }
        let maxOffset = geometry.maxOffset
        if targetY <= maxOffset + tolerance {
            return .apply(y: min(max(0, targetY), maxOffset))
        }
        return .apply(y: maxOffset)
    }

    /// 从几何判定到「是否已恢复到位」：切回后实测偏移与目标的差 ≤ 2pt 即视为到位（TC-11 判据同口径）。
    static func isRestored(measuredY: CGFloat, targetY: CGFloat) -> Bool {
        abs(measuredY - targetY) <= 2
    }
}
