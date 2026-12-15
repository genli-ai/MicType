import Foundation
import CoreGraphics

/// 窗口摆放的几何计算。纯函数。
///
/// 两套坐标：
/// - Cocoa（NSScreen）：左下角原点，y 向上，主屏左下角为 (0,0)
/// - AX（kAXPositionAttribute）：左上角原点，y 向下，主屏左上角为 (0,0)
/// 两者只差一次以主屏高度为轴的翻转：y_ax = H主屏 − (y_cocoa + h)。公式自反，来回都用它。
enum SystemWindowLayout {

    enum Failure: Error, Equatable {
        case noScreens
        /// 只有一块屏，没有「下一块」
        case singleScreen
    }

    static func flip(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 窗口所在的屏：交集面积最大的那块；完全不相交（窗口被拖到屏外）就取中心点最近的
    static func screenIndex(for cocoaRect: CGRect, screens: [SystemScreenGeometry]) -> Int? {
        guard !screens.isEmpty else { return nil }
        var best: (index: Int, area: CGFloat)?
        for (i, s) in screens.enumerated() {
            let inter = s.frame.intersection(cocoaRect)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > (best?.area ?? 0) { best = (i, area) }
        }
        if let best { return best.index }
        let center = CGPoint(x: cocoaRect.midX, y: cocoaRect.midY)
        return screens.indices.min { a, b in
            distance(center, screens[a].frame) < distance(center, screens[b].frame)
        }
    }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = p.x - r.midX, dy = p.y - r.midY
        return dx * dx + dy * dy
    }

    /// 输入、输出都是 AX 坐标；screens[0] 必须是主屏（NSScreen.screens 的约定）
    static func target(_ placement: WindowPlacement,
                       windowAX: CGRect,
                       screens: [SystemScreenGeometry]) -> Result<CGRect, Failure> {
        guard let primary = screens.first else { return .failure(.noScreens) }
        let h = primary.frame.height
        let window = flip(windowAX, primaryHeight: h)
        guard let i = screenIndex(for: window, screens: screens) else { return .failure(.noScreens) }
        let vf = screens[i].visibleFrame

        let cocoa: CGRect
        switch placement {
        case .leftHalf:
            cocoa = CGRect(x: vf.minX, y: vf.minY, width: (vf.width / 2).rounded(.down), height: vf.height)
        case .rightHalf:
            let w = (vf.width / 2).rounded(.down)
            cocoa = CGRect(x: vf.maxX - w, y: vf.minY, width: w, height: vf.height)
        case .maximize:
            cocoa = vf
        case .center:
            let w = min(window.width, vf.width), hh = min(window.height, vf.height)
            cocoa = CGRect(x: (vf.midX - w / 2).rounded(), y: (vf.midY - hh / 2).rounded(), width: w, height: hh)
        case .nextScreen:
            guard screens.count > 1 else { return .failure(.singleScreen) }
            let dest = screens[(i + 1) % screens.count].visibleFrame
            cocoa = proportional(window, from: vf, to: dest)
        }
        return .success(flip(cocoa, primaryHeight: h))
    }

    /// 在两块屏的可见区域之间按比例搬：相对位置和相对大小都不变，再夹进目标屏
    static func proportional(_ window: CGRect, from src: CGRect, to dest: CGRect) -> CGRect {
        guard src.width > 0, src.height > 0 else { return dest }
        let sx = dest.width / src.width, sy = dest.height / src.height
        var w = (window.width * sx).rounded(), hh = (window.height * sy).rounded()
        w = min(w, dest.width); hh = min(hh, dest.height)
        var x = dest.minX + ((window.minX - src.minX) * sx).rounded()
        var y = dest.minY + ((window.minY - src.minY) * sy).rounded()
        x = min(max(x, dest.minX), dest.maxX - w)
        y = min(max(y, dest.minY), dest.maxY - hh)
        return CGRect(x: x, y: y, width: w, height: hh)
    }
}
