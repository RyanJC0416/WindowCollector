import AppKit
import ApplicationServices
import WindowCollectorCore

/// 一个正在运行的应用。`window` 为空表示没有可用窗口。
struct AppSnapshot: Sendable {
    let bundleID: String
    let pid: pid_t
    let window: AppWindow?
}

struct AppWindow: Sendable {
    var ref: AXRef
    let frame: CGRect
    let isMinimized: Bool
    let isFullScreen: Bool
    let number: Int?
    let minimizeButton: AXRef?
    let isSingleStandardWindow: Bool

    /// 隐藏时窗口引用可能失效，标题栏控件仍可指向原窗口。只接受隐藏前的系统窗口编号。
    func windowWhileHidden() -> AXUIElement? {
        guard let number, let minimizeButton, let window = AX.element(minimizeButton.element, kAXWindowAttribute),
              AX.windowID(window) == number else { return nil }
        return window
    }
}

enum AppScanner {
    struct Target: Sendable {
        let bundleID: String
        let pid: pid_t
        /// 正在拼接的窗口，只要还在就继续使用，不因应用打开新窗口而改变。
        let current: AXRef?
    }

    /// 可以加入的应用：有 Dock 图标、且不是本应用。
    static func runningApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.activationPolicy == .regular && $0.bundleIdentifier != nil
                && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
    }

    struct InstalledApp: Sendable {
        let id: String
        let name: String
        let aliases: [String]
        let url: URL
    }

    /// 扫描 `/Applications`、`/System/Applications`、`~/Applications`（含两层子目录），过滤纯后台进程，应在后台队列调用。
    static func installedApps(excluding hosted: Set<String>) -> [InstalledApp] {
        let selfID = Bundle.main.bundleIdentifier
        let fm = FileManager.default
        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        var seen = hosted
        if let selfID { seen.insert(selfID) }
        var result: [InstalledApp] = []

        func scanFolder(_ folder: URL, depth: Int) {
            guard depth <= 2,
                  let entries = try? fm.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                  ) else { return }
            for url in entries {
                if url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                    guard let bundle = Bundle(url: url),
                          let id = bundle.bundleIdentifier, !id.isEmpty, !seen.contains(id) else { continue }
                    let info = bundle.infoDictionary ?? [:]
                    if isBackgroundOnly(info["LSUIElement"]) || isBackgroundOnly(info["LSBackgroundOnly"]) { continue }
                    seen.insert(id)
                    let rawDisplay = fm.displayName(atPath: url.path)
                    let name = rawDisplay.hasSuffix(".app") ? String(rawDisplay.dropLast(4)) : rawDisplay
                    let fileStem = url.deletingPathExtension().lastPathComponent
                    let bundleName = info["CFBundleName"] as? String
                    let displayName = info["CFBundleDisplayName"] as? String
                    let aliases = Array(Set([fileStem, bundleName, displayName].compactMap { $0 }.filter { !$0.isEmpty && $0 != name }))
                    result.append(InstalledApp(id: id, name: name, aliases: aliases, url: url))
                } else if depth < 2,
                          (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    scanFolder(url, depth: depth + 1)
                }
            }
        }

        for root in roots { scanFolder(root, depth: 0) }
        return result
    }

    private static func isBackgroundOnly(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let num = value as? NSNumber { return num.boolValue }
        if let str = value as? String { return str == "1" || str.lowercased() == "true" }
        return false
    }

    /// 包含跨进程调用，应在后台队列执行。
    static func snapshots(of targets: [Target]) -> [AppSnapshot] {
        targets.map { AppSnapshot(bundleID: $0.bundleID, pid: $0.pid, window: window(of: $0)) }
    }

    /// 针对单个运行中应用的即时快照查询，应在后台队列执行。
    static func snapshot(bundleID: String, pid: pid_t, current: AXRef?) -> AppSnapshot {
        AppSnapshot(bundleID: bundleID, pid: pid, window: window(of: Target(bundleID: bundleID, pid: pid, current: current)))
    }

    /// 按应用标识（并兜底匹配 Dock 显示名）同步系统 Dock 栏的通知角标。
    static func dockBadges(for apps: [HostedApp]) -> [String: DockBadge] {
        guard !apps.isEmpty, let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock"
        ).first else { return [:] }
        let ids = Set(apps.map(\.id))
        let idByName = Dictionary(apps.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        let lists = AX.elements(AX.application(dock.processIdentifier), kAXChildrenAttribute)
        var badges: [String: DockBadge] = [:]
        for item in lists.flatMap({ AX.elements($0, kAXChildrenAttribute) }) {
            guard let badge = HostedApp.parseBadge(AX.string(item, "AXStatusLabel")) else { continue }
            var matchedID: String?
            if let url = AX.value(item, kAXURLAttribute) as? URL,
               url.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
               let bundleID = Bundle(url: url)?.bundleIdentifier,
               ids.contains(bundleID) {
                matchedID = bundleID
            } else if let title = AX.string(item, kAXTitleAttribute), let fallbackID = idByName[title] {
                matchedID = fallbackID
            }
            if let matchedID { badges[matchedID] = badge }
        }
        return badges
    }

    private static func isResizable(_ element: AXUIElement) -> Bool {
        var resizable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &resizable) == .success
            && resizable.boolValue
    }

    /// 部分应用把可调整大小的主窗口标为对话框，排除模态提示和浮动工具窗。
    static func isHostable(_ element: AXUIElement) -> Bool {
        switch AX.string(element, kAXSubroleAttribute) {
        case kAXStandardWindowSubrole: return true
        case kAXDialogSubrole:
            return AX.bool(element, kAXMainAttribute) && !AX.bool(element, kAXModalAttribute)
                && AX.value(element, kAXMinimizeButtonAttribute) != nil && isResizable(element)
        default: return false
        }
    }

    /// 兜底识别无边框 Electron / Web 套壳主窗口：有主窗标记、非模态、可调尺寸且满足最小尺寸。
    private static func isFallbackHostable(_ element: AXUIElement) -> Bool {
        guard AX.string(element, kAXRoleAttribute) == kAXWindowRole,
              !AX.bool(element, kAXModalAttribute),
              AX.bool(element, kAXMainAttribute),
              isResizable(element),
              let frame = AX.frame(element) else { return false }
        return frame.width >= Metrics.minClient.width && frame.height >= Metrics.minClient.height
    }

    private static func window(of target: Target) -> AppWindow? {
        let app = AX.application(target.pid)
        let rawWindows = AX.elements(app, kAXWindowsAttribute)
        let standardWindows = rawWindows.filter(isHostable)
        let windows = standardWindows.isEmpty ? rawWindows.filter(isFallbackHostable) : standardWindows
        let main = AX.value(app, kAXMainWindowAttribute)
        let chosen = windows.first { element in target.current.map { CFEqual($0.element, element) } ?? false }
            ?? windows.first { element in main.map { CFEqual($0, element) } ?? false }
            ?? windows.first
            // 应用被隐藏时窗口列表为空，但之前取得的窗口仍可读写。
            ?? target.current?.element
        guard let element = chosen, let frame = AX.frame(element) else { return nil }
        // 固定尺寸的小窗无法容纳拼接布局，避免登录提示等窗口被反复放大。
        guard (frame.width >= Metrics.minClient.width && frame.height >= Metrics.minClient.height)
            || isResizable(element) else { return nil }
        AXUIElementSetMessagingTimeout(element, AX.timeout)
        return AppWindow(
            ref: AXRef(element: element),
            frame: frame,
            isMinimized: AX.bool(element, kAXMinimizedAttribute),
            isFullScreen: AX.bool(element, "AXFullScreen"),
            number: AX.windowID(element),
            minimizeButton: AX.element(element, kAXMinimizeButtonAttribute).map(AXRef.init),
            // 状态栏面板也会出现在 AXWindows 中，只有其他可托管窗口会与主窗口争用分组。
            isSingleStandardWindow: windows.count == 1 && CFEqual(windows[0], element)
                && AX.string(element, kAXSubroleAttribute) == kAXStandardWindowSubrole
        )
    }
}
