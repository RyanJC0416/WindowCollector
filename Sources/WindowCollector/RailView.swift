import AppKit
import WindowCollectorCore

/// 底板内所有视图的基类。点击时不让底板升到应用窗口上方。
class PlateView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}

/// 应用栏中的一格：图标按钮或应用。内容放在 `tile` 里，悬停时整体放大。
class RailCell: PlateView {
    /// 图标在系统模板里四周有留白，实际看到的图形约为这个大小。
    static let glyphSize: CGFloat = 35
    static let glyphRadius: CGFloat = 9

    var palette = Palette.light
    var onClick: (() -> Void)?
    /// 悬停时显示的名称。
    fileprivate var name: String { "" }
    fileprivate var onHover: ((RailCell, Bool) -> Void)?
    fileprivate let tile = CALayer()
    fileprivate var isHovering = false { didSet { if isHovering != oldValue { onHover?(self, isHovering); updateScale() } } }
    fileprivate var isPressed = false { didSet { if isPressed != oldValue { updateScale() } } }
    private var hoverArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // 拖动时的投影会超出格子。
        clipsToBounds = false
        tile.bounds = CGRect(x: 0, y: 0, width: 50, height: 50)
        layer?.addSublayer(tile)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 放大后仍然清晰所需的像素密度。
    fileprivate var contentScale: CGFloat { (window?.backingScaleFactor ?? 2) * Self.hoverScale }

    /// 按当前状态刷新 `tile` 里的内容，由子类实现。
    fileprivate func updateTile() {}

    fileprivate func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        withoutAnimation { tile.position = CGPoint(x: bounds.midX, y: bounds.midY) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        withoutAnimation(updateTile)
    }

    // MARK: - 悬停

    private static let hoverScale: CGFloat = 1.2

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    /// 按着鼠标时收不到进出事件，松开后重新核对。
    func syncHover() {
        guard let window else { return }
        isHovering = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func updateScale() {
        let scale: CGFloat
        if isPressed { scale = isHovering ? 1.06 : 0.94 }
        else { scale = isHovering ? Self.hoverScale : 1 }
        let transform = CATransform3DMakeScale(scale, scale, 1)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = tile.presentation()?.transform ?? tile.transform
            spring.toValue = transform
            spring.stiffness = 340
            spring.damping = 19
            spring.duration = spring.settlingDuration
            tile.add(spring, forKey: "hover")
        }
        withoutAnimation {
            tile.transform = transform
            updateTile()
        }
    }

    // MARK: - 点击

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// 侧栏自己的按钮。外形与应用图标同样大小、同样圆角。
final class IconCell: RailCell {
    private let symbol: String
    private let title: String
    fileprivate override var name: String { title }
    private let isDashed: Bool
    private let shape = CAShapeLayer()
    private let glyph = CALayer()

    init(symbol: String, title: String, isDashed: Bool = false) {
        self.symbol = symbol
        self.title = title
        self.isDashed = isDashed
        super.init(frame: .zero)
        setAccessibilityLabel(title)
        let inset = (tile.bounds.width - Self.glyphSize) / 2
        shape.path = CGPath(
            roundedRect: tile.bounds.insetBy(dx: inset, dy: inset),
            cornerWidth: Self.glyphRadius, cornerHeight: Self.glyphRadius, transform: nil
        )
        shape.lineWidth = 1.2
        shape.lineDashPattern = [4, 3]
        glyph.frame = tile.bounds
        glyph.contentsGravity = .center
        tile.addSublayer(shape)
        tile.addSublayer(glyph)
    }

    func apply(_ palette: Palette) {
        self.palette = palette
        withoutAnimation(updateTile)
    }

    fileprivate override func updateTile() {
        shape.contentsScale = contentScale
        shape.fillColor = isHovering ? palette.hover.cgColor : nil
        shape.strokeColor = isDashed ? palette.secondaryText.withAlphaComponent(0.6).cgColor : nil
        glyph.contentsScale = contentScale
        glyph.contents = NSImage.symbol(symbol, size: 15, color: palette.text.withAlphaComponent(0.85))?
            .layerContents(forContentsScale: contentScale)
    }
}

final class AppCell: RailCell {
    static let height: CGFloat = 60

    private(set) var app: HostedApp
    fileprivate override var name: String { app.name }
    var isActive = false
    var groupAccent = NSColor.hex(0x5B8CFF)
    var onBeginDrag: ((AppCell, CGPoint, CGPoint) -> Void)?
    var onDrag: ((AppCell, CGPoint) -> Void)?
    var onDrop: ((AppCell, CGPoint) -> Void)?
    var onCancelDrag: ((AppCell) -> Void)?
    var makeMenu: (() -> NSMenu)?
    private var icon: NSImage?
    private let iconLayer = CALayer()
    private let ring = CAShapeLayer()
    private let statusIndicator = CAShapeLayer()
    private let badge = CALayer()
    private var gesture = RailCellGesture()
    private var longPressWork: DispatchWorkItem?

    init(app: HostedApp) {
        self.app = app
        super.init(frame: .zero)
        iconLayer.frame = tile.bounds.insetBy(dx: 4, dy: 4)
        iconLayer.contentsGravity = .resizeAspect
        ring.path = CGPath(roundedRect: tile.bounds.insetBy(dx: 1, dy: 1), cornerWidth: 14, cornerHeight: 14, transform: nil)
        ring.fillColor = nil
        ring.lineWidth = 2
        badge.shadowColor = NSColor.black.cgColor
        badge.shadowOpacity = 0.34
        badge.shadowRadius = 2.6
        badge.shadowOffset = CGSize(width: 0, height: -1)
        tile.addSublayer(ring)
        tile.addSublayer(iconLayer)
        tile.addSublayer(statusIndicator)
        tile.addSublayer(badge)
    }

    func update(_ app: HostedApp, icon: NSImage, groupAccent: NSColor) {
        self.app = app
        self.icon = icon
        self.groupAccent = groupAccent
        let badgeDesc = app.dockBadge.map { "，\($0.accessibilityText)" } ?? ""
        setAccessibilityLabel("\(app.name)，\(app.runState.statusLabel)\(badgeDesc)")
        withoutAnimation(updateTile)
    }

    fileprivate override func updateTile() {
        iconLayer.contentsScale = contentScale
        iconLayer.contents = icon?.layerContents(forContentsScale: contentScale)
        // 未运行淡显，运行中/后台运行均全彩显示，区分更直观。
        iconLayer.opacity = app.runState.isRunning ? 1 : 0.38

        ring.contentsScale = contentScale
        ring.strokeColor = groupAccent.cgColor
        ring.isHidden = !isActive

        // 底部极简状态标识：当前活跃 = 亮绿小胶囊；后台运行 = Dock 风格小圆点；未运行 = 隐藏。
        statusIndicator.contentsScale = contentScale
        switch app.runState {
        case .stopped:
            statusIndicator.isHidden = true
        case .active:
            statusIndicator.isHidden = false
            let pill = CGRect(x: tile.bounds.midX - 6, y: tile.bounds.maxY - 2, width: 12, height: 3.5)
            statusIndicator.path = CGPath(roundedRect: pill, cornerWidth: 1.75, cornerHeight: 1.75, transform: nil)
            statusIndicator.fillColor = NSColor.hex(0x34C759).cgColor
        case .background:
            statusIndicator.isHidden = false
            let dot = CGRect(x: tile.bounds.midX - 2.25, y: tile.bounds.maxY - 2.5, width: 4.5, height: 4.5)
            statusIndicator.path = CGPath(ellipseIn: dot, transform: nil)
            let dotColor = palette.isDark
                ? NSColor.white.withAlphaComponent(0.62)
                : NSColor.black.withAlphaComponent(0.38)
            statusIndicator.fillColor = dotColor.cgColor
        }

        // 与 macOS Dock 保持一致的右上角通知红标 / 红点。
        guard let dockBadge = app.dockBadge else {
            badge.isHidden = true
            return
        }
        badge.isHidden = false
        let image = Self.badgeImage(dockBadge)
        badge.contentsScale = contentScale
        let originX = min(tile.bounds.width - image.size.width + 3, tile.bounds.width - 10)
        badge.frame = CGRect(origin: CGPoint(x: originX, y: -1), size: image.size)
        badge.contents = image.layerContents(forContentsScale: contentScale)
    }

    private static func badgeImage(_ badge: DockBadge) -> NSImage {
        switch badge {
        case .dot:
            return NSImage(size: NSSize(width: 11, height: 11), flipped: false) { rect in
                Palette.badge.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
        case .text(let text):
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
            let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let size = label.size()
            let height: CGFloat = 18
            let width = min(48, max(height, ceil(size.width) + 10))
            return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
                Palette.badge.setFill()
                NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
                let scale = min(1, (rect.width - 8) / max(size.width, 1))
                NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
                label.draw(at: CGPoint(x: rect.midX / scale - size.width / 2, y: rect.midY / scale - size.height / 2 + 0.3))
                return true
            }
        }
    }

    // MARK: - 点击与长按拖动

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.modifierFlags.contains(.control) {
            cancelGesture()
            return popUpMenu()
        }
        longPressWork?.cancel()
        longPressWork = nil
        let point = event.locationInWindow
        if gesture.mouseDown(at: point) == .armLongPress {
            isPressed = true
            let work = DispatchWorkItem { [weak self] in self?.fireLongPress() }
            longPressWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + RailCellGesture.longPressDelay, execute: work)
        }
    }

    private func fireLongPress() {
        longPressWork = nil
        guard let window, NSEvent.pressedMouseButtons & 1 != 0 else {
            _ = gesture.cancel()
            isPressed = false
            return
        }
        let current = window.mouseLocationOutsideOfEventStream
        if case .beginDrag(let origin) = gesture.longPressFired(currentPoint: current) {
            isPressed = false
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            onBeginDrag?(self, origin, current)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        switch gesture.mouseMoved(to: point) {
        case .updateDrag:
            onDrag?(self, point)
        case .cancelPress:
            longPressWork?.cancel()
            longPressWork = nil
            isPressed = false
        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        longPressWork?.cancel()
        longPressWork = nil
        isPressed = false
        let point = event.locationInWindow
        let inside = bounds.contains(convert(point, from: nil))
        switch gesture.mouseUp(insideCell: inside) {
        case .click:
            onClick?()
        case .drop:
            onDrop?(self, point)
        default:
            break
        }
    }

    func cancelGesture() {
        longPressWork?.cancel()
        longPressWork = nil
        isPressed = false
        if gesture.cancel() == .cancelDrag {
            onCancelDrag?(self)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelGesture()
        popUpMenu()
    }

    /// 菜单不挂在底板上弹出，否则系统会把底板提到应用窗口上方。
    private func popUpMenu() {
        onHover?(self, false)
        makeMenu?().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = makeMenu?() else { return false }
        return menu.popUp(positioning: nil, at: NSPoint(x: bounds.maxX, y: 0), in: self)
    }
}

/// 侧栏顶部的产品标识：平面图形加一行缝线，和下面可以点的应用区分开。
/// 不响应点击，和空白处一样可以拖动窗口。
private final class LogoView: PlateView {
    var palette = Palette.light { didSet { needsDisplay = true } }
    /// 用 swift run 直接运行时没有版本号。
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { version.map { "WindowCollector \($0)" } ?? "WindowCollector" }

    override func draw(_ dirtyRect: NSRect) {
        ProductMark.draw(
            in: NSRect(x: bounds.midX - 16, y: 2, width: 32, height: 32 / ProductMark.aspectRatio),
            shapes: palette.secondaryText.withAlphaComponent(0.42), stitches: palette.seam
        )
        drawSeam(at: 42)
    }

    /// 与应用列表之间的缝线，版本号缝在中间，两边各留两针。
    private func drawSeam(at y: CGFloat) {
        let stitch: CGFloat = 4.5
        var starts = (0..<4).map { bounds.midX - 17.25 + CGFloat($0) * 10 }
        if let version {
            let label = NSAttributedString(string: version, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium), .kern: 0.4,
                .foregroundColor: palette.secondaryText
            ])
            let size = label.size()
            label.draw(at: NSPoint(x: bounds.midX - size.width / 2 + 0.2, y: y - size.height / 2))
            // 版本号变长时从外侧开始减针。
            let edge = size.width / 2 + 4.5
            starts = [edge, edge + 8.5].filter { bounds.midX - $0 - stitch >= 4 }
                .flatMap { [bounds.midX + $0, bounds.midX - $0 - stitch] }
        }
        let seam = NSBezierPath()
        seam.lineWidth = 1.8
        seam.lineCapStyle = .round
        for x in starts {
            seam.move(to: NSPoint(x: x, y: y))
            seam.line(to: NSPoint(x: x + stitch, y: y))
        }
        palette.seam.setStroke()
        seam.stroke()
    }
}

@MainActor
protocol RailViewDelegate: AnyObject {
    func railShowApps()
    func railShowSettings()
    func railShowUpdate()
    func railShowGroups()
    func railShowGroupCreator()
    func railEditCurrentGroup()
    func railCycleGroup(delta: Int)
    func railCloseDetachedWindow()
}

extension RailViewDelegate {
    func railShowGroups() {}
    func railShowGroupCreator() {}
    func railEditCurrentGroup() {}
    func railCycleGroup(delta: Int) {}
    func railCloseDetachedWindow() {}
}

/// 发现新版本后出现在设置按钮上方。圆圈在更新时变成进度。
final class UpdateCell: RailCell {
    private var state = UpdateChecker.State.idle
    private let ring = CAShapeLayer()
    private let track = CAShapeLayer()
    private let glyph = CALayer()

    init() {
        super.init(frame: .zero)
        let circle = CGMutablePath()
        circle.addArc(
            center: CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), radius: 17,
            startAngle: -.pi / 2, endAngle: .pi * 3 / 2, clockwise: false
        )
        for layer in [track, ring] {
            layer.path = circle
            layer.fillColor = nil
            layer.lineWidth = 2
            layer.lineCap = .round
            tile.addSublayer(layer)
        }
        glyph.frame = tile.bounds
        glyph.contentsGravity = .center
        tile.addSublayer(glyph)
    }

    fileprivate override var name: String {
        switch state {
        case .available(let release): return "更新到 \(release.version)"
        case .installing(_, let percent): return "正在更新 \(percent)%"
        default: return ""
        }
    }

    func show(_ state: UpdateChecker.State, palette: Palette) {
        self.state = state
        self.palette = palette
        setAccessibilityLabel(name)
        withoutAnimation(updateTile)
    }

    fileprivate override func updateTile() {
        var progress: CGFloat?
        if case .installing(_, let percent) = state { progress = CGFloat(percent) / 100 }
        [track, ring].forEach { $0.contentsScale = contentScale }
        track.isHidden = progress == nil
        track.strokeColor = palette.separator.cgColor
        ring.strokeColor = palette.seam.cgColor
        ring.lineDashPattern = progress == nil ? [5, 4] : nil
        ring.strokeEnd = progress ?? 1
        ring.fillColor = isHovering && progress == nil ? palette.hover.cgColor : nil
        glyph.contentsScale = contentScale
        glyph.contents = NSImage.symbol("arrow.down", size: 15, color: palette.seam)?.layerContents(forContentsScale: contentScale)
    }
}

/// 拖入时让出的位置：缝线虚框和应用图标。
final class GhostCell: PlateView {
    private let frameLayer = CAShapeLayer()
    private let picture = CALayer()

    func show(_ icon: NSImage, palette: Palette) {
        wantsLayer = true
        if frameLayer.superlayer == nil { layer?.addSublayer(frameLayer); layer?.addSublayer(picture) }
        frameLayer.strokeColor = palette.seam.cgColor
        frameLayer.fillColor = palette.seam.withAlphaComponent(0.1).cgColor
        frameLayer.lineWidth = 1.6
        frameLayer.lineDashPattern = [5, 4]
        picture.contentsScale = 3
        picture.contents = icon.layerContents(forContentsScale: 3)
        picture.contentsGravity = .resizeAspect
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let box = CGRect(x: bounds.midX - 24, y: bounds.midY - 24, width: 48, height: 48)
        frameLayer.path = CGPath(roundedRect: box, cornerWidth: 13, cornerHeight: 13, transform: nil)
        picture.frame = box.insetBy(dx: 4, dy: 4)
        CATransaction.commit()
        guard picture.animation(forKey: "in") == nil else { return }
        let grow = CASpringAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.5
        grow.toValue = 1
        grow.stiffness = 320
        grow.damping = 17
        grow.duration = grow.settlingDuration
        picture.add(grow, forKey: "in")
    }
}

/// 侧栏显示的内容和它能发起的操作。真实窗口与练习窗口各有一份实现。
@MainActor
protocol RailSource: AnyObject {
    var apps: [HostedApp] { get }
    var activeID: String? { get }
    var isGrouping: Bool { get }
    var stageEnabled: Bool { get }
    var preferences: Preferences { get }
    var updates: UpdateChecker { get }
    var currentGroup: AppGroup { get }
    var isDetachedWindow: Bool { get }
    var canManageGroups: Bool { get }
    func icon(for app: HostedApp) -> NSImage
    func add(_ url: URL, opening: Bool)
    func activate(_ id: String)
    func move(_ id: String, to index: Int)
    func remove(_ id: String)
    func releaseToDesktop(_ id: String, at point: CGPoint)
    func hideApp(_ id: String)
    func quitApp(_ id: String, force: Bool)
    func reorderNow()
}

extension RailSource {
    func hideApp(_ id: String) {}
    func quitApp(_ id: String, force: Bool) {}
}

extension StitchController: RailSource {
    var isDetachedWindow: Bool { isDetached }
    var canManageGroups: Bool { true }
    func add(_ url: URL, opening: Bool) { add(url, dropped: nil, opening: opening, at: nil) }
}

/// 左侧应用栏。
final class RailView: PlateView {
    weak var delegate: RailViewDelegate?

    private let controller: RailSource
    private var palette = Palette.light
    private let scroll = NSScrollView()
    private let list = PlateView()
    private var cells: [AppCell] = []
    private var drag: Drag?
    private var springs: [ObjectIdentifier: Spring] = [:]
    private lazy var clock = FrameClock(view: self) { [weak self] in self?.advance(by: $0) }
    private let logo = LogoView()
    let groupBadge = GroupBadgeView()
    let add = IconCell(symbol: "plus", title: "添加应用", isDashed: true)
    private let settings = IconCell(symbol: "gearshape", title: "设置")
    let update = UpdateCell()

    init(controller: RailSource) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.documentView = list
        list.addSubview(add)
        [logo, groupBadge, scroll, update, settings].forEach(addSubview)
        [add, update, settings].forEach(showName)
        logo.isHidden = controller.canManageGroups
        groupBadge.isHidden = !controller.canManageGroups
        groupBadge.onClick = { [weak self] in self?.delegate?.railShowGroups() }
        groupBadge.onCycle = { [weak self] delta in self?.delegate?.railCycleGroup(delta: delta) }
        groupBadge.makeMenu = { [weak self] in self?.groupContextMenu() ?? NSMenu() }
        groupBadge.onHover = { [weak self] badge, isHovering in
            guard let self else { return }
            if isHovering, self.drag == nil, self.showsNames {
                self.nameTag.show("分组：\(badge.group.name)（滚轮切换）", for: badge, palette: self.palette)
            } else {
                self.nameTag.hide(for: badge)
            }
        }
        update.isHidden = true
        update.onClick = { [weak self] in self?.delegate?.railShowUpdate() }

        add.onClick = { [weak self] in self?.delegate?.railShowApps() }
        settings.onClick = { [weak self] in self?.delegate?.railShowSettings() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 列表里没有应用的区域也算空白处，可以拖动窗口。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return (hit is RailCell || hit is GroupBadgeView) ? hit : self
    }

    private func groupContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionItem("切换或拆分分组…") { [weak self] in self?.delegate?.railShowGroups() })
        menu.addItem(ActionItem("新建分组…") { [weak self] in self?.delegate?.railShowGroupCreator() })
        menu.addItem(ActionItem("编辑当前分组…") { [weak self] in self?.delegate?.railEditCurrentGroup() })
        if controller.isDetachedWindow {
            menu.addItem(.separator())
            menu.addItem(ActionItem("关闭此独立分组窗口") { [weak self] in self?.delegate?.railCloseDetachedWindow() })
        }
        return menu
    }

    override func scrollWheel(with event: NSEvent) { scroll.scrollWheel(with: event) }

    let nameTag = NameTag()
    /// 拖入引导期间由引导显示提示，不再显示名称。
    var showsNames = true { didSet { if !showsNames { nameTag.hide() } } }

    private func showName(_ cell: RailCell) {
        cell.onHover = { [weak self] cell, isHovering in
            guard let self else { return }
            if isHovering, self.drag == nil, self.showsNames { self.nameTag.show(cell.name, for: cell, palette: self.palette) }
            else { self.nameTag.hide(for: cell) }
        }
    }

    /// 指针是否在侧栏上。
    private(set) var isHovering = false { didSet { if isHovering != oldValue { onHoverChange?() } } }
    var onHoverChange: (() -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        superview?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) { superview?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { superview?.mouseUp(with: event) }

    func reload(palette: Palette) {
        self.palette = palette
        layer?.backgroundColor = palette.surface.cgColor
        layer?.cornerRadius = 28
        layer?.cornerCurve = .continuous
        reloadUpdate()
        [add, settings].forEach { $0.apply(palette) }
        logo.palette = palette
        groupBadge.palette = palette
        groupBadge.group = controller.currentGroup
        groupBadge.isDetachedWindow = controller.isDetachedWindow

        var reusable = Dictionary(uniqueKeysWithValues: cells.map { ($0.app.id, $0) })
        let known = cells.count
        let isShown = window?.isVisible == true && drag == nil && !clock.isRunning
        let groupAccent = NSColor.hex(controller.currentGroup.colorHex)
        cells = controller.apps.map { app in
            let cell = reusable.removeValue(forKey: app.id) ?? makeCell(app)
            cell.palette = palette
            if !controller.isGrouping { cell.isHidden = false }
            cell.isActive = app.id == controller.activeID
            cell.update(app, icon: controller.icon(for: app), groupAccent: groupAccent)
            return cell
        }
        reusable.values.forEach { $0.removeFromSuperview() }
        // 拖动途中列表有增减时，原来的位置计算不再成立。
        if let drag, drag.plan.count != cells.count || !cells.contains(where: { $0 === drag.cell }) {
            cancelActiveDrag()
        }
        if isShown, cells.count > known { makeRoom() }
        needsLayout = true
    }

    // MARK: - 新增应用

    /// 正从新增面板飞过来的应用，落下前先不显示。
    private var arriving: (id: String, url: URL)?

    /// 新应用直接出现在自己的位置，新增按钮由弹簧推开。
    private func makeRoom() {
        for (index, cell) in cells.enumerated() where cell.frame.minY == 0 {
            cell.setFrameOrigin(slot(index).origin)
            cell.tile.isHidden = cell.app.id == arriving?.id
        }
        clock.start()
    }

    /// 按钮中心的屏幕坐标。
    func center(of cell: RailCell) -> CGPoint {
        window?.convertPoint(toScreen: cell.convert(CGPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)) ?? .zero
    }

    func revealAddButton() { add.scrollToVisible(add.bounds) }

    /// 面板展开期间由面板画出按钮，悬停放大的虚线框不能从后面露出来。
    func setHidden(_ hidden: Bool, _ cell: RailCell) {
        cell.withoutAnimation { cell.tile.isHidden = hidden }
        if !hidden { cell.syncHover() }
    }

    private func reloadUpdate() {
        let isHidden = controller.updates.available == nil
        if update.isHidden != isHidden {
            update.isHidden = isHidden
            needsLayout = true
        }
        update.show(controller.updates.state, palette: palette)
        if !isHidden, update.isHovering, showsNames { nameTag.show(update.name, for: update, palette: palette) }
    }

    /// 加入应用并返回它在侧栏里的中心。
    func insert(_ bundleID: String, url: URL) -> CGPoint? {
        arriving = (bundleID, url)
        controller.add(url, opening: false)
        guard let index = cells.firstIndex(where: { $0.app.id == bundleID }) else {
            arriving = nil
            return nil
        }
        return screenPoint(CGPoint(x: slot(index).midX, y: slot(index).midY))
    }

    /// 图标落下后只显示图标，不再自动拉起/切换新加入的应用（练习引导保留原步骤推进）。
    func land() {
        guard let (id, url) = arriving else { return }
        arriving = nil
        if let cell = cells.first(where: { $0.app.id == id }) {
            cell.withoutAnimation { cell.tile.isHidden = false }
        }
        guard !controller.canManageGroups else { return }
        DispatchQueue.main.async { [controller] in
            guard controller.apps.contains(where: { $0.id == id }) else { return }
            controller.add(url, opening: true)
        }
    }

    private func screenPoint(_ point: CGPoint) -> CGPoint {
        window?.convertPoint(toScreen: list.convert(point, to: nil)) ?? .zero
    }

    private func makeCell(_ app: HostedApp) -> AppCell {
        let cell = AppCell(app: app)
        showName(cell)
        let id = app.id
        cell.onClick = { [weak self] in self?.controller.activate(id) }
        cell.makeMenu = { [weak self] in self?.menu(for: id) ?? NSMenu() }
        cell.onBeginDrag = { [weak self] cell, origin, current in self?.beginDrag(cell, origin: origin, current: current) }
        cell.onDrag = { [weak self] cell, point in self?.updateDrag(cell, locationInWindow: point) }
        cell.onDrop = { [weak self] cell, point in self?.dropDrag(cell, locationInWindow: point) }
        cell.onCancelDrag = { [weak self] _ in self?.cancelActiveDrag() }
        cell.setFrameSize(NSSize(width: bounds.width, height: AppCell.height))
        list.addSubview(cell)
        return cell
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let button: CGFloat = 52
        logo.frame = NSRect(x: 0, y: 14, width: width, height: 50)
        groupBadge.frame = NSRect(x: 0, y: 12, width: width, height: 56)
        settings.frame = NSRect(x: 0, y: bounds.height - button - 6, width: width, height: button)
        update.frame = settings.frame.offsetBy(dx: 0, dy: -button)
        let bottom = update.isHidden ? settings.frame.minY : update.frame.minY
        let top = (controller.canManageGroups ? groupBadge.frame.maxY : logo.frame.maxY) - 9
        scroll.frame = NSRect(x: 0, y: top, width: width, height: max(0, bottom - top - 4))
        layoutCells()
    }

    private func layoutCells() {
        // 移动过程中位置由弹簧决定。
        if !clock.isRunning {
            for (index, cell) in movable.enumerated() { cell.frame = slot(opened(index)) }
        }
        list.setFrameSize(NSSize(width: bounds.width, height: max(scroll.bounds.height, slot(cells.count + (gap == nil ? 0 : 1)).maxY + 4)))
    }

    private func slot(_ index: Int) -> NSRect {
        NSRect(x: 0, y: CGFloat(index) * AppCell.height + 15, width: bounds.width, height: AppCell.height)
    }

    // MARK: - 拖入

    /// 拖入的窗口将插入的位置。它后面的图标和新增按钮由弹簧推开一格。
    var gap: (index: Int, icon: NSImage)? {
        didSet {
            guard oldValue?.index != gap?.index else { return }
            if let gap {
                ghost.show(gap.icon, palette: palette)
                ghost.frame = slot(gap.index)
                if ghost.superview == nil { list.addSubview(ghost, positioned: .below, relativeTo: nil) }
            } else {
                ghost.removeFromSuperview()
            }
            layoutCells()
            clock.start()
        }
    }
    private let ghost = GhostCell()
    var gapAnchor: NSView? { gap == nil ? nil : ghost }
    private var landing: DropLanding?

    /// 与 `source` 停在同一个滚动位置，拖入引导盖上去时画面不变。
    func matchScroll(of source: RailView) { scroll(to: source.scroll.contentView.bounds.minY) }

    private func scroll(to offset: CGFloat, animated: Bool = false) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: offset))
        }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.2
            $0.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scroll.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: offset))
        }
    }

    private func opened(_ index: Int) -> Int { gap.map { index >= $0.index ? index + 1 : index } ?? index }

    /// 为拖入的窗口让出位置并返回序号。`y` 是侧栏内从上往下的位置，为空时合上空位。
    @discardableResult
    func open(at y: CGFloat?, icon: NSImage) -> Int? {
        guard let y else {
            landing = nil
            gap = nil
            return nil
        }
        var next = landing ?? DropLanding(
            count: cells.count, rowHeight: AppCell.height, lead: slot(0).minY,
            viewport: scroll.bounds.height, offset: scroll.contentView.bounds.minY
        )
        let offset = next.offset
        next.move(to: y - scroll.frame.minY)
        landing = next
        gap = (next.index, icon)
        if next.offset != offset { scroll(to: next.offset, animated: true) }
        return next.index
    }

    // MARK: - 拖动排序

    /// 正在拖动的应用。`grab` 是按下时指针相对图标中心的偏移，避免一开始拖就跳一下。
    private struct Drag {
        let cell: AppCell
        let plan: DragReorder
        let grab: CGPoint
        let preview: RailDragPreview
        var travel: CGFloat = 0
        var detaching = false
    }

    /// 从上到下参与移动的格子。新增按钮排在最后，只会被推开。
    var isDragging: Bool { drag != nil }
    /// 开始或结束拖动图标。
    var onDragChange: (() -> Void)?
    func cell(for id: String) -> RailCell? { cells.first { $0.app.id == id } }

    private var movable: [RailCell] { cells.filter { !$0.isHidden } + [add] }

    private func beginDrag(_ cell: AppCell, origin: CGPoint, current: CGPoint) {
        guard window != nil, drag == nil, !controller.isGrouping,
              let index = cells.firstIndex(where: { $0 === cell }) else { return }
        let start = list.convert(origin, from: nil)
        let grab = CGPoint(x: start.x - cell.frame.midX, y: start.y - cell.frame.midY)
        let preview = RailDragPreview(image: controller.icon(for: cell.app), palette: palette, stage: false)
        drag = Drag(cell: cell, plan: DragReorder(source: index, count: cells.count), grab: grab, preview: preview)
        cell.tile.isHidden = true
        nameTag.hide()
        onDragChange?()
        clock.start()
        updateDrag(cell, locationInWindow: current)
    }

    private func updateDrag(_ cell: AppCell, locationInWindow: CGPoint) {
        guard let window, var drag, drag.cell === cell else { return }
        let pointer = list.convert(locationInWindow, from: nil)
        drag.detaching = shouldDetach(locationInWindow)
        let start = slot(drag.plan.source).midY
        drag.travel = drag.plan.limited((pointer.y - drag.grab.y - start) / AppCell.height)
        let point = window.convertPoint(toScreen: locationInWindow)
        let center = CGPoint(x: point.x - drag.grab.x, y: point.y + drag.grab.y)
        let hint: String
        if !drag.detaching { hint = "" }
        else if cell.app.pid == nil { hint = "松开以移出侧栏" }
        else { hint = "松开以放到桌面" }
        drag.preview.move(to: center, hint: hint)
        self.drag = drag
    }

    private func shouldDetach(_ locationInWindow: CGPoint) -> Bool {
        DragReorder.detaches(pointerX: convert(locationInWindow, from: nil).x, railWidth: bounds.width)
    }

    private func dropDrag(_ cell: AppCell, locationInWindow: CGPoint) {
        guard let drag, drag.cell === cell else { return }
        self.drag = nil
        cell.tile.isHidden = false
        controller.reorderNow()
        if let window, shouldDetach(locationInWindow) {
            let point = window.convertPoint(toScreen: locationInWindow)
            drag.preview.finish(detaching: true, intoStrip: false)
            controller.releaseToDesktop(cell.app.id, at: point)
        } else {
            drag.preview.finish(detaching: false)
            let destination = drag.plan.destination(travel: drag.travel)
            if destination != drag.plan.source { controller.move(cell.app.id, to: destination) }
        }
        cells.forEach { $0.syncHover() }
        onDragChange?()
    }

    func cancelActiveDrag() {
        guard let drag else { return }
        self.drag = nil
        drag.cell.cancelGesture()
        drag.cell.tile.isHidden = false
        drag.preview.finish(detaching: false)
        finishMotion()
        controller.reorderNow()
        onDragChange?()
    }

    /// 被拖的图标紧跟指针，其余由弹簧带向各自的位置。
    private func advance(by time: TimeInterval) {
        let isSimplified = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var isResting = drag == nil
        for (index, cell) in movable.enumerated() {
            let place = drag.map { $0.plan.position(of: index, travel: $0.travel, detaching: $0.detaching) } ?? CGFloat(opened(index))
            let target = slot(0).minY + place * AppCell.height
            var spring = springs[ObjectIdentifier(cell)] ?? Spring(position: cell.frame.minY)
            if cell === drag?.cell {
                spring.velocity = 0
                spring.position = target
            } else if isSimplified {
                spring = Spring(position: slot(0).minY + place.rounded() * AppCell.height)
            } else {
                spring.advance(to: target, by: time)
                isResting = isResting && spring.isResting(at: target)
            }
            springs[ObjectIdentifier(cell)] = spring
            cell.setFrameOrigin(NSPoint(x: 0, y: spring.position))
        }
        if isResting { finishMotion() }
    }

    private func finishMotion() {
        clock.stop()
        springs = [:]
        drag = nil
        layoutCells()
        // 图标从静止的指针下移开时，系统不会补发离开事件。
        for cell in cells + [add] where cell.isHovering { cell.syncHover() }
    }

    // MARK: - 右键菜单

    private func menu(for id: String) -> NSMenu {
        let menu = NSMenu()
        guard let app = controller.apps.first(where: { $0.id == id }) else { return menu }

        // 顶部状态栏：清晰标示运行中 / 后台运行中 / 未运行。
        let statusItem = NSMenuItem(title: "\(app.name) · \(app.runState.statusLabel)", action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        switch app.runState {
        case .active:
            statusItem.image = NSImage.symbol("circle.fill", size: 8, color: NSColor.hex(0x34C759))
        case .background:
            statusItem.image = NSImage.symbol("circle.lefthalf.filled", size: 9, color: palette.secondaryText)
        case .stopped:
            statusItem.image = NSImage.symbol("circle", size: 8, color: palette.secondaryText.withAlphaComponent(0.6))
        }
        menu.addItem(statusItem)
        menu.addItem(.separator())

        switch app.runState {
        case .stopped:
            menu.addItem(ActionItem("启动应用") { [weak self] in self?.controller.activate(id) })
        case .active:
            menu.addItem(ActionItem("隐藏到后台") { [weak self] in self?.controller.hideApp(id) })
            addQuitItems(to: menu, id: id)
        case .background:
            menu.addItem(ActionItem("切换到此应用") { [weak self] in self?.controller.activate(id) })
            addQuitItems(to: menu, id: id)
        }

        menu.addItem(.separator())
        if controller.apps.first?.id != id {
            menu.addItem(ActionItem("移到首位") { [weak self] in self?.controller.move(id, to: 0) })
        }
        menu.addItem(ActionItem("从当前分组移除") { [weak self] in self?.controller.remove(id) })
        return menu
    }

    /// 常规“退出应用” + 按住 ⌥ Option 切换为“强制退出应用”（符合 macOS 原生菜单习惯）。
    private func addQuitItems(to menu: NSMenu, id: String) {
        menu.addItem(ActionItem("退出应用") { [weak self] in self?.controller.quitApp(id, force: false) })
        let forceQuit = ActionItem("强制退出应用") { [weak self] in self?.controller.quitApp(id, force: true) }
        forceQuit.isAlternate = true
        forceQuit.keyEquivalentModifierMask = [.option]
        menu.addItem(forceQuit)
    }
}

/// 用闭包响应的菜单项。
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", isOn: Bool = false, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        state = isOn ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
