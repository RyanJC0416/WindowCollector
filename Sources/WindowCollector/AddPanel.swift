import AppKit
import WindowCollectorCore

/// 新增面板里的一个应用候选。
struct AddChoice {
    let id: String
    let name: String
    let aliases: [String]
    let icon: NSImage?
    let url: URL
    let isRunning: Bool

    init(id: String, name: String, aliases: [String] = [], icon: NSImage? = nil, url: URL, isRunning: Bool = false) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.icon = icon
        self.url = url
        self.isRunning = isRunning
    }

    var searchItem: AppSearchItem {
        AppSearchItem(id: id, name: name, aliases: aliases, isRunning: isRunning)
    }
}

/// 新增按钮的面板：支持搜索 `/Applications` 中的应用以及运行中的应用，选中的图标飞进侧栏。
@MainActor
final class AddPanel: GrowthPanel {
    /// 面板需要侧栏配合的部分，坐标都是屏幕坐标。
    struct Rail {
        /// 新增按钮的中心。
        let button: () -> CGPoint
        /// 加入应用，返回它在侧栏里的中心。图标落下前侧栏先空着这个位置。
        let insert: (_ bundleID: String, _ url: URL) -> CGPoint?
        let land: () -> Void
    }

    private struct Flight {
        let layer: CALayer
        let start: CGPoint
        let end: CGPoint
        var elapsed: TimeInterval = 0
    }

    private static let flightTime: TimeInterval = 0.34

    private let rail: Rail
    private let list: AddList
    private var flight: Flight?
    private var scanTask: Task<Void, Never>?

    init(
        host: NSRect,
        choices: [AddChoice],
        palette: Palette,
        rail: Rail,
        showsSearch: Bool = false,
        excludingForSearch: [String] = [],
        onChooseOther: (() -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.rail = rail
        let list = AddList(apps: choices, showsSearch: showsSearch, showsOther: onChooseOther != nil, palette: palette)
        self.list = list
        super.init(
            title: "添加应用",
            host: host,
            palette: palette,
            width: showsSearch ? 264 : 228,
            content: list,
            showsPlus: true,
            acceptsKey: showsSearch,
            maxHeight: showsSearch ? 500 : nil,
            button: rail.button,
            onClose: onClose
        )
        list.onPick = { [weak self] app, icon in self?.pick(app, from: icon) }
        list.onChooseOther = { [weak self] in
            self?.dismissImmediately()
            onChooseOther?()
        }
        list.onCancel = { [weak self] in self?.close() }
        if showsSearch {
            let excluded = Set(excludingForSearch)
            scanTask = Task { @MainActor [weak self] in
                let installed = await Task.detached(priority: .userInitiated) {
                    AppScanner.installedApps(excluding: excluded)
                }.value
                guard let self, !Task.isCancelled else { return }
                let mapped = installed.map {
                    AddChoice(id: $0.id, name: $0.name, aliases: $0.aliases, icon: nil, url: $0.url, isRunning: false)
                }
                self.list.mergeInstalled(mapped)
            }
        }
    }

    override func willClose() {
        scanTask?.cancel()
        scanTask = nil
        if flight != nil { rail.land() }
        flight = nil
    }

    static func candidates(excluding hosted: [String]) -> [AddChoice] {
        let excluded = Set(hosted)
        return AppScanner.runningApps()
            .filter { $0.bundleURL != nil && !excluded.contains($0.bundleIdentifier ?? "") }
            .sorted { ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending }
            .compactMap { app in
                guard let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
                let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
                let stem = url.deletingPathExtension().lastPathComponent
                let aliases = stem == name ? [] : [stem]
                return AddChoice(id: id, name: name, aliases: aliases, icon: app.icon, url: url, isRunning: true)
            }
    }

    // MARK: - 选中

    private func pick(_ app: AddChoice, from icon: NSRect) {
        guard flight == nil, isOpening else { return }
        content.isEnabled = false
        guard let landing = rail.insert(app.id, app.url) else { return close() }
        let resolvedIcon = app.icon ?? NSWorkspace.shared.icon(forFile: app.url.path)
        let layer = view.makeFlyingIcon(resolvedIcon)
        flight = Flight(
            layer: layer, start: CGPoint(x: icon.midX, y: icon.midY),
            end: CGPoint(x: landing.x - panel.frame.minX, y: panel.frame.maxY - landing.y)
        )
        clock.start()
    }

    override func animate(by time: TimeInterval) -> Bool {
        guard var flight else { return false }
        flight.elapsed += NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? Self.flightTime : time
        let progress = min(flight.elapsed / Self.flightTime, 1)
        view.moveFlyingIcon(flight.layer, from: flight.start, to: flight.end, progress: progress)
        if progress > 0.55 { close() }
        self.flight = flight
        guard progress >= 1 else { return true }
        rail.land()
        flight.layer.removeFromSuperlayer()
        self.flight = nil
        return false
    }
}

/// 面板里的应用列表（可选顶部搜索栏 + 键盘上下选择回车直加）。
@MainActor
final class AddList: NSView, GrowthContent, NSTextFieldDelegate {
    static let iconSize: CGFloat = 26
    private static let rowHeight: CGFloat = 36
    private static let padding: CGFloat = 8
    private static let searchHeight: CGFloat = 44

    private let showsSearch: Bool
    private var headerHeight: CGFloat { showsSearch ? Self.searchHeight : Self.padding }
    private var footer: CGFloat { other.isHidden ? 0 : 45 }

    /// 第二个参数是图标在面板视图里的位置。
    var onPick: ((AddChoice, NSRect) -> Void)?
    var onChooseOther: (() -> Void)?
    var onCancel: (() -> Void)?
    var isEnabled = true {
        didSet {
            rows.forEach { $0.isEnabled = isEnabled }
            other.isEnabled = isEnabled
            searchField.isEnabled = isEnabled
        }
    }

    private let palette: Palette
    private var allApps: [AddChoice]
    private var displayedApps: [AddChoice] = []
    private var selectedIndex: Int?
    private var iconCache: [String: NSImage] = [:]

    private let searchBox = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let clearButton = NSButton()
    private let searchDivider = NSView()
    private let scroll = NSScrollView()
    private let listView = FlippedView()
    private let emptyLabel = NSTextField(labelWithString: "没有匹配的应用")
    private let line = NSView()
    private var rows: [AddRow] = []
    private let other: AddRow

    var preferredHeight: CGFloat {
        if showsSearch {
            // 搜索模式固定舒适的展开高度，过滤时面板不会跟着跳动。
            let visibleRows = max(min(allApps.count, 10), 8)
            return headerHeight + CGFloat(visibleRows) * Self.rowHeight + Self.padding + footer
        }
        return Self.padding * 2 + CGFloat(allApps.count) * Self.rowHeight + footer
    }

    init(apps: [AddChoice], showsSearch: Bool, showsOther: Bool, palette: Palette) {
        self.palette = palette
        self.showsSearch = showsSearch
        self.allApps = apps
        for app in apps {
            if let icon = app.icon { iconCache[app.id] = icon }
        }
        weak var target: AddList?
        other = AddRow(title: "选择其他应用…", iconProvider: nil, isRunning: false, palette: palette) { _ in target?.onChooseOther?() }
        super.init(frame: .zero)
        target = self
        other.isHidden = !showsOther

        if showsSearch { setupSearchBar() }

        scroll.documentView = listView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = palette.secondaryText
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        line.wantsLayer = true
        line.layer?.backgroundColor = palette.separator.cgColor

        [scroll, emptyLabel, line, other].forEach(addSubview)
        applyFilter()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    private func setupSearchBar() {
        searchBox.wantsLayer = true
        searchBox.layer?.backgroundColor = palette.subtle.cgColor
        searchBox.layer?.cornerRadius = 9
        searchBox.layer?.borderWidth = 1
        searchBox.layer?.borderColor = palette.separator.cgColor

        searchIcon.image = .symbol("magnifyingglass", size: 12.5, color: palette.secondaryText)
        searchIcon.imageScaling = .scaleProportionallyDown

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 13)
        searchField.textColor = palette.text
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索应用程序…",
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: palette.secondaryText]
        )
        searchField.delegate = self

        clearButton.isBordered = false
        clearButton.image = .symbol("xmark.circle.fill", size: 12.5, color: palette.secondaryText)
        clearButton.target = self
        clearButton.action = #selector(clearSearch)
        clearButton.isHidden = true

        searchDivider.wantsLayer = true
        searchDivider.layer?.backgroundColor = palette.separator.cgColor

        [searchIcon, searchField, clearButton].forEach(searchBox.addSubview)
        [searchBox, searchDivider].forEach(addSubview)
    }

    func focusSearchIfNeeded() {
        guard showsSearch, let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.isVisible else { return }
            window.makeFirstResponder(self.searchField)
        }
    }

    func mergeInstalled(_ installed: [AddChoice]) {
        let existingIDs = Set(allApps.map(\.id))
        let extras = installed.filter { !existingIDs.contains($0.id) }
        guard !extras.isEmpty else { return }
        allApps.append(contentsOf: extras)
        applyFilter()
    }

    @objc private func clearSearch() {
        searchField.stringValue = ""
        clearButton.isHidden = true
        applyFilter()
        window?.makeFirstResponder(searchField)
    }

    func controlTextDidChange(_ obj: Notification) {
        clearButton.isHidden = searchField.stringValue.isEmpty
        applyFilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            pickSelectedRow()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !searchField.stringValue.isEmpty {
                clearSearch()
            } else {
                onCancel?()
            }
            return true
        default:
            return false
        }
    }

    private func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let next: Int
        if let current = selectedIndex {
            next = min(max(current + delta, 0), rows.count - 1)
        } else {
            next = delta > 0 ? 0 : rows.count - 1
        }
        updateSelection(to: next, scrollIntoView: true)
    }

    private func updateSelection(to index: Int?, scrollIntoView: Bool) {
        selectedIndex = index
        for (idx, row) in rows.enumerated() {
            row.isKeyboardSelected = (idx == index)
        }
        if scrollIntoView, let index, rows.indices.contains(index) {
            rows[index].scrollToVisible(rows[index].bounds.insetBy(dx: 0, dy: -4))
        }
    }

    private func pickSelectedRow() {
        let index = selectedIndex ?? 0
        guard displayedApps.indices.contains(index), rows.indices.contains(index) else { return }
        triggerPick(app: displayedApps[index], row: rows[index])
    }

    private func triggerPick(app: AddChoice, row: AddRow) {
        guard isEnabled, let hostView = superview else { return }
        let icon = resolvedIcon(for: app)
        let resolved = AddChoice(id: app.id, name: app.name, aliases: app.aliases, icon: icon, url: app.url, isRunning: app.isRunning)
        onPick?(resolved, row.convert(row.iconFrame, to: hostView))
        row.isTaken = true
    }

    private func resolvedIcon(for app: AddChoice) -> NSImage {
        if let cached = iconCache[app.id] { return cached }
        let icon = app.icon ?? NSWorkspace.shared.icon(forFile: app.url.path)
        iconCache[app.id] = icon
        return icon
    }

    private func applyFilter() {
        let query = showsSearch ? searchField.stringValue : ""
        let byID = Dictionary(uniqueKeysWithValues: allApps.map { ($0.id, $0) })
        let filteredItems = AppSearch.filter(allApps.map(\.searchItem), query: query)
        displayedApps = filteredItems.compactMap { byID[$0.id] }

        listView.subviews.forEach { $0.removeFromSuperview() }
        let showRunningDot = showsSearch && allApps.contains { !$0.isRunning }
        rows = displayedApps.map { app in
            let row = AddRow(
                title: app.name,
                iconProvider: { [weak self] in self?.resolvedIcon(for: app) },
                isRunning: showRunningDot && app.isRunning,
                palette: palette
            ) { [weak self] row in
                self?.triggerPick(app: app, row: row)
            }
            row.isEnabled = isEnabled
            return row
        }
        let inner = max(0, bounds.width - Self.padding * 2)
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: Self.padding, y: CGFloat(index) * Self.rowHeight + 1, width: inner, height: Self.rowHeight - 2)
            row.autoresizingMask = .width
            listView.addSubview(row)
        }
        listView.frame.size = NSSize(width: bounds.width, height: CGFloat(rows.count) * Self.rowHeight)
        scroll.contentView.setBoundsOrigin(.zero)
        emptyLabel.isHidden = !rows.isEmpty
        updateSelection(to: !query.trimmingCharacters(in: .whitespaces).isEmpty && !rows.isEmpty ? 0 : nil, scrollIntoView: false)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inner = bounds.width - Self.padding * 2
        if showsSearch {
            searchBox.frame = NSRect(x: Self.padding, y: 8, width: inner, height: 28)
            searchIcon.frame = NSRect(x: 8, y: 6, width: 16, height: 16)
            clearButton.frame = NSRect(x: searchBox.bounds.width - 24, y: 5, width: 18, height: 18)
            searchField.frame = NSRect(x: 28, y: 5, width: max(0, searchBox.bounds.width - 54), height: 18)
            searchDivider.frame = NSRect(x: 12, y: headerHeight - 1, width: bounds.width - 24, height: 1)
        }
        let bottom = bounds.height - Self.padding - footer
        let scrollTop = showsSearch ? headerHeight + 4 : Self.padding
        line.isHidden = other.isHidden
        scroll.frame = NSRect(x: 0, y: scrollTop, width: bounds.width, height: max(0, bottom - scrollTop))
        listView.setFrameSize(NSSize(width: bounds.width, height: CGFloat(rows.count) * Self.rowHeight))
        for row in rows { row.setFrameSize(NSSize(width: inner, height: Self.rowHeight - 2)) }
        emptyLabel.frame = NSRect(x: Self.padding, y: scroll.frame.midY - 10, width: inner, height: 20)
        line.frame = NSRect(x: 14, y: bottom + 5, width: bounds.width - 28, height: 1)
        other.frame = NSRect(x: Self.padding, y: bottom + 11, width: inner, height: Self.rowHeight - 2)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class AddRow: DrawnButton {
    private let iconProvider: (() -> NSImage?)?
    private var cachedIcon: NSImage?
    private let showsRunningDot: Bool
    /// 图标已经飞走。
    var isTaken = false { didSet { needsDisplay = true } }
    var isKeyboardSelected = false { didSet { if isKeyboardSelected != oldValue { needsDisplay = true } } }
    var iconFrame: NSRect { NSRect(x: 7, y: (bounds.height - AddList.iconSize) / 2, width: AddList.iconSize, height: AddList.iconSize) }

    init(title: String, iconProvider: (() -> NSImage?)?, isRunning: Bool, palette: Palette, handler: @escaping (AddRow) -> Void) {
        self.iconProvider = iconProvider
        self.showsRunningDot = isRunning
        super.init(title: title, type: .momentaryPushIn, palette: palette) { button in
            (button as? AddRow).map(handler)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var shape: NSBezierPath { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10) }

    override func draw(_ dirtyRect: NSRect) {
        if (isHovering || isHighlighted || isKeyboardSelected), isEnabled {
            palette.popupHover.setFill()
            shape.fill()
        }
        let hasIcon = iconProvider != nil
        if !isTaken, hasIcon {
            if cachedIcon == nil { cachedIcon = iconProvider?() }
            cachedIcon?.draw(in: iconFrame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let label = NSMutableAttributedString(attributedString: text(
            title, size: 13, weight: .medium, color: !hasIcon ? palette.accent : palette.text.withAlphaComponent(isTaken ? 0.4 : 1)
        ))
        label.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: label.length))
        let x: CGFloat = !hasIcon ? 9 : iconFrame.maxX + 9
        let trailing: CGFloat = showsRunningDot ? 22 : 8
        let height = label.size().height
        label.draw(in: NSRect(x: x, y: (bounds.height - height) / 2, width: max(0, bounds.width - x - trailing), height: height))

        if showsRunningDot {
            palette.accent.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 14, y: bounds.midY - 3, width: 6, height: 6)).fill()
        }
    }
}
