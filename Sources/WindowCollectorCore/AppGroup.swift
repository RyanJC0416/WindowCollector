import CoreGraphics
import Foundation

/// 一组聚合管理的应用窗口（例如 AI、聊天、网页、工作）。
public struct AppGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var symbol: String
    public var colorHex: Int
    public var apps: [HostedAppEntry]
    public var sharedWindowSize: CGSize?
    /// 该分组窗口上次所在的左上角坐标（AX 屏幕坐标系），重启或切回时原位恢复。
    public var sharedOrigin: CGPoint?
    /// 该分组上次活跃的应用 Bundle ID，重启或切回时优先恢复到它。
    public var lastActiveAppID: String?

    public static let defaultID = "default"

    public static let defaultGroup = AppGroup(
        id: defaultID,
        name: "默认",
        symbol: "squares.leading.rectangle",
        colorHex: 0x5B8CFF,
        apps: [],
        sharedWindowSize: nil
    )

    public static let presetSymbols: [(symbol: String, label: String)] = [
        ("sparkles", "AI"),
        ("bubble.left.and.bubble.right.fill", "聊天"),
        ("globe", "网页"),
        ("briefcase.fill", "工作"),
        ("chevron.left.forwardslash.chevron.right", "开发"),
        ("doc.text.fill", "文档"),
        ("play.rectangle.fill", "娱乐"),
        ("folder.fill", "其他")
    ]

    public static let presetColors: [Int] = [
        0x5B8CFF, // 蓝
        0x34C759, // 绿
        0xFF9F0A, // 橙
        0xAF52DE, // 紫
        0xFF375F, // 粉红
        0x32ADE6  // 青
    ]

    enum CodingKeys: String, CodingKey {
        case id, name, symbol, apps
        case colorHex = "color_hex"
        case sharedWindowSize = "shared_window_size"
        case sharedOrigin = "shared_origin"
        case lastActiveAppID = "last_active_app_id"
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        symbol: String = "sparkles",
        colorHex: Int = 0x5B8CFF,
        apps: [HostedAppEntry] = [],
        sharedWindowSize: CGSize? = nil,
        sharedOrigin: CGPoint? = nil,
        lastActiveAppID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.colorHex = colorHex
        self.apps = apps
        self.sharedWindowSize = sharedWindowSize
        self.sharedOrigin = sharedOrigin
        self.lastActiveAppID = lastActiveAppID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        name = (try? c.decode(String.self, forKey: .name)).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "分组"
        symbol = (try? c.decode(String.self, forKey: .symbol)).flatMap { $0.isEmpty ? nil : $0 } ?? "sparkles"
        colorHex = (try? c.decode(Int.self, forKey: .colorHex)) ?? 0x5B8CFF
        apps = (try? c.decode([HostedAppEntry].self, forKey: .apps)) ?? []
        if let size = try? c.decode(CGSize.self, forKey: .sharedWindowSize), size.width > 0, size.height > 0 {
            sharedWindowSize = size
        } else {
            sharedWindowSize = nil
        }
        if let origin = try? c.decode(CGPoint.self, forKey: .sharedOrigin), origin.x.isFinite, origin.y.isFinite {
            sharedOrigin = origin
        } else {
            sharedOrigin = nil
        }
        lastActiveAppID = (try? c.decode(String.self, forKey: .lastActiveAppID)).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(symbol, forKey: .symbol)
        try c.encode(colorHex, forKey: .colorHex)
        try c.encode(apps, forKey: .apps)
        try c.encodeIfPresent(sharedWindowSize, forKey: .sharedWindowSize)
        try c.encodeIfPresent(sharedOrigin, forKey: .sharedOrigin)
        try c.encodeIfPresent(lastActiveAppID, forKey: .lastActiveAppID)
    }
}

/// 多分组纯逻辑工具：轮切、增删改与防空保护。
public enum GroupCatalog {
    /// 计算原地切换时的下一个分组 ID，自动跳过已经在其他独立窗口中打开的分组。
    public static func nextGroupID(
        in groups: [AppGroup],
        currentID: String,
        delta: Int,
        occupiedByOthers: Set<String> = []
    ) -> String? {
        let available = groups.filter { $0.id == currentID || !occupiedByOthers.contains($0.id) }
        guard available.count > 1,
              let index = available.firstIndex(where: { $0.id == currentID }) else { return nil }
        let step = delta >= 0 ? 1 : -1
        let next = (index + step + available.count) % available.count
        return available[next].id
    }

    /// 新建分组并自动挑一个未用过的预设颜色，返回新建分组。
    @discardableResult
    public static func create(
        in groups: inout [AppGroup],
        name: String,
        symbol: String? = nil,
        colorHex: Int? = nil
    ) -> AppGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "分组 \(groups.count + 1)" : trimmed
        let usedColors = Set(groups.map(\.colorHex))
        let pickedColor = colorHex
            ?? AppGroup.presetColors.first { !usedColors.contains($0) }
            ?? AppGroup.presetColors[groups.count % AppGroup.presetColors.count]
        let pickedSymbol = symbol ?? AppGroup.presetSymbols[groups.count % AppGroup.presetSymbols.count].symbol
        let group = AppGroup(name: finalName, symbol: pickedSymbol, colorHex: pickedColor)
        groups.append(group)
        return group
    }

    /// 删除指定分组（至少保留最后一个分组，避免无组可用）。返回删除后推荐切换到的备选分组 ID。
    @discardableResult
    public static func remove(id: String, from groups: inout [AppGroup]) -> String? {
        guard groups.count > 1, let index = groups.firstIndex(where: { $0.id == id }) else { return nil }
        groups.remove(at: index)
        let fallbackIndex = min(index, groups.count - 1)
        return groups[fallbackIndex].id
    }
}
