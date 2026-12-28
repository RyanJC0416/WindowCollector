import AppKit
import WindowCollectorCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var coordinator = WorkspaceCoordinator(file: Self.preferencesFile)
    private lazy var dialogs = DialogPresenter(coordinator: coordinator)
    private var statusBar: StatusBarController?
    /// 开场引导进行期间不为空。
    private var practice: PracticeController?
    /// 需要一直保留的监听：系统外观与终止信号。
    private var watchers: [Any] = []

    /// `WINDOWCOLLECTOR_CONFIG` 供开发测试使用，避免改写真实配置。
    private static var preferencesFile: PreferencesFile {
        let override = ProcessInfo.processInfo.environment["WINDOWCOLLECTOR_CONFIG"].map { URL(fileURLWithPath: $0) }
        return PreferencesFile(url: override ?? .applicationSupportDirectory.appending(path: "WindowCollector/WindowCollector.json"))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMainMenu()
        coordinator.onChange = { [weak self] in
            guard let self else { return }
            self.practice?.update(self.coordinator.preferences)
            self.dialogs.reload()
        }
        coordinator.onNotice = { [weak self] text in
            self?.statusBar?.showNotice(text)
        }
        coordinator.onShowSettings = { [weak self] in
            self?.showSettings()
        }
        coordinator.onChooseApp = { [weak self] controller in
            self?.dialogs.chooseApp(into: controller)
        }
        dialogs.onPractice = { [weak self] in self?.replayPractice() }
        watchers.append(NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.coordinator.notifyAllChanged() }
        })
        // Ctrl-C 或 `kill` 也走正常退出，保证恢复被隐藏的窗口。
        watchers += [SIGINT, SIGTERM].map(Self.quit(on:))
        if coordinator.isFirstRun { introduce() } else { begin() }
    }

    private func begin(startOrigin: CGPoint? = nil) {
        statusBar = StatusBarController(coordinator: coordinator) { [weak self] in self?.showSettings() }
        coordinator.startPrimary(startOrigin: startOrigin)
    }

    private func showSettings() {
        if practice == nil { dialogs.showSettings() }
    }

    // MARK: - 开场引导

    /// 首次打开先练习，结束后才开始管理真实窗口。中途退出时，下次重新开始。
    private func introduce() {
        let needsTrust = !AX.isTrusted
        let practice = PracticeController(
            preferences: coordinator.preferences, isReplay: false,
            ending: (needsTrust ? "打开权限，开始使用" : "开始使用", { [weak self] in
                guard let self, let practice = self.practice else { return }
                self.practice = nil
                self.coordinator.finishFirstRun()
                let origin = practice.panel.frame.origin
                self.begin(startOrigin: origin)
                practice.close()
                if needsTrust { AX.openTrustSettings() }
            })
        )
        self.practice = practice
        NSApp.activate(ignoringOtherApps: true)
        practice.start()
    }

    private func replayPractice() {
        guard practice == nil else { return }
        dialogs.close(returningFocus: false)
        let practice = PracticeController(
            preferences: coordinator.preferences, isReplay: true,
            ending: ("完成", { [weak self] in
                guard let self, let practice = self.practice else { return }
                self.practice = nil
                practice.close()
                self.coordinator.returnFocus()
            })
        )
        self.practice = practice
        NSApp.activate(ignoringOtherApps: true)
        practice.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let practice { return practice.showWindow() }
        coordinator.reorderAll()
    }

    func applicationDidResignActive(_ notification: Notification) { practice?.showHint() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let practice { practice.showWindow() } else if !dialogs.isPresenting { coordinator.showMain() }
        return false
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        practice?.screensChanged()
        coordinator.screensChanged()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard statusBar != nil else { return }
        coordinator.shutdown()
    }

    private static func quit(on number: Int32) -> Any {
        signal(number, SIG_IGN)
        let watcher = DispatchSource.makeSignalSource(signal: number, queue: .main)
        watcher.setEventHandler { NSApp.terminate(nil) }
        watcher.activate()
        return watcher
    }

    /// 没有编辑菜单时，文本框无法使用复制、粘贴等快捷键。
    private func makeMainMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(ActionItem("设置…", key: ",") { [weak self] in self?.showSettings() })
        app.addItem(.separator())
        app.addItem(withTitle: "退出 WindowCollector", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let main = NSMenu()
        for submenu in [app, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }
}
