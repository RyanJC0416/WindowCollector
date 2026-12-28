import AppKit
import WindowCollectorCore

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let coordinator: WorkspaceCoordinator
    private let showSettings: () -> Void
    private var notice: NSPopover?

    init(coordinator: WorkspaceCoordinator, showSettings: @escaping () -> Void) {
        self.coordinator = coordinator
        self.showSettings = showSettings
        super.init()
        statusItem.button?.image = Self.icon
        statusItem.button?.toolTip = "WindowCollector"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    /// 侧栏可能被遮住或随应用隐藏，提示统一从菜单栏图标弹出。
    func showNotice(_ text: String) {
        guard let button = statusItem.button else { return }
        notice?.close()
        let label = NSTextField(labelWithString: text)
        let content = NSStackView(views: [label])
        content.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        let popover = NSPopover()
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = content
        popover.behavior = .transient
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        notice = popover
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak popover] in popover?.close() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(ActionItem("显示 WindowCollector") { [coordinator] in coordinator.showMain() })

        // 分组快捷子菜单
        let groupMenu = NSMenu()
        let activeController = coordinator.activeController
        let activeGroupID = activeController?.groupID
        let openElsewhere = activeController.map { coordinator.openGroupIDs(excluding: $0) } ?? []
        for group in coordinator.groups {
            let suffix = openElsewhere.contains(group.id) ? "（独立窗口）" : ""
            groupMenu.addItem(ActionItem("\(group.name)\(suffix)", isOn: group.id == activeGroupID) { [coordinator] in
                guard let target = coordinator.activeController else { return }
                coordinator.selectGroup(group.id, in: target)
            })
        }
        groupMenu.addItem(.separator())
        groupMenu.addItem(ActionItem("新建分组…") { [coordinator] in
            guard let host = coordinator.sessions.first(where: { $0.controller === coordinator.activeController })?.host else { return }
            host.showGroupPanel(initialMode: .create)
        })
        let groupItem = NSMenuItem(title: "分组", action: nil, keyEquivalent: "")
        groupItem.submenu = groupMenu
        menu.addItem(groupItem)

        menu.addItem(.separator())

        let themes = NSMenu()
        for theme in Theme.allCases {
            themes.addItem(ActionItem(theme.title, isOn: coordinator.preferences.theme == theme) { [coordinator] in
                coordinator.setTheme(theme)
            })
        }
        let themeItem = NSMenuItem(title: "外观", action: nil, keyEquivalent: "")
        themeItem.submenu = themes
        menu.addItem(themeItem)
        menu.addItem(ActionItem("设置…") { [showSettings] in showSettings() })
        if let release = coordinator.updates.available {
            menu.addItem(ActionItem("更新到 \(release.version) 并重启") { [coordinator] in coordinator.updates.install() })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("退出 WindowCollector") { NSApp.terminate(nil) })
    }

    /// 模板图像只有一种颜色，缝线在两块图形之间的空隙里显现。
    private static let icon: NSImage = {
        let mark = NSSize(width: 16, height: 16 / ProductMark.aspectRatio)
        let icon = NSImage(size: mark, flipped: false) { area in
            ProductMark.draw(in: area, shapes: .black, stitches: .black)
            return true
        }
        icon.isTemplate = true
        return icon
    }()
}
