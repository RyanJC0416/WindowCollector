import AppKit
import WindowCollectorCore

/// 侧栏顶部的当前分组徽章：替代原静态 Logo，支持点击展开分组抽屉、滚轮快切分组、右键管理。
@MainActor
final class GroupBadgeView: PlateView {
    var palette = Palette.light { didSet { needsDisplay = true } }
    var group: AppGroup = .defaultGroup {
        didSet {
            if group != oldValue {
                setAccessibilityLabel("分组：\(group.name)")
                needsDisplay = true
            }
        }
    }
    var isDetachedWindow = false { didSet { if isDetachedWindow != oldValue { needsDisplay = true } } }
    var onClick: (() -> Void)?
    var onCycle: ((Int) -> Void)?
    var makeMenu: (() -> NSMenu)?
    var onHover: ((GroupBadgeView, Bool) -> Void)?

    private var isHovering = false {
        didSet {
            if isHovering != oldValue {
                onHover?(self, isHovering)
                needsDisplay = true
            }
        }
    }
    private var isPressed = false { didSet { if isPressed != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?
    private var lastWheelCycle: TimeInterval = 0
    private var wheelAccumulator: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var badgeCenterInScreen: CGPoint {
        window?.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: 20), to: nil)) ?? .zero
    }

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
        if event.modifierFlags.contains(.control) { return popUpMenu() }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        if wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) { popUpMenu() }

    private func popUpMenu() {
        onHover?(self, false)
        makeMenu?().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    override func scrollWheel(with event: NSEvent) {
        // 忽略惯性滑行阶段，保证一次拨动只切一个分组。
        guard event.momentumPhase.isEmpty else { return }
        if event.phase == .ended || event.phase == .cancelled {
            wheelAccumulator = 0
            return
        }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        guard abs(delta) > 0.5 else { return }
        let now = CACurrentMediaTime()
        if now - lastWheelCycle < 0.24 { return }
        if event.hasPreciseScrollingDeltas {
            wheelAccumulator += delta
            guard abs(wheelAccumulator) >= 18 else { return }
            let step = wheelAccumulator > 0 ? -1 : 1
            wheelAccumulator = 0
            lastWheelCycle = now
            onCycle?(step)
        } else {
            lastWheelCycle = now
            onCycle?(delta > 0 ? -1 : 1)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.hex(group.colorHex)
        let pill = NSRect(x: bounds.midX - 23, y: 2, width: 46, height: 32)
        let fillAlpha: CGFloat = isPressed ? 0.34 : (isHovering ? 0.26 : 0.16)
        accent.withAlphaComponent(fillAlpha).setFill()
        let path = NSBezierPath(roundedRect: pill, xRadius: 10, yRadius: 10)
        path.fill()

        accent.withAlphaComponent(isHovering ? 0.65 : 0.35).setStroke()
        path.lineWidth = 1.1
        path.stroke()

        NSImage.symbol(group.symbol, size: 15, color: accent)?.drawCentered(in: pill)

        // 独立并排组窗口右上角给一个柔和圆点标识。
        if isDetachedWindow {
            accent.setFill()
            NSBezierPath(ovalIn: NSRect(x: pill.maxX - 7, y: pill.minY + 3, width: 5, height: 5)).fill()
        }

        // 组名居中显示在缝线正中，两侧各留两针呼应整体缝线语言。
        drawSeam(at: 46, accent: accent)
    }

    private func drawSeam(at y: CGFloat, accent: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = .center
        let text = NSAttributedString(string: group.name, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: isHovering ? palette.text : palette.secondaryText,
            .paragraphStyle: style
        ])
        let maxTextWidth = bounds.width - 14
        let size = NSSize(width: min(ceil(text.size().width), maxTextWidth), height: ceil(text.size().height))
        let textRect = NSRect(x: bounds.midX - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height)
        text.draw(in: textRect)

        let stitch: CGFloat = 4
        let edge = size.width / 2 + 4
        let starts = [edge, edge + 7.5]
            .filter { bounds.midX - $0 - stitch >= 3 }
            .flatMap { [bounds.midX + $0, bounds.midX - $0 - stitch] }
        let seam = NSBezierPath()
        seam.lineWidth = 1.6
        seam.lineCapStyle = .round
        for x in starts {
            seam.move(to: NSPoint(x: x, y: y))
            seam.line(to: NSPoint(x: x + stitch, y: y))
        }
        accent.withAlphaComponent(0.85).setStroke()
        seam.stroke()
    }
}

/// 从分组抽屉拖出某分组到桌面时的悬浮卡片预览。
@MainActor
private final class GroupDragPreview {
    private let view = NSView()
    private lazy var panel = DragPanel(view: view)
    private let card = NSView()
    private let badge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")

    init(group: AppGroup, palette: Palette) {
        let size = NSSize(width: 214, height: 60)
        panel.setContentSize(size)
        view.frame = NSRect(origin: .zero, size: size)
        card.frame = view.bounds.insetBy(dx: 6, dy: 4)
        card.wantsLayer = true
        card.layer?.backgroundColor = palette.popup.cgColor
        card.layer?.cornerRadius = 13
        card.layer?.borderWidth = 1.2
        let accent = NSColor.hex(group.colorHex)
        card.layer?.borderColor = accent.withAlphaComponent(0.6).cgColor
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = palette.isDark ? 0.5 : 0.2
        card.layer?.shadowRadius = 10
        card.layer?.shadowOffset = CGSize(width: 0, height: -3)

        badge.frame = NSRect(x: 10, y: 11, width: 30, height: 30)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 8
        badge.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
        iconView.frame = badge.bounds
        iconView.image = .symbol(group.symbol, size: 14, color: accent)
        iconView.imageScaling = .scaleNone
        badge.addSubview(iconView)

        titleLabel.stringValue = group.name
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = palette.text
        titleLabel.frame = NSRect(x: 48, y: 26, width: 146, height: 17)

        hintLabel.stringValue = "拖到桌面独立打开"
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = palette.secondaryText
        hintLabel.frame = NSRect(x: 48, y: 9, width: 146, height: 15)

        [badge, titleLabel, hintLabel].forEach(card.addSubview)
        view.addSubview(card)
    }

    func move(to screenPoint: CGPoint, willDetach: Bool) {
        let origin = CGPoint(x: screenPoint.x - panel.frame.width / 2, y: screenPoint.y - panel.frame.height / 2)
        panel.setFrameOrigin(origin)
        hintLabel.stringValue = willDetach ? "松开以独立窗口打开" : "拖出面板以独立打开"
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func finish() {
        panel.orderOut(nil)
    }
}

/// 顶部分组徽章长出的分组抽屉：选组切换、拖出拆成独立窗口、内联新建/编辑/删除分组。
@MainActor
final class GroupPanel: GrowthPanel {
    struct Actions {
        let onSelect: (String) -> Void
        let onDetach: (String, CGPoint?) -> Void
        let onCloseDetached: (String) -> Void
        let onCreate: (String, String, Int) -> Void
        let onUpdate: (String, String, String, Int) -> Void
        let onDelete: (String) -> Void
    }

    private let contentList: GroupListView

    init(
        host: NSRect,
        groups: [AppGroup],
        currentGroupID: String,
        openElsewhereIDs: Set<String>,
        palette: Palette,
        button: @escaping () -> CGPoint,
        actions: Actions,
        onClose: @escaping () -> Void
    ) {
        let list = GroupListView(
            groups: groups,
            currentGroupID: currentGroupID,
            openElsewhereIDs: openElsewhereIDs,
            palette: palette
        )
        self.contentList = list
        super.init(
            title: "应用分组",
            host: host,
            palette: palette,
            width: 274,
            content: list,
            showsPlus: false,
            acceptsKey: true,
            maxHeight: 460,
            button: button,
            onClose: onClose
        )
        list.onSelect = { [weak self] id in
            self?.close()
            actions.onSelect(id)
        }
        list.onDetach = { [weak self] id, point in
            self?.close()
            actions.onDetach(id, point)
        }
        list.onCloseDetached = { [weak self] id in
            self?.dismissImmediately()
            actions.onCloseDetached(id)
        }
        list.onCreate = { [weak self] name, symbol, color in
            self?.close()
            actions.onCreate(name, symbol, color)
        }
        list.onUpdate = { [weak self] id, name, symbol, color in
            self?.close()
            actions.onUpdate(id, name, symbol, color)
        }
        list.onDelete = { [weak self] id in
            self?.dismissImmediately()
            actions.onDelete(id)
        }
        list.onCancel = { [weak self] in self?.close() }
    }

    override func willClose() {
        contentList.cancelActiveDrag()
    }

    func openEditorForCurrentGroup() {
        contentList.beginEditingCurrent()
    }

    func openCreator() {
        contentList.beginCreating()
    }
}

/// 分组抽屉内部视图：支持「分组列表」与「内联新建/编辑」两种视图平滑切换。
@MainActor
private final class GroupListView: NSView, GrowthContent, NSTextFieldDelegate {
    private enum Mode {
        case list
        case edit(editingID: String?)
    }

    private static let padding: CGFloat = 10
    private static let rowHeight: CGFloat = 48
    private static let headerHeight: CGFloat = 40
    private static let footerHeight: CGFloat = 30

    var isEnabled = true
    var onSelect: ((String) -> Void)?
    var onDetach: ((String, CGPoint?) -> Void)?
    var onCloseDetached: ((String) -> Void)?
    var onCreate: ((String, String, Int) -> Void)?
    var onUpdate: ((String, String, String, Int) -> Void)?
    var onDelete: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let palette: Palette
    private let groups: [AppGroup]
    private let currentGroupID: String
    private let openElsewhereIDs: Set<String>
    private var mode: Mode = .list

    // 列表模式控件
    private let headerTitle = NSTextField(labelWithString: "应用分组")
    private var newButton: PillButton!
    private let headerLine = NSView()
    private let scroll = NSScrollView()
    private let listDoc = GroupFlippedView()
    private let footerHint = NSTextField(labelWithString: "拖出分组到桌面或副屏可独立并排运行")
    private var rowViews: [GroupRowView] = []
    private var activePreview: GroupDragPreview?

    // 内联编辑模式控件
    private let editorContainer = GroupFlippedView()
    private let editorHeading = NSTextField(labelWithString: "")
    private let nameBox = NSView()
    private let nameField = NSTextField()
    private var symbolButtons: [SymbolPickButton] = []
    private var colorButtons: [ColorPickButton] = []
    private var cancelEditButton: PillButton!
    private var confirmEditButton: PillButton!
    private var selectedSymbol = AppGroup.presetSymbols[0].symbol
    private var selectedColor = AppGroup.presetColors[0]

    var preferredHeight: CGFloat {
        let listHeight = Self.headerHeight + CGFloat(max(groups.count, 3)) * Self.rowHeight + Self.footerHeight + Self.padding
        return max(listHeight, 276)
    }

    init(groups: [AppGroup], currentGroupID: String, openElsewhereIDs: Set<String>, palette: Palette) {
        self.groups = groups
        self.currentGroupID = currentGroupID
        self.openElsewhereIDs = openElsewhereIDs
        self.palette = palette
        super.init(frame: .zero)

        headerTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        headerTitle.textColor = palette.text
        newButton = PillButton("+ 新建", style: .secondary, palette: palette) { [weak self] in self?.beginCreating() }
        headerLine.wantsLayer = true
        headerLine.layer?.backgroundColor = palette.separator.cgColor

        scroll.documentView = listDoc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        footerHint.font = .systemFont(ofSize: 11)
        footerHint.textColor = palette.secondaryText
        footerHint.alignment = .center

        [headerTitle, newButton, headerLine, scroll, footerHint, editorContainer].forEach(addSubview)
        buildRows()
        buildEditor()
        applyMode()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func focusSearchIfNeeded() {
        if case .edit = mode {
            focusNameField()
        }
    }

    func cancelActiveDrag() {
        let preview = activePreview
        activePreview = nil
        preview?.finish()
    }

    func beginCreating() {
        guard isEnabled else { return }
        let usedColors = Set(groups.map(\.colorHex))
        selectedColor = AppGroup.presetColors.first { !usedColors.contains($0) }
            ?? AppGroup.presetColors[groups.count % AppGroup.presetColors.count]
        selectedSymbol = AppGroup.presetSymbols[groups.count % AppGroup.presetSymbols.count].symbol
        nameField.stringValue = ""
        editorHeading.stringValue = "新建分组"
        confirmEditButton.title = "创建"
        mode = .edit(editingID: nil)
        applyMode()
        focusNameField()
    }

    func beginEditingCurrent() {
        guard let current = groups.first(where: { $0.id == currentGroupID }) else { return }
        beginEditing(current)
    }

    private func beginEditing(_ group: AppGroup) {
        selectedSymbol = group.symbol
        selectedColor = group.colorHex
        nameField.stringValue = group.name
        editorHeading.stringValue = "编辑分组"
        confirmEditButton.title = "保存"
        mode = .edit(editingID: group.id)
        applyMode()
        focusNameField()
    }

    private func focusNameField() {
        guard let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.isVisible else { return }
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self.nameField)
        }
    }

    private func buildRows() {
        listDoc.subviews.forEach { $0.removeFromSuperview() }
        rowViews = groups.map { group in
            let isCurrent = group.id == currentGroupID
            let isElsewhere = openElsewhereIDs.contains(group.id)
            let canDetach = !isElsewhere && (!isCurrent || groups.count > openElsewhereIDs.count + 1)
            let row = GroupRowView(
                group: group,
                isCurrent: isCurrent,
                isOpenElsewhere: isElsewhere,
                canDetach: canDetach,
                canDelete: groups.count > 1,
                palette: palette
            )
            row.onSelect = { [weak self] in
                guard let self, self.isEnabled else { return }
                self.onSelect?(group.id)
            }
            row.onDetachButton = { [weak self] in
                guard let self, self.isEnabled else { return }
                self.onDetach?(group.id, nil)
            }
            row.onCloseDetached = { [weak self] in
                guard let self, self.isEnabled else { return }
                self.onCloseDetached?(group.id)
            }
            row.onEdit = { [weak self] in
                guard let self, self.isEnabled else { return }
                self.beginEditing(group)
            }
            row.onDelete = { [weak self] in
                guard let self, self.isEnabled else { return }
                self.onDelete?(group.id)
            }
            row.onDragMove = { [weak self] screenPoint in
                guard let self, self.isEnabled else { return }
                self.handleRowDragMove(group: group, screenPoint: screenPoint)
            }
            row.onDragEnd = { [weak self] screenPoint in
                guard let self, self.isEnabled else { return }
                self.handleRowDragEnd(group: group, screenPoint: screenPoint)
            }
            listDoc.addSubview(row)
            return row
        }
    }

    private func handleRowDragMove(group: AppGroup, screenPoint: CGPoint) {
        guard let window else { return }
        let willDetach = !window.frame.insetBy(dx: 20, dy: 20).contains(screenPoint)
        if activePreview == nil {
            activePreview = GroupDragPreview(group: group, palette: palette)
        }
        activePreview?.move(to: screenPoint, willDetach: willDetach)
    }

    private func handleRowDragEnd(group: AppGroup, screenPoint: CGPoint) {
        let preview = activePreview
        activePreview = nil
        preview?.finish()
        guard let window else { return }
        let didDetach = !window.frame.insetBy(dx: 20, dy: 20).contains(screenPoint)
        if didDetach {
            onDetach?(group.id, screenPoint)
        }
    }

    private func buildEditor() {
        editorHeading.font = .systemFont(ofSize: 14, weight: .semibold)
        editorHeading.textColor = palette.text

        nameBox.wantsLayer = true
        nameBox.layer?.backgroundColor = palette.subtle.cgColor
        nameBox.layer?.cornerRadius = 9
        nameBox.layer?.borderWidth = 1
        nameBox.layer?.borderColor = palette.separator.cgColor

        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.font = .systemFont(ofSize: 13)
        nameField.textColor = palette.text
        nameField.placeholderAttributedString = NSAttributedString(
            string: "输入分组名（如 聊天 / 网页 / 工作）",
            attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: palette.secondaryText]
        )
        nameField.delegate = self
        nameBox.addSubview(nameField)

        symbolButtons = AppGroup.presetSymbols.map { item in
            SymbolPickButton(symbol: item.symbol, label: item.label, palette: palette) { [weak self] sym in
                self?.selectedSymbol = sym
                self?.syncEditorSelection()
            }
        }
        colorButtons = AppGroup.presetColors.map { hex in
            ColorPickButton(hex: hex, palette: palette) { [weak self] picked in
                self?.selectedColor = picked
                self?.syncEditorSelection()
            }
        }
        cancelEditButton = PillButton("返回", style: .secondary, palette: palette) { [weak self] in
            self?.mode = .list
            self?.applyMode()
        }
        confirmEditButton = PillButton("创建", style: .primary, palette: palette) { [weak self] in
            self?.submitEditor()
        }

        ([editorHeading, nameBox, cancelEditButton, confirmEditButton] + symbolButtons + colorButtons)
            .forEach(editorContainer.addSubview)
    }

    private func syncEditorSelection() {
        let accent = NSColor.hex(selectedColor)
        for btn in symbolButtons {
            btn.accent = accent
            btn.isSelectedItem = btn.symbol == selectedSymbol
        }
        for btn in colorButtons {
            btn.isSelectedItem = btn.hex == selectedColor
        }
    }

    private func submitEditor() {
        guard isEnabled else { return }
        let raw = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = AppGroup.presetSymbols.first(where: { $0.symbol == selectedSymbol })?.label ?? "新分组"
        let name = raw.isEmpty ? fallbackName : raw
        switch mode {
        case .edit(let editingID):
            if let editingID {
                onUpdate?(editingID, name, selectedSymbol, selectedColor)
            } else {
                onCreate?(name, selectedSymbol, selectedColor)
            }
        case .list:
            break
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitEditor()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            mode = .list
            applyMode()
            return true
        }
        return false
    }

    private func applyMode() {
        let isEditing: Bool
        if case .edit = mode { isEditing = true } else { isEditing = false }
        [headerTitle, newButton, headerLine, scroll, footerHint].forEach { $0.isHidden = isEditing }
        editorContainer.isHidden = !isEditing
        if isEditing { syncEditorSelection() }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inner = bounds.width - Self.padding * 2
        headerTitle.frame = NSRect(x: Self.padding + 4, y: 11, width: 120, height: 20)
        let btnSize = newButton.intrinsicContentSize
        newButton.frame = NSRect(x: bounds.width - Self.padding - btnSize.width, y: 6, width: btnSize.width, height: 26)
        headerLine.frame = NSRect(x: 12, y: Self.headerHeight - 1, width: bounds.width - 24, height: 1)

        let scrollTop = Self.headerHeight + 4
        let scrollHeight = max(0, bounds.height - scrollTop - Self.footerHeight)
        scroll.frame = NSRect(x: 0, y: scrollTop, width: bounds.width, height: scrollHeight)
        listDoc.frame = NSRect(x: 0, y: 0, width: bounds.width, height: CGFloat(rowViews.count) * Self.rowHeight)
        for (index, row) in rowViews.enumerated() {
            row.frame = NSRect(x: Self.padding, y: CGFloat(index) * Self.rowHeight + 2, width: inner, height: Self.rowHeight - 4)
        }
        footerHint.frame = NSRect(x: Self.padding, y: bounds.height - Self.footerHeight + 6, width: inner, height: 18)

        // 内联编辑器布局
        editorContainer.frame = bounds
        editorHeading.frame = NSRect(x: Self.padding + 2, y: 12, width: inner, height: 20)
        nameBox.frame = NSRect(x: Self.padding, y: 42, width: inner, height: 32)
        nameField.frame = NSRect(x: 10, y: 6, width: max(0, inner - 20), height: 20)

        let cols = 4
        let gap: CGFloat = 8
        let cellW = (inner - gap * CGFloat(cols - 1)) / CGFloat(cols)
        for (idx, btn) in symbolButtons.enumerated() {
            let r = idx / cols, c = idx % cols
            btn.frame = NSRect(x: Self.padding + CGFloat(c) * (cellW + gap), y: 88 + CGFloat(r) * 44, width: cellW, height: 36)
        }

        let dotSize: CGFloat = 24
        let colorGap = (inner - dotSize * CGFloat(colorButtons.count)) / CGFloat(max(colorButtons.count - 1, 1))
        for (idx, btn) in colorButtons.enumerated() {
            btn.frame = NSRect(x: Self.padding + CGFloat(idx) * (dotSize + colorGap), y: 186, width: dotSize, height: dotSize)
        }

        let confirmW = confirmEditButton.intrinsicContentSize.width
        let cancelW = cancelEditButton.intrinsicContentSize.width
        let btnY = max(228, bounds.height - 44)
        confirmEditButton.frame = NSRect(x: bounds.width - Self.padding - confirmW, y: btnY, width: confirmW, height: 30)
        cancelEditButton.frame = NSRect(x: confirmEditButton.frame.minX - 8 - cancelW, y: btnY, width: cancelW, height: 30)
    }
}

private final class GroupFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 分组抽屉中的一行：点击切换、拖动出面板独立打开、右侧快捷拆分/收回、右键编辑/删除。
@MainActor
private final class GroupRowView: NSView {
    let group: AppGroup
    private let isCurrent: Bool
    private let isOpenElsewhere: Bool
    private let canDetach: Bool
    private let canDelete: Bool
    private let palette: Palette

    var onSelect: (() -> Void)?
    var onDetachButton: (() -> Void)?
    var onCloseDetached: (() -> Void)?
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    var onDragMove: ((CGPoint) -> Void)?
    var onDragEnd: ((CGPoint) -> Void)?

    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?
    private var pressPoint: CGPoint?
    private var isDragging = false

    private var actionRect: NSRect {
        NSRect(x: bounds.maxX - 32, y: (bounds.height - 26) / 2, width: 26, height: 26)
    }

    init(
        group: AppGroup,
        isCurrent: Bool,
        isOpenElsewhere: Bool,
        canDetach: Bool,
        canDelete: Bool,
        palette: Palette
    ) {
        self.group = group
        self.isCurrent = isCurrent
        self.isOpenElsewhere = isOpenElsewhere
        self.canDetach = canDetach
        self.canDelete = canDelete
        self.palette = palette
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        if event.modifierFlags.contains(.control) { return popUpMenu() }
        pressPoint = event.locationInWindow
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard canDetach, let pressPoint else { return }
        let loc = event.locationInWindow
        if !isDragging, hypot(loc.x - pressPoint.x, loc.y - pressPoint.y) > 8 {
            isDragging = true
        }
        if isDragging {
            onDragMove?(NSEvent.mouseLocation)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isDragging
        pressPoint = nil
        isDragging = false
        if wasDragging {
            onDragEnd?(NSEvent.mouseLocation)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        if (isOpenElsewhere || canDetach), actionRect.contains(local) {
            if isOpenElsewhere { onCloseDetached?() } else { onDetachButton?() }
        } else {
            onSelect?()
        }
    }

    override func rightMouseDown(with event: NSEvent) { popUpMenu() }

    private func popUpMenu() {
        let menu = NSMenu()
        if !isCurrent {
            menu.addItem(ActionItem(isOpenElsewhere ? "聚焦该独立窗口" : "切换到此分组") { [weak self] in self?.onSelect?() })
        }
        if isOpenElsewhere {
            menu.addItem(ActionItem("收回独立窗口并在此显示") { [weak self] in self?.onCloseDetached?() })
        } else if canDetach {
            menu.addItem(ActionItem("以独立窗口打开（并排）") { [weak self] in self?.onDetachButton?() })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("编辑名称与图标…") { [weak self] in self?.onEdit?() })
        if canDelete {
            menu.addItem(ActionItem("删除分组") { [weak self] in self?.onDelete?() })
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.hex(group.colorHex)
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        if isCurrent {
            accent.withAlphaComponent(palette.isDark ? 0.18 : 0.12).setFill()
            bg.fill()
            accent.withAlphaComponent(0.45).setStroke()
            bg.lineWidth = 1
            bg.stroke()
        } else if isHovering {
            palette.popupHover.setFill()
            bg.fill()
        }

        let badgeRect = NSRect(x: 8, y: (bounds.height - 30) / 2, width: 30, height: 30)
        accent.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 8, yRadius: 8).fill()
        NSImage.symbol(group.symbol, size: 14, color: accent)?.drawCentered(in: badgeRect)

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: group.name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: isCurrent ? .semibold : .medium),
            .foregroundColor: palette.text,
            .paragraphStyle: style
        ])
        let subtitleText: String
        if isCurrent { subtitleText = "当前窗口 · \(group.apps.count) 个应用" }
        else if isOpenElsewhere { subtitleText = "独立窗口运行中 · \(group.apps.count) 个应用" }
        else { subtitleText = "\(group.apps.count) 个应用" }
        let subtitle = NSAttributedString(string: subtitleText, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: isOpenElsewhere ? accent : palette.secondaryText,
            .paragraphStyle: style
        ])
        let textX: CGFloat = 46
        let textW = max(0, bounds.width - textX - 38)
        title.draw(in: NSRect(x: textX, y: 7, width: textW, height: 17))
        subtitle.draw(in: NSRect(x: textX, y: 24, width: textW, height: 14))

        if isOpenElsewhere || (canDetach && (isHovering || !isCurrent)) {
            let symbol = isOpenElsewhere ? "arrow.down.left.circle" : "arrow.up.right.square"
            let color = isOpenElsewhere ? accent : palette.secondaryText
            NSImage.symbol(symbol, size: 13, color: color)?.drawCentered(in: actionRect)
        }
    }
}

private final class SymbolPickButton: NSView {
    let symbol: String
    private let label: String
    private let palette: Palette
    private let onPick: (String) -> Void
    var accent: NSColor = .systemBlue { didSet { needsDisplay = true } }
    var isSelectedItem = false { didSet { needsDisplay = true } }

    init(symbol: String, label: String, palette: Palette, onPick: @escaping (String) -> Void) {
        self.symbol = symbol
        self.label = label
        self.palette = palette
        self.onPick = onPick
        super.init(frame: .zero)
        toolTip = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick(symbol) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        (isSelectedItem ? accent.withAlphaComponent(0.2) : palette.subtle).setFill()
        path.fill()
        if isSelectedItem {
            accent.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
        NSImage.symbol(symbol, size: 15, color: isSelectedItem ? accent : palette.text)?.drawCentered(in: bounds)
    }
}

private final class ColorPickButton: NSView {
    let hex: Int
    private let palette: Palette
    private let onPick: (Int) -> Void
    var isSelectedItem = false { didSet { needsDisplay = true } }

    init(hex: Int, palette: Palette, onPick: @escaping (Int) -> Void) {
        self.hex = hex
        self.palette = palette
        self.onPick = onPick
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick(hex) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor.hex(hex)
        if isSelectedItem {
            color.setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 2
            ring.stroke()
        }
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5)).fill()
    }
}
