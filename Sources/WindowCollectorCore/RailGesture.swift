import CoreGraphics
import Foundation

/// 侧栏应用图标的点击与长按拖动状态机。
///
/// - 短按抬起（未超过点击位移容差且落在格子内）→ 触发点击切换；
/// - 静止长按达到 `longPressDelay` → 进入拖动模式（可上下排序或横向拖出）；
/// - 长按尚未生效前大幅滑开 → 取消本次按压，既不误触拖动也不误触切换。
public struct RailCellGesture: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case pressing(origin: CGPoint)
        case dragging
        case cancelled
    }

    public enum Action: Equatable, Sendable {
        case none
        case armLongPress
        case beginDrag(origin: CGPoint)
        case updateDrag
        case click
        case drop
        case cancelPress
        case cancelDrag
    }

    /// 长按触发拖动的时长（秒）。
    public static let longPressDelay: TimeInterval = 0.28
    /// 长按判定期间允许的微小手抖半径（点）。
    public static let longPressSlop: CGFloat = 10
    /// 短按点击允许的位移容差（点），超过则取消按压。
    public static let clickSlop: CGFloat = 14

    public private(set) var phase: Phase = .idle

    public init() {}

    public var isPressing: Bool {
        if case .pressing = phase { return true }
        return false
    }

    public var isDragging: Bool { phase == .dragging }

    public var pressOrigin: CGPoint? {
        if case .pressing(let origin) = phase { return origin }
        return nil
    }

    public mutating func mouseDown(at point: CGPoint) -> Action {
        phase = .pressing(origin: point)
        return .armLongPress
    }

    public mutating func mouseMoved(to point: CGPoint) -> Action {
        switch phase {
        case .idle, .cancelled:
            return .none
        case .dragging:
            return .updateDrag
        case .pressing(let origin):
            let distance = hypot(point.x - origin.x, point.y - origin.y)
            if distance > Self.clickSlop {
                phase = .cancelled
                return .cancelPress
            }
            return .none
        }
    }

    /// 长按计时到达时由视图层回调；若指针仍停留在容差内则正式起拖。
    public mutating func longPressFired(currentPoint: CGPoint) -> Action {
        guard case .pressing(let origin) = phase else { return .none }
        guard hypot(currentPoint.x - origin.x, currentPoint.y - origin.y) <= Self.longPressSlop else {
            return .none
        }
        phase = .dragging
        return .beginDrag(origin: origin)
    }

    public mutating func mouseUp(insideCell: Bool) -> Action {
        let current = phase
        phase = .idle
        switch current {
        case .pressing:
            return insideCell ? .click : .cancelPress
        case .dragging:
            return .drop
        case .idle, .cancelled:
            return .none
        }
    }

    public mutating func cancel() -> Action {
        let current = phase
        phase = .idle
        switch current {
        case .pressing: return .cancelPress
        case .dragging: return .cancelDrag
        case .idle, .cancelled: return .none
        }
    }
}
