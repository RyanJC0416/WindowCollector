import WindowCollectorCore
import XCTest

final class HostedAppTests: XCTestCase {
    func testDockBadgeCounts() {
        for value in ["1", "27", "99+", "1280", "１２"] {
            XCTAssertEqual(HostedApp.badgeCount(" \(value)\n"), value)
        }
        for value in [nil, "", "0", "00", "+", "•", "50%", "正在下载"] {
            XCTAssertNil(HostedApp.badgeCount(value))
        }
    }

    func testParseDockBadgeSupportsCountsDotsAndExclamation() {
        XCTAssertEqual(HostedApp.parseBadge("3"), .text("3"))
        XCTAssertEqual(HostedApp.parseBadge("99+"), .text("99+"))
        XCTAssertEqual(HostedApp.parseBadge("•"), .dot)
        XCTAssertEqual(HostedApp.parseBadge("●"), .dot)
        XCTAssertEqual(HostedApp.parseBadge("!"), .text("!"))
        XCTAssertNil(HostedApp.parseBadge("0"))
        XCTAssertNil(HostedApp.parseBadge("50%"))
        XCTAssertNil(HostedApp.parseBadge("正在下载"))
    }

    func testRunStateLabels() {
        XCTAssertEqual(AppRunState.active.statusLabel, "运行中")
        XCTAssertEqual(AppRunState.background(hidden: false).statusLabel, "后台运行中")
        XCTAssertEqual(AppRunState.background(hidden: true).statusLabel, "后台运行中（已隐藏）")
        XCTAssertEqual(AppRunState.stopped.statusLabel, "未运行")
        XCTAssertTrue(AppRunState.active.isRunning)
        XCTAssertTrue(AppRunState.background(hidden: true).isRunning)
        XCTAssertFalse(AppRunState.stopped.isRunning)
    }

    func testMoveClampsToBounds() {
        var apps = [app("a"), app("b"), app("c")]
        apps.move(id: "a", to: 1)
        XCTAssertEqual(apps.map(\.id), ["b", "a", "c"])
        apps.move(id: "b", to: 99)
        XCTAssertEqual(apps.map(\.id), ["a", "c", "b"])
        apps.move(id: "b", to: -1)
        XCTAssertEqual(apps.map(\.id), ["b", "a", "c"])
        apps.move(id: "missing", to: 0)
        XCTAssertEqual(apps.map(\.id), ["b", "a", "c"])
    }

    private func app(_ id: String) -> HostedApp {
        HostedApp(entry: HostedAppEntry(bundleID: id, path: "/\(id).app"), name: id)
    }
}
