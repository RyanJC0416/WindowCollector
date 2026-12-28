import AppKit
import WindowCollectorCore
import UniformTypeIdentifiers

/// 设置窗口，以及选择应用的系统窗口。
@MainActor
final class DialogPresenter: NSObject, NSWindowDelegate {
    private let coordinator: WorkspaceCoordinator
    private var window: NSWindow?
    private weak var openPanel: NSOpenPanel?
    private var settingsView: SettingsView?
    var isPresenting: Bool { window != nil || openPanel != nil }
    /// 从设置里重看开场引导。
    var onPractice: () -> Void = {}
    private var returnsFocus = true

    init(coordinator: WorkspaceCoordinator) {
        self.coordinator = coordinator
    }

    /// 用系统的文件选择窗口挑一个应用，适合不在常见应用程序目录里的应用。
    func chooseApp(into target: StitchController? = nil) {
        if let existing = openPanel, existing.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            existing.level = .floating
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.level = .floating
        openPanel = panel
        NSApp.activate(ignoringOtherApps: true)
        let destination = target ?? coordinator.activeController
        panel.begin { [weak self, coordinator] response in
            self?.openPanel = nil
            if response == .OK, let url = panel.url { destination?.add(url, opening: false) }
            coordinator.returnFocus()
        }
        // `NSOpenPanel.begin` 会重置默认层级，在启动后显式拉到浮动层并置前。
        panel.level = .floating
        panel.makeKeyAndOrderFront(nil)
    }

    func showSettings() {
        let view = SettingsView(coordinator: coordinator, onPractice: onPractice)
        present(view, title: "设置")
        settingsView = view
        reload()
    }

    func reload() {
        window?.appearance = coordinator.preferences.theme.appearance
        if let settingsView {
            window?.backgroundColor = Palette.current(coordinator.preferences.theme).backdrop
            settingsView.reload()
        }
    }

    func close(returningFocus: Bool = true) {
        returnsFocus = returningFocus
        window?.close()
        returnsFocus = true
    }

    /// 内容铺满整个窗口，标题栏只留下关闭按钮。
    private func present(_ content: NSView, title: String) {
        if let window {
            window.delegate = nil
            window.close()
        }
        settingsView = nil
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.level = .floating
        window.appearance = coordinator.preferences.theme.appearance
        window.delegate = self
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        // 空工具栏会让关闭按钮下移，正好落在分类栏里。
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        settingsView = nil
        if returnsFocus { coordinator.returnFocus() }
    }
}
