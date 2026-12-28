import CoreGraphics
import Foundation

public enum Theme: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}

/// 需要在重启后保留的内容（支持多分组，兼容旧版单组配置无损迁移）。
public struct Preferences: Equatable, Sendable {
    public var theme = Theme.system
    /// 所有应用分组，保证至少存在一个分组。
    public var groups: [AppGroup] = [AppGroup.defaultGroup]
    /// 主窗口当前选中的分组 ID。
    public var activeGroupID: String = AppGroup.defaultID
    /// 已分离为独立并行窗口运行的分组 ID 列表，重启应用时自动恢复。
    public var detachedGroupIDs: [String] = []
    public var shortcuts = ShortcutTable.standard
    public var checksForUpdates = true
    public var sharesUsage = true
    /// 当天的匿名上报。
    public var usagePing: UsagePing?

    public init() {}

    /// 主窗口当前分组的索引（保证合法）。
    public var activeGroupIndex: Int {
        groups.firstIndex(where: { $0.id == activeGroupID }) ?? 0
    }

    /// 兼容旧访问路径：读写主窗口当前分组的应用列表。
    public var hostedApps: [HostedAppEntry] {
        get { groups[activeGroupIndex].apps }
        set {
            ensureNonEmptyGroups()
            groups[activeGroupIndex].apps = newValue
        }
    }

    /// 兼容旧访问路径：读写主窗口当前分组的共享窗口尺寸。
    public var sharedWindowSize: CGSize? {
        get { groups[activeGroupIndex].sharedWindowSize }
        set {
            ensureNonEmptyGroups()
            groups[activeGroupIndex].sharedWindowSize = newValue
        }
    }

    public func group(id: String) -> AppGroup? {
        groups.first { $0.id == id }
    }

    public mutating func updateGroup(_ id: String, _ mutate: (inout AppGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        mutate(&groups[index])
    }

    private mutating func ensureNonEmptyGroups() {
        if groups.isEmpty {
            groups = [AppGroup.defaultGroup]
            activeGroupID = AppGroup.defaultID
        }
    }
}

extension Preferences: Codable {
    private enum Key: String, CodingKey {
        case theme, shortcuts, groups
        case activeGroupID = "active_group_id"
        case detachedGroupIDs = "detached_group_ids"
        case hostedApps = "hosted_apps"
        case sharedWindowSize = "shared_window_size"
        case checksForUpdates = "checks_for_updates"
        case sharesUsage = "shares_usage"
        case usagePing = "usage_ping"
    }

    /// 单个字段缺失或无效时只有它回到默认值，不影响其他字段；旧版单组配置自动迁入默认分组。
    public init(from decoder: Decoder) throws {
        self.init()
        let fields = try decoder.container(keyedBy: Key.self)
        if let value = try? fields.decode(Theme.self, forKey: .theme) { theme = value }

        if let decodedGroups = try? fields.decode([AppGroup].self, forKey: .groups), !decodedGroups.isEmpty {
            groups = decodedGroups
            if let savedActive = try? fields.decode(String.self, forKey: .activeGroupID),
               decodedGroups.contains(where: { $0.id == savedActive }) {
                activeGroupID = savedActive
            } else {
                activeGroupID = decodedGroups[0].id
            }
            if let savedDetached = try? fields.decode([String].self, forKey: .detachedGroupIDs) {
                let validIDs = Set(decodedGroups.map(\.id))
                var seen = Set([activeGroupID])
                detachedGroupIDs = savedDetached.filter { validIDs.contains($0) && seen.insert($0).inserted }
            }
        } else {
            // 兼容旧版单组配置：将原有 hosted_apps 与 shared_window_size 无损迁入默认分组。
            let legacyApps = (try? fields.decode([HostedAppEntry].self, forKey: .hostedApps)) ?? []
            let legacySize: CGSize?
            if let value = try? fields.decode(CGSize.self, forKey: .sharedWindowSize), value.width > 0, value.height > 0 {
                legacySize = value
            } else {
                legacySize = nil
            }
            if !legacyApps.isEmpty || legacySize != nil {
                var migrated = AppGroup.defaultGroup
                if !legacyApps.isEmpty {
                    migrated.name = "AI"
                    migrated.symbol = "sparkles"
                }
                migrated.apps = legacyApps
                migrated.sharedWindowSize = legacySize
                groups = [migrated]
                activeGroupID = migrated.id
            }
        }

        if let value = try? fields.decode(ShortcutTable.self, forKey: .shortcuts) { shortcuts = value }
        if let value = try? fields.decode(Bool.self, forKey: .checksForUpdates) { checksForUpdates = value }
        if let value = try? fields.decode(Bool.self, forKey: .sharesUsage) { sharesUsage = value }
        usagePing = try? fields.decode(UsagePing.self, forKey: .usagePing)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode(theme, forKey: .theme)
        try fields.encode(groups, forKey: .groups)
        try fields.encode(activeGroupID, forKey: .activeGroupID)
        if !detachedGroupIDs.isEmpty { try fields.encode(detachedGroupIDs, forKey: .detachedGroupIDs) }
        if !checksForUpdates { try fields.encode(false, forKey: .checksForUpdates) }
        if !sharesUsage { try fields.encode(false, forKey: .sharesUsage) }
        try fields.encodeIfPresent(usagePing, forKey: .usagePing)
        if shortcuts != .standard { try fields.encode(shortcuts, forKey: .shortcuts) }
    }
}

/// 保存偏好设置的 JSON 文件。
public struct PreferencesFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// 文件不存在时返回默认值。文件损坏时先改名备份，避免随后的写入覆盖用户数据。
    public func read() -> Preferences {
        guard let data = try? Data(contentsOf: url) else { return Preferences() }
        do {
            return try JSONDecoder().decode(Preferences.self, from: data)
        } catch {
            let backup = url.appendingPathExtension("broken")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            return Preferences()
        }
    }

    public func write(_ preferences: Preferences) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(preferences).write(to: url, options: .atomic)
    }
}
