import AppKit
import ServiceManagement
import WindowCollectorCore

/// 全局多分组协调器：统一管理配置、快捷键、跨窗口隐藏保护以及所有并行打开的分组窗口会话。
@MainActor
final class WorkspaceCoordinator {
    final class Session {
        let controller: StitchController
        let host: HostPanelController
        let isDetached: Bool

        init(controller: StitchController, host: HostPanelController, isDetached: Bool) {
            self.controller = controller
            self.host = host
            self.isDetached = isDetached
        }
    }

    private let file: PreferencesFile
    let isFirstRun: Bool
    private(set) var preferences: Preferences
    private(set) var sessions: [Session] = []
    private weak var focusedController: StitchController?
    /// 所有窗口共用一份“由本应用隐藏的进程”登记表，退出时统一恢复；跨窗口不会互藏对方活跃应用。
    private var hiddenByUs: [pid_t: AppSnapshot] = [:]

    var onChange: (() -> Void)?
    var onNotice: ((String) -> Void)?
    var onShowSettings: (() -> Void)?
    var onChooseApp: ((StitchController) -> Void)?

    private lazy var hotKeys = HotKeys(
        onPress: { [weak self] position in self?.activeController?.activate(position: position) },
        onCycleGroup: { [weak self] delta in
            guard let self, let controller = self.activeController else { return }
            self.cycleGroup(delta: delta, in: controller)
        }
    )

    var onEscape: (() -> Void)? {
        get { hotKeys.onEscape }
        set { hotKeys.onEscape = newValue }
    }

    private(set) lazy var updates = UpdateChecker { [weak self] in self?.updatesChanged() }

    private(set) lazy var usage = UsageReporter(
        load: { [weak self] in self?.preferences.usagePing },
        save: { [weak self] ping in
            self?.preferences.usagePing = ping
            self?.save()
        }
    )

    var primaryController: StitchController? { sessions.first?.controller }
    var primaryHost: HostPanelController? { sessions.first?.host }

    /// 快捷键与菜单操作默认作用在最近交互或当前前台应用所在的分组窗口上。
    var activeController: StitchController? {
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let matched = sessions.first(where: { $0.controller.activePID == frontPID }) {
            return matched.controller
        }
        return focusedController ?? sessions.first?.controller
    }

    init(file: PreferencesFile) {
        self.file = file
        isFirstRun = !file.exists
        preferences = file.read()
    }

    // MARK: - 启动与退出

    func startPrimary(startOrigin: CGPoint? = nil) {
        guard sessions.isEmpty else { return }
        hotKeys.apply(preferences.shortcuts)
        let initialGroupID = preferences.groups[preferences.activeGroupIndex].id
        let session = makeSession(groupID: initialGroupID, isDetached: false, startOrigin: startOrigin)
        sessions.append(session)
        focusedController = session.controller
        session.controller.start()
        updates.setAutomatic(preferences.checksForUpdates)
        usage.setEnabled(preferences.sharesUsage)
        notifyAllChanged()
    }

    func shutdown() {
        for session in sessions {
            session.controller.shutdownSession(unhideGlobal: false)
            session.host.panel.orderOut(nil)
        }
        sessions.removeAll()
        hiddenByUs.keys.forEach { NSRunningApplication(processIdentifier: $0)?.unhide() }
        hiddenByUs.removeAll()
        save()
    }

    func finishFirstRun() { save() }

    func screensChanged() {
        sessions.forEach { $0.controller.screensChanged() }
    }

    func reorderAll() {
        sessions.forEach { $0.controller.reorder() }
    }

    func showMain() {
        activeController?.showMain()
    }

    func returnFocus() {
        activeController?.returnFocus()
    }

    private func makeSession(groupID: String, isDetached: Bool, startOrigin: CGPoint?) -> Session {
        let controller = StitchController(coordinator: self, groupID: groupID, isDetached: isDetached)
        let actions = SessionRailActions(coordinator: self, controller: controller)
        let host = HostPanelController(controller: controller, actions: actions)
        host.startOrigin = startOrigin
        let bridge = SessionDelegateBridge(coordinator: self, host: host)
        controller.delegate = bridge
        controller.strongRetainedAdapters = (actions, bridge)
        return Session(controller: controller, host: host, isDetached: isDetached)
    }

    // MARK: - 跨窗口保护与共享隐藏状态

    func markFocused(_ controller: StitchController) {
        focusedController = controller
    }

    /// 返回除 `requester` 之外其他已打开分组窗口正在展示的活跃进程，禁止互相隐藏。
    func protectedPIDs(excluding requester: StitchController) -> Set<pid_t> {
        var result = Set<pid_t>()
        for session in sessions where session.controller !== requester {
            if let pid = session.controller.activePID {
                result.insert(pid)
            }
        }
        return result
    }

    /// 某应用在多个打开的分组中同时存在时，一方接管后通知另一方让出跟随权。
    func notifyAppClaimed(bundleID: String, pid: pid_t, by claimant: StitchController) {
        focusedController = claimant
        for session in sessions where session.controller !== claimant {
            session.controller.yieldActiveAppIfMatches(bundleID: bundleID, pid: pid)
        }
    }

    func openGroupIDs(excluding requester: StitchController) -> Set<String> {
        Set(sessions.filter { $0.controller !== requester }.map { $0.controller.groupID })
    }

    func isHiddenByUs(_ pid: pid_t) -> AppSnapshot? { hiddenByUs[pid] }
    func markHiddenByUs(_ pid: pid_t, snapshot: AppSnapshot) { hiddenByUs[pid] = snapshot }
    @discardableResult
    func clearHiddenByUs(_ pid: pid_t) -> AppSnapshot? { hiddenByUs.removeValue(forKey: pid) }
    func pruneHiddenByUs(validBundleIDsByPID: [pid_t: String]) {
        hiddenByUs = hiddenByUs.filter { pid, snap in
            if let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated {
                return validBundleIDsByPID[pid] == nil || validBundleIDsByPID[pid] == snap.bundleID
            }
            return false
        }
    }

    // MARK: - 分组数据与持久化

    var groups: [AppGroup] { preferences.groups }

    func group(id: String) -> AppGroup {
        preferences.group(id: id) ?? preferences.groups.first ?? .defaultGroup
    }

    func saveGroupApps(_ entries: [HostedAppEntry], for groupID: String) {
        preferences.updateGroup(groupID) { $0.apps = entries }
        save()
        notifyAllChanged()
    }

    func saveGroupWindowSize(_ size: CGSize?, for groupID: String) {
        preferences.updateGroup(groupID) { $0.sharedWindowSize = size }
        save()
    }

    // MARK: - 分组切换、拆分独立窗口、新建/编辑/删除

    func selectGroup(_ groupID: String, in requester: StitchController) {
        guard preferences.group(id: groupID) != nil else { return }
        // 若该分组已在另一个独立窗口运行，直接把那个窗口带到前台聚焦。
        if let existing = sessions.first(where: { $0.controller !== requester && $0.controller.groupID == groupID }) {
            focusedController = existing.controller
            existing.controller.showMain()
            return
        }
        guard requester.groupID != groupID else { return }
        if !requester.isDetached {
            preferences.activeGroupID = groupID
            save()
        }
        focusedController = requester
        requester.switchToGroup(groupID)
        notifyAllChanged()
    }

    func cycleGroup(delta: Int, in requester: StitchController) {
        guard let nextID = GroupCatalog.nextGroupID(
            in: preferences.groups,
            currentID: requester.groupID,
            delta: delta,
            occupiedByOthers: openGroupIDs(excluding: requester)
        ) else {
            if preferences.groups.count <= 1 {
                onNotice?("当前只有 1 个分组，点击顶部徽章可新建分组")
            }
            return
        }
        selectGroup(nextID, in: requester)
    }

    /// 把指定分组拆出为一个独立并排运行的窗口（可落在任意屏幕的拖放坐标上）。
    func detachGroup(_ groupID: String, from source: StitchController, at dropScreenPoint: CGPoint?) {
        guard preferences.group(id: groupID) != nil else { return }

        // 已在另一个独立窗口里运行：直接聚焦它。
        if let existing = sessions.first(where: { $0.controller !== source && $0.controller.groupID == groupID }) {
            focusedController = existing.controller
            existing.controller.showMain()
            return
        }

        // 如果要拆出的是源窗口自己当前正在显示的分组，源窗口先切到另一个未打开的分组。
        if source.groupID == groupID {
            guard let fallbackID = GroupCatalog.nextGroupID(
                in: preferences.groups,
                currentID: groupID,
                delta: 1,
                occupiedByOthers: openGroupIDs(excluding: source)
            ) else {
                onNotice?("请先新建另一个分组再拆分独立窗口")
                return
            }
            if !source.isDetached {
                preferences.activeGroupID = fallbackID
                save()
            }
            source.switchToGroup(fallbackID)
        }

        let origin = detachedOrigin(near: dropScreenPoint, avoiding: source.currentHostFrame)
        let session = makeSession(groupID: groupID, isDetached: true, startOrigin: origin)
        sessions.append(session)
        focusedController = session.controller
        session.controller.start(initialHostOrigin: origin)
        notifyAllChanged()
    }

    /// 关闭某个独立分组窗口；若传入 `receiver`，则把该分组立刻切入 `receiver` 窗口显示。
    func closeDetachedGroup(_ groupID: String, switchInto receiver: StitchController?) {
        guard let idx = sessions.firstIndex(where: { $0.isDetached && $0.controller.groupID == groupID }) else { return }
        let removed = sessions.remove(at: idx)
        removed.controller.shutdownSession(unhideGlobal: false)
        removed.host.panel.orderOut(nil)
        if let receiver, receiver !== removed.controller {
            selectGroup(groupID, in: receiver)
        } else if focusedController === removed.controller {
            focusedController = sessions.first?.controller
        }
        notifyAllChanged()
    }

    func createGroup(name: String, symbol: String, colorHex: Int, in requester: StitchController) {
        let created = GroupCatalog.create(in: &preferences.groups, name: name, symbol: symbol, colorHex: colorHex)
        if !requester.isDetached {
            preferences.activeGroupID = created.id
        }
        save()
        requester.switchToGroup(created.id)
        notifyAllChanged()
    }

    func updateGroup(id: String, name: String, symbol: String, colorHex: Int) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.updateGroup(id) { group in
            if !trimmed.isEmpty { group.name = trimmed }
            group.symbol = symbol
            group.colorHex = colorHex
        }
        save()
        notifyAllChanged()
    }

    func deleteGroup(id: String) {
        guard let fallbackID = GroupCatalog.remove(id: id, from: &preferences.groups) else {
            onNotice?("至少需要保留一个分组")
            return
        }
        if preferences.activeGroupID == id {
            preferences.activeGroupID = fallbackID
        }
        save()

        // 若该分组正在某个独立窗口运行，直接关闭该独立窗口；若在主窗口运行，则主窗口切回备选分组。
        if let detachedIdx = sessions.firstIndex(where: { $0.isDetached && $0.controller.groupID == id }) {
            let removed = sessions.remove(at: detachedIdx)
            removed.controller.shutdownSession(unhideGlobal: false)
            removed.host.panel.orderOut(nil)
        }
        if let primary = sessions.first, primary.controller.groupID == id {
            let safeTarget = openGroupIDs(excluding: primary.controller).contains(fallbackID)
                ? (preferences.groups.first { !openGroupIDs(excluding: primary.controller).contains($0.id) }?.id ?? fallbackID)
                : fallbackID
            preferences.activeGroupID = safeTarget
            save()
            primary.controller.switchToGroup(safeTarget)
        }
        notifyAllChanged()
    }

    private func detachedOrigin(near dropPoint: CGPoint?, avoiding currentHost: NSRect?) -> CGPoint {
        let size = NSSize(
            width: Metrics.railWidth + Metrics.standaloneContentSize.width,
            height: Metrics.standaloneContentSize.height
        )
        if let dropPoint {
            let screen = NSScreen.screens.first { $0.frame.contains(dropPoint) } ?? NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: NSSize(width: 1440, height: 900))
            let raw = CGRect(x: dropPoint.x - size.width / 2, y: dropPoint.y - size.height + 40, width: size.width, height: size.height)
            return raw.moved(into: visible).origin
        }
        // 未指定拖放坐标（点了 ↗ 按钮）：优先放到另一块屏幕中央，单屏则向右下错开。
        if let currentHost,
           let currentScreen = NSScreen.screens.first(where: { $0.frame.intersects(currentHost) }),
           let otherScreen = NSScreen.screens.first(where: { $0 != currentScreen }) {
            let v = otherScreen.visibleFrame
            return CGPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2)
        }
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        if let currentHost {
            let offset = CGRect(x: currentHost.minX + 60, y: currentHost.maxY - size.height - 40, width: size.width, height: size.height)
            return offset.moved(into: visible).origin
        }
        return CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
    }

    // MARK: - 全局设置

    func setChecksForUpdates(_ enabled: Bool) {
        preferences.checksForUpdates = enabled
        save()
        updates.setAutomatic(enabled)
        notifyAllChanged()
    }

    func setSharesUsage(_ enabled: Bool) {
        preferences.sharesUsage = enabled
        if !enabled { preferences.usagePing = nil }
        save()
        usage.setEnabled(enabled)
        notifyAllChanged()
    }

    private func updatesChanged() {
        notifyAllChanged()
        if let problem = updates.problem, case .available = updates.state { onNotice?(problem) }
    }

    func setTheme(_ theme: Theme) {
        preferences.theme = theme
        save()
        notifyAllChanged()
    }

    func setShortcut(_ shortcut: Shortcut?, at position: Int) -> String? {
        if let shortcut {
            switch shortcut.problem {
            case .needsModifier: return "需搭配 ⌘ ⌥ 或 ⌃"
            case .commonCommand: return "通用操作，不能占用"
            case nil: break
            }
            if let other = preferences.shortcuts.position(using: shortcut, except: position) { return "与第 \(other + 1) 个重复" }
            guard HotKeys.isAvailable(shortcut) else { return "系统已占用" }
        }
        preferences.shortcuts.set(shortcut, at: position)
        save()
        hotKeys.apply(preferences.shortcuts)
        return nil
    }

    func resetShortcuts() {
        preferences.shortcuts = .standard
        save()
        hotKeys.apply(preferences.shortcuts)
    }

    func setRecordingShortcut(_ isRecording: Bool) {
        if isRecording { hotKeys.suspend() } else { hotKeys.resume() }
    }

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
    }

    func notifyAllChanged() {
        sessions.forEach { $0.host.reload() }
        onChange?()
    }

    func save() {
        do {
            try file.write(preferences)
        } catch {
            onNotice?("设置保存失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 会话适配器

@MainActor
private final class SessionRailActions: RailViewDelegate {
    private weak var coordinator: WorkspaceCoordinator?
    private weak var controller: StitchController?

    init(coordinator: WorkspaceCoordinator, controller: StitchController) {
        self.coordinator = coordinator
        self.controller = controller
    }

    private var host: HostPanelController? {
        coordinator?.sessions.first(where: { $0.controller === controller })?.host
    }

    func railShowApps() {
        guard let controller, let host else { return }
        coordinator?.markFocused(controller)
        host.showAddPanel { [weak self] in
            guard let self, let controller = self.controller else { return }
            self.coordinator?.onChooseApp?(controller)
        }
    }

    func railShowSettings() {
        if let controller { coordinator?.markFocused(controller) }
        coordinator?.onShowSettings?()
    }

    func railShowUpdate() {
        if let controller { coordinator?.markFocused(controller) }
        host?.showUpdate()
    }

    func railShowGroups() {
        guard let controller, let host else { return }
        coordinator?.markFocused(controller)
        host.showGroupPanel(initialMode: .list)
    }

    func railShowGroupCreator() {
        guard let controller, let host else { return }
        coordinator?.markFocused(controller)
        host.showGroupPanel(initialMode: .create)
    }

    func railEditCurrentGroup() {
        guard let controller, let host else { return }
        coordinator?.markFocused(controller)
        host.showGroupPanel(initialMode: .editCurrent)
    }

    func railCycleGroup(delta: Int) {
        guard let controller else { return }
        coordinator?.cycleGroup(delta: delta, in: controller)
    }

    func railCloseDetachedWindow() {
        guard let controller, controller.isDetached else { return }
        coordinator?.closeDetachedGroup(controller.groupID, switchInto: nil)
    }
}

@MainActor
private final class SessionDelegateBridge: StitchControllerDelegate {
    private weak var coordinator: WorkspaceCoordinator?
    private unowned let host: HostPanelController

    init(coordinator: WorkspaceCoordinator, host: HostPanelController) {
        self.coordinator = coordinator
        self.host = host
    }

    func stitchDidChange() {
        host.reload()
        coordinator?.onChange?()
    }

    func stitchApplyHost(mode: HostMode, frame: CGRect?, dragging: Bool) {
        host.apply(mode: mode, frame: frame, dragging: dragging)
    }

    func stitchOrderHost(below windowNumber: Int) {
        host.order(below: windowNumber)
    }

    var stitchPanel: NSPanel { host.panel }
    var stitchRail: RailView { host.rail }

    func stitchSetGrouped(_ grouped: Bool) {
        host.setGrouped(grouped)
    }

    func stitchShowNotice(_ text: String) {
        coordinator?.onNotice?(text)
    }
}
