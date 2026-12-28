import WindowCollectorCore
import XCTest

final class AppSearchTests: XCTestCase {
    private let catalog: [AppSearchItem] = [
        AppSearchItem(id: "com.tencent.xinWeChat", name: "微信", aliases: ["WeChat"], isRunning: true),
        AppSearchItem(id: "com.google.Chrome", name: "Google Chrome", aliases: ["Chrome"], isRunning: false),
        AppSearchItem(id: "com.openai.codex", name: "ChatGPT", aliases: ["ChatGPT"], isRunning: true),
        AppSearchItem(id: "com.microsoft.Excel", name: "Microsoft Excel", aliases: ["Microsoft Excel"], isRunning: false),
        AppSearchItem(id: "com.apple.Safari", name: "Safari浏览器", aliases: ["Safari"], isRunning: false),
        AppSearchItem(id: "com.microsoft.VSCode", name: "Visual Studio Code", aliases: ["Visual Studio Code"], isRunning: false)
    ]

    func testEmptyQueryPutsRunningAppsFirst() {
        let result = AppSearch.filter(catalog, query: "  ")
        XCTAssertEqual(Set(result.prefix(2).map(\.id)), Set(["com.openai.codex", "com.tencent.xinWeChat"]))
        XCTAssertTrue(result.prefix(2).allSatisfy(\.isRunning))
        XCTAssertTrue(result.dropFirst(2).allSatisfy { !$0.isRunning })
        XCTAssertEqual(result.count, catalog.count)
    }

    func testMatchesChineseAndEnglishAlias() {
        XCTAssertEqual(AppSearch.filter(catalog, query: "wechat").first?.id, "com.tencent.xinWeChat")
        XCTAssertEqual(AppSearch.filter(catalog, query: "微信").first?.id, "com.tencent.xinWeChat")
        XCTAssertEqual(AppSearch.filter(catalog, query: "codex").first?.id, "com.openai.codex")
    }

    func testWordBoundaryAndPrefixOutrankSubsequence() {
        let result = AppSearch.filter(catalog, query: "excel")
        XCTAssertEqual(result.first?.id, "com.microsoft.Excel")
    }

    func testSupportsFuzzySubsequenceAndMultiToken() {
        XCTAssertEqual(AppSearch.filter(catalog, query: "vsc").first?.id, "com.microsoft.VSCode")
        XCTAssertEqual(AppSearch.filter(catalog, query: "google chr").first?.id, "com.google.Chrome")
    }

    func testNoMatchReturnsEmpty() {
        XCTAssertTrue(AppSearch.filter(catalog, query: "zzzznotfound").isEmpty)
    }
}
