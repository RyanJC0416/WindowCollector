import CoreGraphics
import Foundation
import WindowCollectorCore
import XCTest

final class AppGroupTests: XCTestCase {
    func testMigratesLegacySingleGroupPreferences() throws {
        let legacyJSON = """
        {
          "hosted_apps": [
            {"bundle_id": "com.google.antigravity", "path": "/Applications/Antigravity.app"},
            {"bundle_id": "com.openai.codex", "path": "/Applications/ChatGPT.app"}
          ],
          "shared_window_size": [2464, 1332],
          "theme": "dark"
        }
        """
        let prefs = try JSONDecoder().decode(Preferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(prefs.groups.count, 1)
        XCTAssertEqual(prefs.groups[0].name, "AI")
        XCTAssertEqual(prefs.groups[0].symbol, "sparkles")
        XCTAssertEqual(prefs.groups[0].apps.map(\.bundleID), ["com.google.antigravity", "com.openai.codex"])
        XCTAssertEqual(prefs.groups[0].sharedWindowSize, CGSize(width: 2464, height: 1332))
        XCTAssertEqual(prefs.activeGroupID, prefs.groups[0].id)
    }

    func testMultiGroupRoundTripPreservesEachGroup() throws {
        var prefs = Preferences()
        prefs.groups = [
            AppGroup(id: "ai", name: "AI", symbol: "sparkles", colorHex: 0x5B8CFF,
                     apps: [HostedAppEntry(bundleID: "a", path: "/a.app")],
                     sharedWindowSize: CGSize(width: 1400, height: 900),
                     sharedOrigin: CGPoint(x: 1303, y: -1402),
                     lastActiveAppID: "a"),
            AppGroup(id: "chat", name: "聊天", symbol: "bubble.left.and.bubble.right.fill", colorHex: 0x34C759,
                     apps: [HostedAppEntry(bundleID: "w", path: "/w.app")],
                     sharedWindowSize: CGSize(width: 1000, height: 800),
                     sharedOrigin: CGPoint(x: 88, y: 38),
                     lastActiveAppID: "w")
        ]
        prefs.activeGroupID = "ai"
        prefs.detachedGroupIDs = ["chat", "ai", "missing", "chat"]

        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
        XCTAssertEqual(decoded.groups, prefs.groups)
        XCTAssertEqual(decoded.activeGroupID, "ai")
        // 自动过滤掉主窗口已打开的组、重复项和不存在的组 ID。
        XCTAssertEqual(decoded.detachedGroupIDs, ["chat"])
        XCTAssertEqual(decoded.hostedApps.map(\.bundleID), ["a"])
        XCTAssertEqual(decoded.sharedWindowSize, CGSize(width: 1400, height: 900))
    }

    func testNextGroupSkipsOccupiedParallelWindows() {
        let groups = [
            AppGroup(id: "ai", name: "AI"),
            AppGroup(id: "chat", name: "聊天"),
            AppGroup(id: "work", name: "工作")
        ]
        // chat 已在独立窗口打开，从 ai 向前切应直接跳到 work。
        XCTAssertEqual(GroupCatalog.nextGroupID(in: groups, currentID: "ai", delta: 1, occupiedByOthers: ["chat"]), "work")
        XCTAssertEqual(GroupCatalog.nextGroupID(in: groups, currentID: "work", delta: -1, occupiedByOthers: ["chat"]), "ai")
        // 如果其他所有组都已在独立窗口打开，则不切换。
        XCTAssertNil(GroupCatalog.nextGroupID(in: groups, currentID: "ai", delta: 1, occupiedByOthers: ["chat", "work"]))
    }

    func testCreateAndRemoveRespectsLastGroupProtection() {
        var groups = [AppGroup(id: "ai", name: "AI", colorHex: 0x5B8CFF)]
        // 仅剩最后一个组时禁止删除。
        XCTAssertNil(GroupCatalog.remove(id: "ai", from: &groups))
        XCTAssertEqual(groups.count, 1)

        let chat = GroupCatalog.create(in: &groups, name: "聊天")
        XCTAssertEqual(groups.count, 2)
        XCTAssertNotEqual(chat.colorHex, 0x5B8CFF)

        let fallback = GroupCatalog.remove(id: chat.id, from: &groups)
        XCTAssertEqual(fallback, "ai")
        XCTAssertEqual(groups.count, 1)
    }
}
