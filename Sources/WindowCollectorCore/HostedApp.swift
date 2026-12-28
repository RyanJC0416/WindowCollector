import Foundation

/// 用户加入窗口的一个应用，按侧栏顺序保存在 `WindowCollector.json`。
public struct HostedAppEntry: Codable, Equatable, Sendable {
    public var bundleID: String
    public var path: String

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case path
    }

    public init(bundleID: String, path: String) {
        self.bundleID = bundleID
        self.path = path
    }
}

/// 应用当前的运行态，用于在侧栏图标与右键菜单中清晰展示。
public enum AppRunState: Equatable, Sendable {
    /// 未运行（已关闭）。
    case stopped
    /// 后台运行中（区分是否被隐藏）。
    case background(hidden: Bool)
    /// 运行中且为当前分组窗口的活跃前台应用。
    case active

    public var isRunning: Bool {
        if case .stopped = self { return false }
        return true
    }

    public var statusLabel: String {
        switch self {
        case .active: return "运行中"
        case .background(hidden: true): return "后台运行中（已隐藏）"
        case .background(hidden: false): return "后台运行中"
        case .stopped: return "未运行"
        }
    }
}

/// 与 macOS Dock 保持一致的通知角标类型。
public enum DockBadge: Equatable, Sendable {
    /// 纯红点提示（如 Dock 里的 `•` / `·`）。
    case dot
    /// 数字或短角标文字（如 `1`、`28`、`99+`、`!`）。
    case text(String)

    public var accessibilityText: String {
        switch self {
        case .dot: return "有未读通知"
        case .text(let value): return "\(value) 条未读"
        }
    }
}

/// 侧栏中的一个应用及其当前状态。
public struct HostedApp: Identifiable, Equatable, Sendable {
    public var entry: HostedAppEntry
    public var name: String
    /// 未运行时为 `nil`。
    public var pid: Int32?
    /// 当前运行态（运行中 / 后台运行中 / 未运行）。
    public var runState: AppRunState
    /// 与 Dock 同步的通知角标（数字或红点）。
    public var dockBadge: DockBadge?

    /// 兼容属性：仅在为文字角标时返回文字。
    public var badge: String? {
        get {
            if case .text(let value) = dockBadge { return value }
            return nil
        }
        set {
            dockBadge = newValue.map(DockBadge.text)
        }
    }

    public var id: String { entry.bundleID }

    public init(
        entry: HostedAppEntry,
        name: String,
        pid: Int32? = nil,
        runState: AppRunState? = nil,
        dockBadge: DockBadge? = nil
    ) {
        self.entry = entry
        self.name = name
        self.pid = pid
        self.runState = runState ?? (pid == nil ? .stopped : .background(hidden: false))
        self.dockBadge = dockBadge
    }

    /// 保留 Dock 的数字和上限标记，避免把进度等状态文字误标成消息数。
    public static func badgeCount(_ label: String?) -> String? {
        guard let label else { return nil }
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = text.hasSuffix("+") ? text.dropLast() : text[...]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber),
              digits.contains(where: { $0.wholeNumberValue != 0 }) else { return nil }
        return text
    }

    /// 完整解析 Dock 的 `AXStatusLabel`：支持数字（含 `99+`）、纯红点（`•`/`●`/`·`）以及短提醒符（`!`）。
    public static func parseBadge(_ label: String?) -> DockBadge? {
        guard let label else { return nil }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let count = badgeCount(trimmed) {
            return .text(count)
        }
        if ["•", "●", "·", ".", "*"].contains(trimmed) {
            return .dot
        }
        if trimmed == "!" || trimmed == "！" {
            return .text("!")
        }
        return nil
    }
}

public extension Array where Element == HostedApp {
    /// 把应用移到移除自身后的第 `index` 位，越界时取两端。
    mutating func move(id: String, to index: Int) {
        guard let from = firstIndex(where: { $0.id == id }) else { return }
        let app = remove(at: from)
        insert(app, at: Swift.min(Swift.max(index, 0), count))
    }
}
