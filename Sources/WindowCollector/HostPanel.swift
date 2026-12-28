import AppKit
import WindowCollectorCore

/// 底板窗口：左侧是侧栏，其余部分被应用窗口盖住。
final class HostPanel: NSPanel {
    /// 侧栏只用鼠标操作，键盘输入始终留给被拼接的应用。
    override var canBecomeKey: Bool { false }
    /// 右键不经过视图的延迟排序，底板会先跑到应用窗口上方，需要立刻排回去。
    var onRightMouseDown: (() -> Void)?
    /// 底板当前是否垫在应用窗口下面。欢迎页是独立窗口，不需要压低。
    var isBacking: () -> Bool = { false }
    /// 松开任意侧栏格子后，把底板排回当前应用窗口正下方。
    var onCellMouseUp: (() -> Void)?
    private var isPressingCell = false

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            NSApp.preventWindowOrdering()
            onRightMouseDown?()
            super.sendEvent(event)
            return
        }
        // 绝不将 level 降到 normal - 1：否则底板会掉到同屏 Excel/P4V 等其他普通窗口后面导致侧栏瞬间消失。
        // 依靠 PlateView.preventWindowOrdering() 与 BackplateView 常驻中心镂空保证既不闪盖当前应用、也不掉到别的应用后面。
        if event.type == .leftMouseDown, isBacking(),
           let hit = contentView?.hitTest(event.locationInWindow),
           hit is RailCell || hit is GroupBadgeView {
            isPressingCell = true
            super.sendEvent(event)
            return
        }
        if event.type == .leftMouseUp, isPressingCell {
            isPressingCell = false
            super.sendEvent(event)
            onCellMouseUp?()
            return
        }
        super.sendEvent(event)
    }

    /// 拼接时允许随应用移出屏幕，不让系统把底板拉回来。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class HostPanelController {
    let panel: HostPanel
    private let controller: StitchController
    private let plate: BackplateView
    let rail: RailView
    private let welcome: WelcomeView
    private var growth: GrowthPanel?
    private var serverOrigin: CGPoint?
    /// 首次显示欢迎页的位置，默认在屏幕中央。
    var startOrigin: CGPoint?

    init(controller: StitchController, actions: RailViewDelegate) {
        self.controller = controller
        rail = RailView(controller: controller)
        rail.delegate = actions
        welcome = WelcomeView(controller: controller, showApps: { [weak actions] in actions?.railShowApps() })
        plate = BackplateView(controller: controller)
        panel = HostPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "WindowCollector"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        // 台前调度按应用分组；允许加入其他应用的分组，底板才能和应用同时显示。
        panel.collectionBehavior = [.canJoinAllApplications, .fullScreenNone]
        panel.contentView = plate
        panel.onRightMouseDown = { [weak controller] in controller?.reorderNow() }
        panel.isBacking = { [weak controller] in controller?.mode == .stitched }
        panel.onCellMouseUp = { [weak controller] in controller?.reorderNow() }
        rail.onDragChange = { [weak self] in
            guard let self else { return }
            if self.rail.isDragging {
                self.controller.onEscape = { [weak self] in self?.rail.cancelActiveDrag() }
            } else if self.growth == nil {
                self.controller.onEscape = nil
            }
        }
        plate.addSubview(rail)
        plate.addSubview(welcome)
    }

    /// 彻底销毁本底板及其附属浮层（抽屉、悬停标签、拖拽预览），确保删除/关闭分组零残留。
    func teardown() {
        growth?.dismissImmediately()
        growth = nil
        rail.cancelActiveDrag()
        rail.nameTag.close()
        panel.onRightMouseDown = nil
        panel.onCellMouseUp = nil
        panel.isBacking = { false }
        panel.orderOut(nil)
    }

    func reload() {
        let palette = Palette.current(controller.preferences.theme)
        panel.appearance = controller.preferences.theme.appearance
        plate.palette = palette
        rail.reload(palette: palette)
        welcome.reload(palette: palette)
        layout()
    }

    /// 从新增按钮长出应用列表（支持搜索 `/Applications` 中的应用）。`chooseOther` 在用户要选择其他目录应用时调用。
    func showAddPanel(chooseOther: @escaping () -> Void) {
        rail.revealAddButton()
        present(from: rail.add) { [weak rail, weak controller, weak panel] onClose in
            guard let rail, let controller, let panel else {
                fatalError("HostPanelController deallocated while creating AddPanel")
            }
            let hostedIDs = controller.apps.map(\.id)
            return AddPanel(
                host: panel.frame,
                choices: AddPanel.candidates(excluding: hostedIDs),
                palette: .current(controller.preferences.theme),
                rail: AddPanel.Rail(
                    button: { [weak rail] in rail.map { $0.center(of: $0.add) } ?? .zero },
                    insert: { [weak rail] in rail?.insert($0, url: $1) },
                    land: { [weak rail] in rail?.land() }
                ),
                showsSearch: true,
                excludingForSearch: hostedIDs,
                onChooseOther: chooseOther,
                onClose: onClose
            )
        }
    }

    /// 从更新按钮长出新版本的说明。
    func showUpdate() {
        guard case .available(let release) = controller.updates.state else { return }
        present(from: rail.update) { [weak rail, weak controller, weak panel] onClose in
            guard let rail, let controller, let panel else {
                fatalError("HostPanelController deallocated while creating UpdateCard")
            }
            let palette = Palette.current(controller.preferences.theme)
            let card = UpdateCard(release: release, problem: controller.updates.problem, palette: palette)
            let opened = GrowthPanel(
                title: "更新", host: panel.frame, palette: palette, width: UpdateCard.width, content: card, showsPlus: false,
                button: { [weak rail] in rail.map { $0.center(of: $0.update) } ?? .zero }, onClose: onClose
            )
            card.onLater = { [weak opened] in opened?.close() }
            card.onInstall = { [weak opened, weak controller] in
                opened?.close()
                controller?.updates.install()
            }
            return opened
        }
    }

    enum GroupPanelMode { case list, create, editCurrent }

    /// 从顶部组徽章长出分组管理抽屉（切换、拖出独立窗口、新建/编辑/删除）。
    func showGroupPanel(initialMode: GroupPanelMode = .list) {
        guard let coordinator = controller.coordinator else { return }
        present(hiding: nil) { [weak rail, weak controller, weak panel, weak coordinator] onClose in
            guard let rail, let controller, let panel, let coordinator else {
                fatalError("HostPanelController deallocated while creating GroupPanel")
            }
            let opened = GroupPanel(
                host: panel.frame,
                groups: coordinator.groups,
                currentGroupID: controller.groupID,
                openElsewhereIDs: coordinator.openGroupIDs(excluding: controller),
                palette: .current(controller.preferences.theme),
                button: { [weak rail] in rail?.groupBadge.badgeCenterInScreen ?? .zero },
                actions: GroupPanel.Actions(
                    onSelect: { [weak coordinator, weak controller] id in
                        guard let coordinator, let controller else { return }
                        coordinator.selectGroup(id, in: controller)
                    },
                    onDetach: { [weak coordinator, weak controller] id, point in
                        guard let coordinator, let controller else { return }
                        coordinator.detachGroup(id, from: controller, at: point)
                    },
                    onCloseDetached: { [weak coordinator, weak controller] id in
                        coordinator?.closeDetachedGroup(id, switchInto: controller)
                    },
                    onCreate: { [weak coordinator, weak controller] name, symbol, color in
                        guard let coordinator, let controller else { return }
                        coordinator.createGroup(name: name, symbol: symbol, colorHex: color, in: controller)
                    },
                    onUpdate: { [weak coordinator] id, name, symbol, color in
                        coordinator?.updateGroup(id: id, name: name, symbol: symbol, colorHex: color)
                    },
                    onDelete: { [weak coordinator] id in
                        coordinator?.deleteGroup(id: id)
                    }
                ),
                onClose: onClose
            )
            switch initialMode {
            case .list: break
            case .create: opened.openCreator()
            case .editCurrent: opened.openEditorForCurrentGroup()
            }
            return opened
        }
    }

    private func present(from cell: RailCell, make: (_ onClose: @escaping () -> Void) -> GrowthPanel) {
        present(hiding: cell, make: make)
    }

    private func present(hiding cell: RailCell?, make: (_ onClose: @escaping () -> Void) -> GrowthPanel) {
        guard growth == nil, panel.isVisible, !controller.isGrouping else { return }
        rail.nameTag.hide()
        let opened = make { [weak self] in
            if let cell { self?.rail.setHidden(false, cell) }
            else { self?.rail.groupBadge.alphaValue = 1 }
            self?.growth = nil
            self?.controller.onEscape = nil
            // 若是按 Esc/× 取消搜索或分组面板且本应用仍处前台，顺手把焦点还给当前拼接的应用；
            // 若此时已弹出设置窗或系统文件选择框（NSOpenPanel），绝不回切焦点盖住弹窗。
            if NSApp.isActive {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.growth == nil, NSApp.isActive else { return }
                    let hasOtherDialog = NSApp.windows.contains { win in
                        win.isVisible && (win is NSOpenPanel || win.level == .floating || win.level == .modalPanel)
                    }
                    guard !hasOtherDialog else { return }
                    self.controller.returnFocus()
                }
            }
        }
        growth = opened
        controller.onEscape = { [weak opened] in opened?.close() }
        opened.open()
        if let cell { rail.setHidden(true, cell) }
        else { rail.groupBadge.alphaValue = 0 }
    }

    /// 拼接态下始终将应用窗口所在区域镂空，即便系统短暂重排窗口层级也绝不会闪盖目标应用。
    private func updateOpening() {
        plate.opening = controller.mode == .stitched ? welcome.frame.insetBy(dx: 2, dy: 2) : nil
    }

    /// 坐标从主屏左上角起算。平移时直接更新底板，调整大小时交给 AppKit 重新布局。
    func apply(mode: HostMode, frame: CGRect?, dragging: Bool) {
        if mode == .stitched, dragging, let frame, panel.isVisible, frame.size == panel.frame.size,
           WindowMotion.moveHost(panel, to: frame.origin) {
            if serverOrigin == nil {
                growth?.hostChanged(to: nil)
                rail.nameTag.hostChanged(to: nil)
            }
            serverOrigin = frame.origin
            return
        }
        welcome.isHidden = mode != .standalone
        defer {
            serverOrigin = nil
            growth?.hostChanged(to: panel.isVisible ? panel.frame : nil)
            rail.nameTag.hostChanged(to: panel.isVisible ? panel.frame : nil)
            updateOpening()
        }
        switch mode {
        case .hidden:
            panel.orderOut(nil)
        case .stitched:
            guard let target = frame else { return }
            let frame = Screens.toAppKit(target)
            // 拖回起点或切换到同位置的窗口时，AppKit 的缓存可能与目标相同，仍需复位底板。
            if let serverOrigin, serverOrigin != target.origin, panel.frame == frame {
                _ = WindowMotion.moveHost(panel, to: target.origin)
            }
            if panel.frame != frame {
                let isResized = panel.frame.size != frame.size
                panel.setFrame(frame, display: false)
                if isResized {
                    layout()
                    plate.needsDisplay = true
                }
            }
        case .standalone:
            panel.level = .normal
            let size = NSSize(
                width: Metrics.railWidth + Metrics.standaloneContentSize.width,
                height: Metrics.standaloneContentSize.height
            )
            let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let origin = panel.isVisible
                ? NSPoint(x: panel.frame.minX, y: panel.frame.maxY - size.height)
                : startOrigin ?? NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
            startOrigin = nil
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
            layout()
            panel.orderFrontRegardless()
        }
    }

    /// 始终允许底板跟随当前应用窗口，不依赖台前调度分组。
    func setGrouped(_ grouped: Bool) {
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllApplications, .fullScreenNone]
        if controller.mode == .stitched { behavior.insert(.transient) }
        if panel.collectionBehavior != behavior { panel.collectionBehavior = behavior }
    }

    func order(below windowNumber: Int) {
        // 应用可能在另一个桌面空间：先移出再排序，底板才会出现在当前空间。
        if panel.isVisible, !panel.isOnActiveSpace { panel.orderOut(nil) }
        if panel.level != .normal { panel.level = .normal }
        panel.order(.below, relativeTo: windowNumber)
    }

    private func layout() {
        let margin = Metrics.margin
        let railWidth = Metrics.railWidth
        let size = plate.bounds.size
        rail.frame = NSRect(x: margin, y: margin, width: railWidth - margin * 2, height: size.height - margin * 2)
        welcome.frame = NSRect(x: railWidth, y: margin, width: size.width - railWidth - margin, height: size.height - margin * 2)
        updateOpening()
        rail.needsLayout = true
        welcome.needsLayout = true
    }
}

/// 底板背景。拖动空白处可连同应用一起移动。
final class BackplateView: PlateView {
    var palette = Palette.light { didSet { needsDisplay = true } }
    private let controller: StitchController
    private var grabOffset: NSPoint?
    private var pressScreen: NSPoint?
    private var isDraggingHost = false

    init(controller: StitchController) {
        self.controller = controller
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 挖空的区域，透过它能看到并直接点击后面的目标应用窗口。
    var opening: NSRect? { didSet { if opening != oldValue { updateMask() } } }

    override func layout() {
        super.layout()
        if opening != nil { updateMask() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let opening, opening.contains(convert(point, from: superview)) { return nil }
        return super.hitTest(point)
    }

    private func updateMask() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.mask = opening.map { rect in
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRoundedRect(in: rect, cornerWidth: 14, cornerHeight: 14)
            let mask = CAShapeLayer()
            mask.path = path
            mask.fillRule = .evenOdd
            return mask
        }
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: Metrics.hostRadius, yRadius: Metrics.hostRadius)
        palette.backdrop.setFill()
        path.fill()
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        // 仅在真正移动超过 3pt 时才开始拖动窗口，避免单击空白处卡住拖动状态。
        grabOffset = event.locationInWindow
        pressScreen = NSEvent.mouseLocation
        isDraggingHost = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grabOffset else { return }
        let mouse = NSEvent.mouseLocation
        if !isDraggingHost {
            guard let pressScreen, hypot(mouse.x - pressScreen.x, mouse.y - pressScreen.y) > 3 else { return }
            isDraggingHost = true
            if controller.mode == .stitched { controller.beginHostDrag() }
        }
        let origin = NSPoint(x: mouse.x - grabOffset.x, y: mouse.y - grabOffset.y)
        if controller.mode == .stitched {
            controller.dragHost(toAppKit: NSRect(origin: origin, size: window.frame.size))
        } else {
            window.setFrameOrigin(origin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        grabOffset = nil
        pressScreen = nil
        if isDraggingHost {
            isDraggingHost = false
            controller.endHostDrag()
        }
    }
}

/// 没有可拼接窗口时的引导内容。
final class WelcomeView: PlateView {
    private let controller: StitchController
    private let showApps: () -> Void
    private let icon = NSImageView()
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let stack = NSStackView()

    init(controller: StitchController, showApps: @escaping () -> Void) {
        self.controller = controller
        self.showApps = showApps
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        detail.font = .systemFont(ofSize: 13)
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 340
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.target = self
        button.action = #selector(primaryAction)
        stack.orientation = .vertical
        stack.spacing = 14
        [icon, heading, detail, button].forEach(stack.addArrangedSubview)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 340)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { superview?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { superview?.mouseUp(with: event) }

    func reload(palette: Palette) {
        layer?.backgroundColor = palette.surface.cgColor
        heading.textColor = palette.text
        detail.textColor = palette.secondaryText
        let symbol: String
        button.isHidden = controller.isGrouping
        if controller.isGrouping {
            symbol = "squares.leading.rectangle"
            heading.stringValue = "正在整理窗口"
            detail.stringValue = "正在更新台前调度分组。"
        } else if !controller.isTrusted {
            symbol = "hand.raised"
            heading.stringValue = "需要辅助功能权限"
            detail.stringValue = "WindowCollector 用它移动和切换你加入的应用窗口。不读取窗口里的内容，也不需要屏幕录制权限。授权后会自动继续。"
            button.title = "打开系统设置"
        } else if controller.apps.isEmpty {
            symbol = controller.currentGroup.symbol
            heading.stringValue = "「\(controller.currentGroup.name)」还没有应用"
            detail.stringValue = "点击下方或左侧「+」加入应用，切换后窗口位置和大小自动对齐。点侧栏顶部徽章可以新建或切换其他分组。"
            button.title = "添加应用"
        } else {
            symbol = controller.currentGroup.symbol
            heading.stringValue = "「\(controller.currentGroup.name)」暂无运行中的窗口"
            detail.stringValue = "点击左侧任意应用图标即可直接启动并切换过来，或点「+」继续加入新应用。"
            button.title = "添加应用"
        }
        icon.image = .symbol(symbol, size: 34, color: palette.accent)
    }

    @objc private func primaryAction() {
        guard !controller.isTrusted else { return showApps() }
        AX.openTrustSettings()
    }
}
