import AppKit
import ApplicationServices
import WindowCollectorCore

/// 系统窗口列表查询与桌面窗口拖入判定（不依赖台前调度）。
@MainActor
enum StageGrouper {
    private struct Window {
        let id: Int
        let pid: pid_t
        let frame: CGRect
    }

    private static func windows() -> [Window] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let rows = CGWindowListCopyWindowInfo(options, 0) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let id = row[kCGWindowNumber as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return Window(id: id, pid: pid, frame: frame)
        }
    }

    private static func isVisible(_ host: NSPanel, in windows: [Window]) -> Bool {
        windows.contains { $0.id == host.windowNumber && $0.frame.width >= 40 && $0.frame.height >= 40 }
    }

    struct Presentation {
        let client: Int?
        let host: Bool
    }

    /// 优先按精确的 `CGWindowID` 核对窗口是否在当前桌面屏幕上，避免 Electron / 缩放动画导致坐标微差误隐藏底板。
    static func presentation(pid: pid_t, windowID: Int?, frame: CGRect, host: NSPanel) -> Presentation {
        let list = windows()
        let client: Window?
        if let windowID {
            client = list.first {
                $0.id == windowID && $0.pid == pid && $0.frame.width >= 100 && $0.frame.height >= 100
            } ?? list.first {
                $0.pid == pid && $0.frame.isClose(to: frame, within: 12)
            }
        } else {
            client = list.first { $0.pid == pid && $0.frame.isClose(to: frame, within: 12) }
        }
        return Presentation(client: client?.id, host: isVisible(host, in: list))
    }

    /// 已不再依赖台前调度缩略图区域，保留接口兼容预览视图。
    static func stripAreas() -> [CGRect] { [] }

    struct DragSource {
        let frame: CGRect
        let press: CGPoint
        let app: NSRunningApplication
        let id: Int
    }

    /// 识别正在从桌面拖动的普通应用窗口。
    static func dragSource(receiver: Int, process: NSRunningApplication, point: CGPoint, host: NSPanel) -> DragSource? {
        guard process.activationPolicy == .regular, process.bundleURL != nil,
              process.processIdentifier != getpid() else { return nil }
        let list = windows()
        guard isVisible(host, in: list),
              let target = list.first(where: { $0.id == receiver && $0.pid == process.processIdentifier }),
              target.frame.contains(point) else { return nil }
        return DragSource(frame: target.frame, press: point, app: process, id: receiver)
    }

    /// 仅接受真正移动过的窗口拖到当前底板/侧栏上方。
    static func canDrop(_ source: DragSource, at point: CGPoint, host: NSPanel, client: Int?) -> Bool {
        let list = windows()
        guard isVisible(host, in: list), !source.app.isTerminated,
              let current = list.first(where: { $0.id == source.id && $0.pid == source.app.processIdentifier }),
              WindowDrag.moved(from: source.frame, to: current.frame, pointer: point, pressed: source.press) else {
            return false
        }
        guard let top = list.first(where: { $0.id != source.id && $0.frame.contains(point) }) else {
            return false
        }
        return top.id == host.windowNumber || top.id == client
    }

    /// 确认松手后目标窗口仍存在且可托管。
    static func droppedWindow(_ source: DragSource, host: NSPanel) async -> AXRef? {
        let app = source.app
        let application = AX.application(app.processIdentifier)
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 35_000_000)
            guard !Task.isCancelled, !app.isTerminated, host.isVisible else { return nil }
            let element = await Task.detached(priority: .userInitiated) { () -> AXRef? in
                let windows = AX.elements(application, kAXWindowsAttribute)
                guard let match = windows.first(where: { AX.windowID($0) == source.id }),
                      AppScanner.isHostable(match) || AX.frame(match) != nil else { return nil }
                return AXRef(element: match)
            }.value
            if let element { return element }
        }
        return nil
    }
}
