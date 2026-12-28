import Foundation

/// 添加应用面板的搜索候选与匹配排序（纯逻辑，便于单元测试）。
public struct AppSearchItem: Equatable, Sendable {
    public let id: String
    /// 展示名（通常为系统本地化名称，如“微信”）。
    public let name: String
    /// 额外可检索关键词（如英文 `.app` 文件名 `WeChat`、`CFBundleName`、`bundleID`）。
    public let aliases: [String]
    public let isRunning: Bool

    public init(id: String, name: String, aliases: [String] = [], isRunning: Bool = false) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.isRunning = isRunning
    }
}

public enum AppSearch {
    /// 按搜索词过滤并排序。
    /// - 空搜索词：运行中的应用排在最前（按名称排序），其次是其他已安装应用（按名称排序）。
    /// - 非空搜索词：支持多词空格分词、大小写无关、中英文别名与子序列首字母匹配；前缀命中优先于包含命中，优先于模糊子序列，同分时运行中应用靠前。
    public static func filter(_ items: [AppSearchItem], query: String) -> [AppSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return items.sorted { lhs, rhs in
                if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return items }

        let scored: [(item: AppSearchItem, score: Int)] = items.compactMap { item in
            let fields = ([item.name] + item.aliases + [item.id])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            var total = 0
            for token in tokens {
                guard let best = fields.enumerated().compactMap({ index, field -> Int? in
                    guard let base = matchScore(token: token, in: field) else { return nil }
                    // 展示名/文件别名优先于 bundleID。
                    let fieldBonus = index == 0 ? 15 : (index < 1 + item.aliases.count ? 10 : 0)
                    return base + fieldBonus
                }).max() else {
                    return nil
                }
                total += best
            }
            if item.isRunning { total += 5 }
            return (item, total)
        }

        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.isRunning != rhs.item.isRunning { return lhs.item.isRunning }
            return lhs.item.name.localizedStandardCompare(rhs.item.name) == .orderedAscending
        }.map(\.item)
    }

    private static func matchScore(token: String, in field: String) -> Int? {
        if field == token { return 120 }
        if field.hasPrefix(token) { return 100 }
        if let range = field.range(of: token) {
            // 词边界命中（如 "Microsoft Excel" 里的 "excel"）高于普通子串。
            if range.lowerBound > field.startIndex {
                let prev = field[field.index(before: range.lowerBound)]
                if prev == " " || prev == "." || prev == "-" || prev == "_" {
                    return 85
                }
            }
            return 70
        }
        if isSubsequence(token, in: field) { return 40 }
        return nil
    }

    private static func isSubsequence(_ needle: String, in haystack: String) -> Bool {
        var index = haystack.startIndex
        for ch in needle {
            guard let found = haystack[index...].firstIndex(of: ch) else { return false }
            index = haystack.index(after: found)
        }
        return true
    }
}
