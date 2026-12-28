import AppKit
import ApplicationServices
import WindowCollectorCore

enum HostMode: Equatable {
    /// 贴在应用窗口后面。
    case stitched
    /// 没有可贴合的窗口，独立显示引导内容。
    case standalone
    /// 应用被最小化、隐藏、全屏或关闭，底板随之收起。
    case hidden
}

@MainActor
protocol StitchControllerDelegate: AnyObject {
    func stitchDidChange()
    func stitchApplyHost(mode: HostMode, frame: CGRect?, dragging: Bool)
    /// 把底板排到指定窗口正下方。
    func stitchOrderHost(below windowNumber: Int)
    var stitchPanel: NSPanel? { get }
    var stitchRail: RailView? { get }
    func stitchSetGrouped(_ grouped: Bool)
    func stitchShowNotice(_ text: String)
}

@MainActor
final class StitchController {
    weak var delegate: StitchControllerDelegate?
    weak var coordinator: WorkspaceCoordinator?
    /// 持有会话适配器，随控制器同寿命。
    var strongRetainedAdapters: Any?

    private(set) var groupID: String
    let isDetached: Bool

    private(set) var apps: [HostedApp] = []
    private(set) var activeID: String?
    private(set) var isTrusted = AX.isTrusted
    private(set) var mode: HostMode = .standalone

    /// 本工具不依赖台前调度，始终以统一的多应用聚合切换逻辑工作。
    let stageEnabled = false
    let isGrouping = false

    var currentGroup: AppGroup { coordinator?.group(id: groupID) ?? .defaultGroup }
    var preferences: Preferences { coordinator?.preferences ?? Preferences() }
    var updates: UpdateChecker { coordinator?.updates ?? UpdateChecker(onChange: {}) }
    var activePID: pid_t? { activeID.flatMap { snapshots[$0]?.pid } }
    var currentHostFrame: NSRect? { delegate?.stitchPanel?.frame }
    var switchingTargetBundleID: String? { switchingTargetID }
    func isSwitchingTo(bundleID: String) -> Bool { switchingTargetID == bundleID }

    var onEscape: (() -> Void)? {
        get { coordinator?.onEscape }
        set { coordinator?.onEscape = newValue }
    }

    private let scanQueue = DispatchQueue(label: "windowcollector.scan", qos: .userInitiated)
    private let actionQueue = DispatchQueue(label: "windowcollector.action", qos: .userInteractive)
    private lazy var follow = FollowLoop { [weak self] in self?.handleFollow($0) }

    private var snapshots: [String: AppSnapshot] = [:]
    /// 当前应用窗口的实际位置。
    private var clientFrame: CGRect?
    /// 切换时沿用的窗口左上角。
    private var sharedOrigin: CGPoint?
    /// 由本应用设定或首次读到的窗口大小。与它不同的大小才是用户调整的，需要记住。
    private var knownSize: CGSize?
    /// 底板正在跟随的应用。
    private var followedID: String?
    private var isScanning = false
    private var needsRescan = false
    private var hostDrag: (window: AXRef, positions: LatestFrame<CGPoint>)?
    private var isDraggingHost: Bool { hostDrag != nil }
    private var isDraggingWindow: Bool {
        isDraggingHost || (mode == .stitched && followedID != nil && NSEvent.pressedMouseButtons & 1 != 0)
    }
    private var lastMove: TimeInterval = 0
    private var visibilityChecks = 0
    private var didInitialScan = false

    /// 串行切换事务：每次主动切换自增代次并取消上一次未完成的切换，确保永不乱序、永不先藏旧窗导致全部消失。
    private var switchGeneration = 0
    private var switchTask: Task<Void, Never>?
    private var adoptTask: Task<Void, Never>?
    private var switchingTargetID: String?
    private var switchingPreviousPID: pid_t?
    private var isSwitching: Bool { switchTask != nil }

    private var scanTimer: Timer?
    private var visibilityTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var inputMonitor: Any?
    private lazy var mouseMonitor = WindowMouseMonitor(controller: self)
    private var restoreFrame: CGRect?

    init(coordinator: WorkspaceCoordinator, groupID: String, isDetached: Bool = false) {
        self.coordinator = coordinator
        self.groupID = groupID
        self.isDetached = isDetached
        reloadAppsFromGroup()
    }

    private func reloadAppsFromGroup() {
        let group = currentGroup
        apps = group.apps.map { entry in
            var item = HostedApp(entry: entry, name: Self.displayName(entry.path))
            item.pid = snapshots[entry.bundleID]?.pid
            return item
        }
    }

    // MARK: - 状态

    func icon(for app: HostedApp) -> NSImage {
        NSWorkspace.shared.icon(forFile: app.entry.path)
    }

    private static func displayName(_ path: String) -> String {
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    // MARK: - 生命周期

    func start(initialHostOrigin: CGPoint? = nil) {
        if let initialHostOrigin {
            let size = CGSize(
                width: Metrics.railWidth + Metrics.standaloneContentSize.width,
                height: Metrics.standaloneContentSize.height
            )
            let hostAX = Screens.toAX(CGRect(origin: initialHostOrigin, size: size))
            sharedOrigin = Metrics.layout.client(in: hostAX).origin
        } else if let savedOrigin = currentGroup.sharedOrigin {
            sharedOrigin = savedOrigin
        }

        let center = NSWorkspace.shared.notificationCenter
        let handlers: [(Notification.Name, @MainActor (StitchController, pid_t) -> Void)] = [
            (NSWorkspace.didActivateApplicationNotification, { $0.applicationActivated($1) }),
            (NSWorkspace.didHideApplicationNotification, { $0.applicationHidden($1) }),
            (NSWorkspace.didUnhideApplicationNotification, { controller, _ in controller.scan() }),
            (NSWorkspace.didLaunchApplicationNotification, { controller, _ in controller.scan() }),
            (NSWorkspace.didTerminateApplicationNotification, { controller, _ in controller.scan() })
        ]
        for (name, handler) in handlers {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                MainActor.assumeIsolated {
                    if let self { handler(self, pid) }
                }
            })
        }
        inputMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow.boost() }
        }
        scanTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileActive() }
        }
        delegate?.stitchSetGrouped(false)
        setMode(.standalone)
        scan()
    }

    func shutdownSession(unhideGlobal: Bool) {
        cancelSwitch()
        rememberCurrentSize()
        activeID = nil
        scanTimer?.invalidate()
        scanTimer = nil
        visibilityTimer?.invalidate()
        visibilityTimer = nil
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        mouseMonitor.stop()
        stopFollowing()
        if unhideGlobal {
            for app in apps {
                if let pid = snapshots[app.id]?.pid, coordinator?.clearHiddenByUs(pid) != nil {
                    NSRunningApplication(processIdentifier: pid)?.unhide()
                }
            }
        }
    }

    private func cancelSwitch() {
        switchGeneration += 1
        switchTask?.cancel()
        switchTask = nil
        adoptTask?.cancel()
        adoptTask = nil
        switchingTargetID = nil
        switchingPreviousPID = nil
    }

    // MARK: - 分组切换与跨窗口让渡

    /// 原地切换到另一个分组：尽量保持窗口位置不动；若目标分组有运行中应用则直接无缝切过去，否则停留在独立空组面板。
    func switchToGroup(_ nextGroupID: String) {
        guard nextGroupID != groupID else { return }
        rememberCurrentSize()
        let oldAppIDs = apps.map(\.id)
        cancelSwitch()
        stopFollowing()

        // 保留当前窗口左上角作为新分组基准位置。
        if let currentClient = clientFrame {
            sharedOrigin = currentClient.origin
        } else if let hostFrame = delegate?.stitchPanel?.frame {
            sharedOrigin = Metrics.layout.client(in: Screens.toAX(hostFrame)).origin
        }

        groupID = nextGroupID
        activeID = nil
        clientFrame = nil
        restoreFrame = nil
        reloadAppsFromGroup()

        let running = AppScanner.runningApps()
        let runningByID = Dictionary(uniqueKeysWithValues: running.compactMap { app -> (String, NSRunningApplication)? in
            guard let id = app.bundleIdentifier else { return nil }
            return (id, app)
        })
        for index in apps.indices {
            apps[index].pid = runningByID[apps[index].id]?.processIdentifier
        }
        delegate?.stitchDidChange()

        let protected = coordinator?.protectedPIDs(excluding: self) ?? []
        let candidate = apps.first { entry in
            guard let proc = runningByID[entry.id] else { return false }
            return !protected.contains(proc.processIdentifier)
        } ?? apps.first { runningByID[$0.id] != nil }

        if let candidate {
            beginSwitch(to: candidate, preferredWindow: nil, extraHideBundleIDs: oldAppIDs)
        } else {
            // 新分组暂无运行中的应用：在原位置切到独立引导卡片，同时把切离的旧组应用收进后台。
            setMode(.standalone)
            coordinator?.collectGroupApps(oldAppIDs, excluding: self, skipFrontmost: false)
            scan()
        }
    }

    /// 当另一个并行分组窗口接管了同一个共享应用时，本窗口优雅让出跟随权（绝不隐藏该应用）。
    func yieldActiveAppIfMatches(bundleID: String, pid: pid_t) {
        guard activeID == bundleID || snapshots[bundleID]?.pid == pid else { return }
        if switchingTargetID == bundleID { cancelSwitch() }
        guard activeID == bundleID else { return }
        rememberCurrentSize()
        stopFollowing()
        activeID = nil
        clientFrame = nil
        let protected = coordinator?.protectedPIDs(excluding: self) ?? []
        if let next = apps.first(where: { item in
            item.id != bundleID && canShow(item) && !(snapshots[item.id].map { protected.contains($0.pid) } ?? false)
        }) {
            activate(next.id)
        } else {
            setMode(.standalone)
            delegate?.stitchDidChange()
        }
    }

    // MARK: - 扫描

    func scan() {
        guard scanTimer?.isValid == true else { return }
        let trusted = AX.isTrusted
        if trusted != isTrusted {
            isTrusted = trusted
            updateMouseMonitor()
            delegate?.stitchDidChange()
        }
        guard trusted else { return }
        guard !isScanning else {
            needsRescan = true
            return
        }
        isScanning = true
        let running = AppScanner.runningApps()
        let hostedSnapshot = apps
        let targets = hostedSnapshot.compactMap { app -> AppScanner.Target? in
            guard let process = running.first(where: { $0.bundleIdentifier == app.id }) else { return nil }
            let current = snapshots[app.id].flatMap { $0.pid == process.processIdentifier ? $0.window?.ref : nil }
            return AppScanner.Target(bundleID: app.id, pid: process.processIdentifier, current: current)
        }
        scanQueue.async { [weak self] in
            let result = AppScanner.snapshots(of: targets)
            let badges = AppScanner.dockBadges(for: hostedSnapshot)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.merge(result, badges: badges) }
            }
        }
    }

    private func merge(_ found: [AppSnapshot], badges: [String: DockBadge]) {
        isScanning = false
        guard scanTimer?.isValid == true else { return }
        let previousWindow = activeID.flatMap { snapshots[$0]?.window }
        var merged: [String: AppSnapshot] = [:]
        var validByPID: [pid_t: String] = [:]
        for item in found {
            validByPID[item.pid] = item.bundleID
            if item.window == nil, let cached = coordinator?.isHiddenByUs(item.pid), cached.bundleID == item.bundleID {
                merged[item.bundleID] = AppSnapshot(bundleID: item.bundleID, pid: item.pid, window: cached.window)
            } else {
                merged[item.bundleID] = item
            }
        }
        snapshots = merged
        coordinator?.pruneHiddenByUs(validBundleIDsByPID: validByPID)

        let previous = apps
        for index in apps.indices {
            let id = apps[index].id
            let pid = snapshots[id]?.pid
            apps[index].pid = pid
            apps[index].dockBadge = badges[id]
            apps[index].runState = computeRunState(id: id, pid: pid)
        }
        let isFirst = !didInitialScan
        didInitialScan = true

        if !isSwitching {
            if let activeID, snapshots[activeID] == nil {
                if NSApp.isActive || mode == .stitched {
                    activateFallback()
                } else {
                    self.activeID = nil
                    hideHost()
                }
            } else if let activeID, let window = snapshots[activeID]?.window,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshots[activeID]?.pid,
                      previousWindow.map({ !CFEqual(window.ref.element, $0.ref.element) }) ?? true {
                alignAndAttach(window, id: activeID, pid: snapshots[activeID]!.pid)
            }
            if isFirst {
                let protected = coordinator?.protectedPIDs(excluding: self) ?? []
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let preferredLast = currentGroup.lastActiveAppID.flatMap { lastID in
                    apps.first { $0.id == lastID && canShow($0) && !(snapshots[$0.id].map { protected.contains($0.pid) } ?? false) }
                }
                let initial = preferredLast
                    ?? apps.first { snapshots[$0.id]?.pid == frontPID && canShow($0) && !(snapshots[$0.id].map { protected.contains($0.pid) } ?? false) }
                    ?? apps.first { canShow($0) && !(snapshots[$0.id].map { protected.contains($0.pid) } ?? false) }
                if let initial { activate(initial.id) }
            } else {
                reconcileActive()
            }
        }

        if apps != previous || isFirst { delegate?.stitchDidChange() }
        if needsRescan {
            needsRescan = false
            scan()
        }
    }

    private func activateFallback() {
        activeID = nil
        clientFrame = nil
        stopFollowing()
        let protected = coordinator?.protectedPIDs(excluding: self) ?? []
        if let next = apps.first(where: { item in
            canShow(item) && !(snapshots[item.id].map { protected.contains($0.pid) } ?? false)
        }) ?? apps.first(where: { $0.pid != nil && !protected.contains($0.pid!) }) {
            activate(next.id)
        } else {
            setMode(.standalone)
            delegate?.stitchDidChange()
        }
    }

    private func canShow(_ app: HostedApp) -> Bool {
        guard let snapshot = snapshots[app.id] else { return false }
        return snapshot.window != nil || coordinator?.isHiddenByUs(snapshot.pid) != nil
    }

    private func reconcileActive() {
        if isDraggingHost, NSEvent.pressedMouseButtons & 1 == 0 { hostDrag = nil }
        guard !isSwitching, !isDraggingWindow else { return }

        // 兜底自愈：若用户通过 Dock / ⌘Tab / Spotlight 切到了本组内其他应用而错过通知或唤醒延迟，自动同步侧栏与底板。
        if adoptTask == nil,
           let front = NSWorkspace.shared.frontmostApplication, !front.isHidden,
           let frontID = front.bundleIdentifier, frontID != activeID,
           apps.contains(where: { $0.id == frontID }) {
            let protected = coordinator?.protectedPIDs(excluding: self) ?? []
            if !protected.contains(front.processIdentifier) {
                adoptExternalActivation(id: frontID, pid: front.processIdentifier)
                return
            }
        }

        guard let activeID, let snapshot = snapshots[activeID] else { return }
        guard let app = NSRunningApplication(processIdentifier: snapshot.pid), !app.isTerminated, !app.isHidden,
              snapshot.window != nil else {
            if mode == .stitched { hideHost() }
            return
        }
        if visibilityChecks == 0 { checkVisibility(delays: [0]) }
    }

    // MARK: - 切换（事务式、跨窗口安全）

    func activate(position: Int) {
        guard apps.indices.contains(position) else { return }
        activate(apps[position].id)
    }

    func activate(_ id: String) {
        guard let hosted = apps.first(where: { $0.id == id }) else { return }
        coordinator?.markFocused(self)
        guard isTrusted else {
            setMode(.standalone)
            return
        }
        rememberCurrentSize()
        hostDrag = nil

        if id == activeID, !isSwitching,
           let snapshot = snapshots[id], let window = snapshot.window,
           let app = NSRunningApplication(processIdentifier: snapshot.pid),
           !app.isTerminated, !app.isHidden, !window.isMinimized, !window.isFullScreen {
            let frame = clientFrame ?? window.frame
            if !app.isActive {
                _ = app.activate(options: [.activateIgnoringOtherApps])
            }
            actionQueue.async { AX.raise(window.ref.element) }
            attachHost(to: window, frame: frame)
            if let number = window.number {
                follow.setWindowNumber(number)
                delegate?.stitchOrderHost(below: number)
            }
            orderHost()
            delegate?.stitchDidChange()
            return
        }

        beginSwitch(to: hosted, preferredWindow: nil, extraHideBundleIDs: [])
    }

    private func beginSwitch(to hosted: HostedApp, preferredWindow: AXRef?, extraHideBundleIDs: [String]) {
        cancelSwitch()
        let token = switchGeneration
        let id = hosted.id
        switchingTargetID = id
        switchingPreviousPID = activeID.flatMap { snapshots[$0]?.pid }

        let baselineOrigin = clientFrame?.origin ?? sharedOrigin
        let baselineSize = clientFrame?.size ?? currentGroup.sharedWindowSize

        let existingRunning = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { !$0.isTerminated }
        let cachedSnapshot = snapshots[id]
        let cachedHidden = existingRunning.flatMap { coordinator?.isHiddenByUs($0.processIdentifier) }
        let wasRunning = existingRunning != nil

        if let running = existingRunning {
            let preWindow = cachedSnapshot?.window ?? cachedHidden?.window
            if let preWindow, let preFrame = computeSharedFrame(fallback: preWindow.frame, origin: baselineOrigin, size: baselineSize) {
                let isHidden = running.isHidden
                let ref = preWindow.ref
                actionQueue.async {
                    let element = isHidden ? preWindow.windowWhileHidden() : ref.element
                    guard let element else { return }
                    if let current = AX.frame(element), !current.isClose(to: preFrame, within: 2) {
                        AX.setFrame(preFrame, of: element)
                    }
                    if AX.bool(element, kAXMinimizedAttribute) {
                        AX.setBool(false, kAXMinimizedAttribute, of: element)
                    }
                }
            }
        }

        if let running = existingRunning {
            if running.isHidden { running.unhide() }
            _ = running.activate(options: [.activateIgnoringOtherApps])
        }
        let appURL = existingRunning?.bundleURL ?? URL(fileURLWithPath: hosted.entry.path)
        let openConfig = NSWorkspace.OpenConfiguration()
        openConfig.activates = true
        openConfig.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig, completionHandler: nil)

        let startedAt = Date()
        switchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let timeout: TimeInterval = wasRunning ? 3.5 : 15.0
            let deadline = startedAt.addingTimeInterval(timeout)
            var nudgedReopen = false
            var nudgedActivate = false

            while Date() < deadline {
                guard !Task.isCancelled, self.switchGeneration == token else { return }
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated }) {
                    if app.isHidden { app.unhide() }
                    let pid = app.processIdentifier
                    let currentRef = preferredWindow ?? self.snapshots[id].flatMap { $0.pid == pid ? $0.window?.ref : nil }
                    let fresh = await Task.detached(priority: .userInitiated) {
                        AppScanner.snapshot(bundleID: id, pid: pid, current: currentRef)
                    }.value
                    guard !Task.isCancelled, self.switchGeneration == token else { return }

                    if let freshWindow = fresh.window {
                        if freshWindow.isMinimized {
                            await Task.detached(priority: .userInitiated) {
                                AX.setBool(false, kAXMinimizedAttribute, of: freshWindow.ref.element)
                            }.value
                        } else if freshWindow.isFullScreen {
                            if !app.isActive { _ = app.activate(options: [.activateIgnoringOtherApps]) }
                            self.snapshots[id] = fresh
                            self.coordinator?.clearHiddenByUs(pid)
                            self.activeID = id
                            self.clearSwitchState()
                            self.hideHost()
                            self.delegate?.stitchDidChange()
                            return
                        } else {
                            let targetFrame = self.computeSharedFrame(
                                fallback: freshWindow.frame,
                                origin: baselineOrigin,
                                size: baselineSize
                            ) ?? freshWindow.frame

                            let aligned = await Task.detached(priority: .userInitiated) { () -> (CGRect, Int?) in
                                let el = freshWindow.ref.element
                                if let cur = AX.frame(el), !cur.isClose(to: targetFrame, within: 2) {
                                    AX.setFrame(targetFrame, of: el)
                                }
                                AX.raise(el)
                                return (AX.frame(el) ?? targetFrame, AX.windowID(el))
                            }.value
                            guard !Task.isCancelled, self.switchGeneration == token else { return }

                            if !app.isActive && !nudgedActivate {
                                nudgedActivate = true
                                app.unhide()
                                _ = app.activate(options: [.activateIgnoringOtherApps])
                                NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig, completionHandler: nil)
                            }

                            for attempt in 0..<40 {
                                guard !Task.isCancelled, self.switchGeneration == token else { return }
                                if app.isActive && !app.isHidden { break }
                                if attempt == 8 {
                                    app.unhide()
                                    _ = app.activate(options: [.activateIgnoringOtherApps])
                                    NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig, completionHandler: nil)
                                }
                                try? await Task.sleep(nanoseconds: 25_000_000)
                            }
                            guard !Task.isCancelled, self.switchGeneration == token else { return }

                            let finalFrame = aligned.0
                            let committedNumber = aligned.1 ?? freshWindow.number
                            let committedWindow = AppWindow(
                                ref: freshWindow.ref,
                                frame: finalFrame,
                                isMinimized: false,
                                isFullScreen: false,
                                number: committedNumber,
                                minimizeButton: freshWindow.minimizeButton,
                                isSingleStandardWindow: freshWindow.isSingleStandardWindow
                            )
                            self.commitSwitch(id: id, pid: pid, window: committedWindow, frame: finalFrame, extraHideBundleIDs: extraHideBundleIDs)
                            return
                        }
                    } else if !nudgedReopen && Date().timeIntervalSince(startedAt) > 0.45 {
                        nudgedReopen = true
                        NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig, completionHandler: nil)
                    }
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }

            guard !Task.isCancelled, self.switchGeneration == token else { return }
            self.clearSwitchState()
            self.delegate?.stitchShowNotice("未能切换到「\(hosted.name)」，请确认它已打开主窗口")
            self.reconcileActive()
        }
    }

    /// 只有目标应用已确认出现、对齐并绑定到底板后，才隐藏本组其余应用（且绝不隐藏其他并行分组窗口正在展示的应用）。
    /// 应用自身的运行态（不随当前是否前台激活变化）：有存活窗口即「运行中」，仅进程驻留后台/关窗/最小化为「后台运行中」，无进程为「未运行」。
    private func computeRunState(id: String, pid: pid_t?) -> AppRunState {
        guard let pid, let proc = NSRunningApplication(processIdentifier: pid), !proc.isTerminated else {
            return .stopped
        }
        // 被 WindowCollector 托管收纳在后台但拥有窗口的应用，仍属于正常运行中；若用户手动隐藏/最小化或无主窗口，则归为后台运行中。
        let window = snapshots[id]?.window ?? coordinator?.isHiddenByUs(pid)?.window
        if let window, !window.isMinimized {
            if proc.isHidden && coordinator?.isHiddenByUs(pid) == nil {
                return .background
            }
            return .running
        }
        return .background
    }

    private func refreshAppRunStates() {
        for index in apps.indices {
            let id = apps[index].id
            let pid = snapshots[id]?.pid
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated })?.processIdentifier
            apps[index].pid = pid
            apps[index].runState = computeRunState(id: id, pid: pid)
        }
    }

    private func commitSwitch(id: String, pid: pid_t, window: AppWindow, frame: CGRect, extraHideBundleIDs: [String]) {
        snapshots[id] = AppSnapshot(bundleID: id, pid: pid, window: window)
        coordinator?.clearHiddenByUs(pid)
        activeID = id
        sharedOrigin = frame.origin
        coordinator?.saveGroupLastActive(id, for: groupID)
        coordinator?.saveGroupLayout(
            origin: frame.origin,
            size: currentGroup.sharedWindowSize == nil ? frame.size : nil,
            for: groupID
        )
        clearSwitchState()
        coordinator?.notifyAppClaimed(bundleID: id, pid: pid, by: self)
        attachHost(to: window, frame: frame)
        if let number = window.number {
            follow.setWindowNumber(number)
            delegate?.stitchOrderHost(below: number)
        }
        orderHost()
        // 目标窗口已确认可见并贴合，隐藏本组其余非前台、非跨组保护的应用（兼容多独立窗口同时启动）。
        hideOtherHostedApps(except: id, extraBundleIDs: extraHideBundleIDs)
        refreshAppRunStates()
        delegate?.stitchDidChange()
    }

    private func clearSwitchState() {
        switchTask = nil
        switchingTargetID = nil
        switchingPreviousPID = nil
    }

    private func computeSharedFrame(fallback: CGRect?, origin: CGPoint?, size: CGSize?) -> CGRect? {
        guard let resolvedOrigin = origin ?? fallback?.origin,
              let resolvedSize = size ?? fallback?.size else { return nil }
        return fitted(CGRect(origin: resolvedOrigin, size: resolvedSize))
    }

    private func sharedFrame(for window: AppWindow) -> CGRect {
        fitted(CGRect(
            origin: sharedOrigin ?? window.frame.origin,
            size: currentGroup.sharedWindowSize ?? window.frame.size
        ))
    }

    private func alignAndAttach(_ window: AppWindow, id: String, pid: pid_t) {
        let target = sharedFrame(for: window)
        if currentGroup.sharedWindowSize == nil { coordinator?.saveGroupWindowSize(target.size, for: groupID) }
        sharedOrigin = target.origin
        clientFrame = target
        lastMove = 0
        coordinator?.notifyAppClaimed(bundleID: id, pid: pid, by: self)
        actionQueue.async {
            if AX.frame(window.ref.element) != target {
                AX.setFrame(target, of: window.ref.element)
            }
            AX.raise(window.ref.element)
        }
        attachHost(to: window, frame: target)
        if let number = AX.windowID(window.ref.element) ?? window.number {
            follow.setWindowNumber(number)
            delegate?.stitchOrderHost(below: number)
        }
        orderHost()
        hideOtherHostedApps(except: id, extraBundleIDs: [])
    }

    private func hideOtherHostedApps(except activeBundleID: String, extraBundleIDs: [String] = []) {
        var protected = coordinator?.protectedPIDs(excluding: self) ?? []
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           frontPID != activePID {
            protected.insert(frontPID)
        }
        let candidateIDs = Set(apps.map(\.id)).union(extraBundleIDs).subtracting([activeBundleID])
        let pids: [pid_t] = candidateIDs.compactMap { bundleID in
            let pid = snapshots[bundleID]?.pid
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated })?.processIdentifier
            guard let pid, !protected.contains(pid) else { return nil }
            return pid
        }
        hide(pids)
    }

    private func hide(_ pids: [pid_t]) {
        var needProbe: [(bundleID: String, pid: pid_t)] = []
        for pid in pids {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated, !app.isHidden,
                  let id = app.bundleIdentifier else { continue }
            if let snapshot = snapshots[id], snapshot.pid == pid {
                guard let window = snapshot.window, !window.isMinimized else { continue }
                coordinator?.markHiddenByUs(pid, snapshot: snapshot)
                app.hide()
            } else if let cached = coordinator?.isHiddenByUs(pid), let window = cached.window, !window.isMinimized {
                app.hide()
            } else {
                needProbe.append((id, pid))
            }
        }
        guard !needProbe.isEmpty else { return }
        Task { @MainActor [weak self] in
            let probed = await Task.detached(priority: .userInitiated) {
                needProbe.map { AppScanner.snapshot(bundleID: $0.bundleID, pid: $0.pid, current: nil) }
            }.value
            guard let self else { return }
            let liveProtected = self.coordinator?.protectedPIDs(excluding: self) ?? []
            for snap in probed {
                guard snap.bundleID != self.activeID,
                      !liveProtected.contains(snap.pid),
                      let app = NSRunningApplication(processIdentifier: snap.pid),
                      !app.isTerminated, !app.isHidden,
                      let window = snap.window, !window.isMinimized else { continue }
                self.snapshots[snap.bundleID] = snap
                self.coordinator?.markHiddenByUs(snap.pid, snapshot: snap)
                app.hide()
            }
            self.refreshAppRunStates()
            self.delegate?.stitchDidChange()
        }
    }

    private func attachHost(to window: AppWindow, frame: CGRect) {
        clientFrame = frame
        setMode(.stitched)
        followedID = activeID
        knownSize = frame.size
        follow.start(window.ref)
    }

    private func stopFollowing() {
        hostDrag = nil
        followedID = nil
        follow.stop()
    }

    private func checkVisibility(delays: [TimeInterval]) {
        guard let id = activeID, let delay = delays.first else { return }
        visibilityChecks += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.visibilityChecks -= 1
            guard !self.isSwitching, self.activeID == id,
                  let snapshot = self.snapshots[id], let window = snapshot.window else { return }
            if self.isDraggingWindow || ProcessInfo.processInfo.systemUptime - self.lastMove < 0.5 {
                self.checkVisibility(delays: [0.3])
                return
            }
            guard let app = NSRunningApplication(processIdentifier: snapshot.pid),
                  !app.isTerminated, !app.isHidden else {
                if self.mode == .stitched { self.hideHost() }
                return
            }
            let ref = window.ref
            let fallbackNumber = window.number
            let remaining = Array(delays.dropFirst())
            Task { @MainActor [weak self] in
                let probed = await Task.detached(priority: .userInitiated) { () -> (frame: CGRect?, minimized: Bool, fullScreen: Bool, winID: Int?) in
                    let el = ref.element
                    return (
                        AX.frame(el),
                        AX.bool(el, kAXMinimizedAttribute),
                        AX.bool(el, "AXFullScreen"),
                        AX.windowID(el) ?? fallbackNumber
                    )
                }.value
                guard let self, !self.isSwitching, self.activeID == id,
                      let currentSnap = self.snapshots[id], currentSnap.pid == snapshot.pid,
                      let currentWindow = currentSnap.window,
                      let host = self.delegate?.stitchPanel else { return }
                guard !probed.minimized, !probed.fullScreen else {
                    if self.mode == .stitched { self.hideHost() }
                    return
                }
                guard let frame = probed.frame else {
                    if !remaining.isEmpty { self.checkVisibility(delays: remaining) }
                    return
                }
                let shown = StageGrouper.presentation(pid: snapshot.pid, windowID: probed.winID, frame: frame, host: host)
                if let number = shown.client {
                    if self.mode != .stitched || self.followedID != id { self.attachHost(to: currentWindow, frame: frame) }
                    self.follow.setWindowNumber(number)
                    self.delegate?.stitchOrderHost(below: number)
                } else if remaining.isEmpty, self.mode != .hidden {
                    let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid
                    if !isFront { self.hideHost() }
                }
                if !remaining.isEmpty { self.checkVisibility(delays: remaining) }
            }
        }
    }

    private func orderHost() {
        checkVisibility(delays: [0, 0.1, 0.25, 0.45])
    }

    private func applicationActivated(_ pid: pid_t) {
        if pid == ProcessInfo.processInfo.processIdentifier { return }

        if isSwitching {
            let activated = NSRunningApplication(processIdentifier: pid)
            let isTarget = activated?.bundleIdentifier == switchingTargetID
            let isRegularThirdParty = activated?.activationPolicy == .regular
            let isSiblingSession = coordinator?.isAnyOtherSessionSwitching(to: pid, excluding: self) ?? false
            if isRegularThirdParty && !isTarget && !isSiblingSession && pid != switchingPreviousPID {
                cancelSwitch()
            }
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isSwitching,
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == pid else { return }
            guard let id = front.bundleIdentifier, self.apps.contains(where: { $0.id == id }) else {
                self.reconcileActive()
                return
            }
            // 若该应用已由另一个并行分组窗口作为当前活跃窗口展示，不抢夺它的控制权。
            if let protected = self.coordinator?.protectedPIDs(excluding: self), protected.contains(pid), id != self.activeID {
                return
            }
            if id == self.activeID, self.snapshots[id]?.window != nil, !front.isHidden {
                self.coordinator?.markFocused(self)
                self.orderHost()
                self.hideOtherHostedApps(except: id)
                self.refreshAppRunStates()
                self.delegate?.stitchDidChange()
                return
            }
            self.adoptExternalActivation(id: id, pid: pid)
        }
    }

    private func adoptExternalActivation(id: String, pid: pid_t) {
        adoptTask?.cancel()
        rememberCurrentSize()
        // 先立即更新侧栏选中态，让 Dock 切换时侧栏高亮零延迟跟手，再在后台轮询拿鲜活窗口完成对齐贴合。
        coordinator?.clearHiddenByUs(pid)
        coordinator?.markFocused(self)
        if let existing = snapshots[id], existing.pid == pid, let window = existing.window,
           !window.isFullScreen,
           NSRunningApplication(processIdentifier: pid)?.isHidden == false {
            activeID = id
            alignAndAttach(window, id: id, pid: pid)
            refreshAppRunStates()
            delegate?.stitchDidChange()
            return
        }
        activeID = id
        refreshAppRunStates()
        delegate?.stitchDidChange()

        adoptTask = Task { @MainActor [weak self] in
            defer { self?.adoptTask = nil }
            let deadline = Date(timeIntervalSinceNow: 1.8)
            while Date() < deadline {
                guard let self, !Task.isCancelled, !self.isSwitching else { return }
                guard let front = NSWorkspace.shared.frontmostApplication,
                      front.processIdentifier == pid else { return }
                if !front.isHidden {
                    let fresh = await Task.detached(priority: .userInitiated) {
                        AppScanner.snapshot(bundleID: id, pid: pid, current: nil)
                    }.value
                    guard !Task.isCancelled, !self.isSwitching,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    if let window = fresh.window {
                        self.snapshots[id] = fresh
                        self.coordinator?.clearHiddenByUs(pid)
                        self.activeID = id
                        if window.isFullScreen {
                            self.hideHost()
                        } else {
                            self.alignAndAttach(window, id: id, pid: pid)
                        }
                        self.refreshAppRunStates()
                        self.delegate?.stitchDidChange()
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
    }

    private func applicationHidden(_ pid: pid_t) {
        guard !isSwitching, coordinator?.isHiddenByUs(pid) == nil,
              let activeID, snapshots[activeID]?.pid == pid else { return }
        hideHost()
    }

    private func hideHost() {
        rememberCurrentSize()
        stopFollowing()
        setMode(.hidden)
    }

    private func setMode(_ next: HostMode) {
        if mode != next {
            mode = next
            if next != .hidden { delegate?.stitchSetGrouped(false) }
            updateMouseMonitor()
        }
        applyHost()
    }

    private func applyHost(dragging: Bool = false) {
        let frame = mode == .stitched ? clientFrame.map(host(for:)) : nil
        delegate?.stitchApplyHost(mode: mode, frame: frame, dragging: dragging)
    }

    func showMain() {
        coordinator?.markFocused(self)
        if let id = activeID ?? (apps.first(where: canShow) ?? apps.first)?.id {
            activate(id)
        } else {
            setMode(.standalone)
        }
    }

    func returnFocus() {
        guard !isSwitching, mode == .stitched, let activeID else { return }
        activate(activeID)
    }

    func reorder() { orderHost() }

    func reorderNow() {
        guard mode == .stitched, !isSwitching, let activeID,
              let snapshot = snapshots[activeID], let window = snapshot.window,
              let host = delegate?.stitchPanel else {
            return
        }
        let frame = clientFrame ?? window.frame
        guard let number = StageGrouper.presentation(pid: snapshot.pid, windowID: window.number, frame: frame, host: host).client ?? window.number else {
            return
        }
        delegate?.stitchOrderHost(below: number)
    }

    // MARK: - 拖入监测支持

    private func updateMouseMonitor() {
        if isTrusted && (mode == .stitched || mode == .standalone) { mouseMonitor.start() }
        else { mouseMonitor.stop() }
    }

    var dropHost: NSPanel? {
        guard isTrusted, !isSwitching, !isDraggingHost, mode != .hidden,
              let host = delegate?.stitchPanel, host.isVisible, NSApp.keyWindow == nil else { return nil }
        return host
    }

    var dropRail: RailView? { delegate?.stitchRail }
    var dropClientID: Int? {
        guard mode == .stitched, let activeID, let window = snapshots[activeID]?.window else { return nil }
        return AX.windowID(window.ref.element) ?? window.number
    }

    // MARK: - 位置同步

    func titleCandidate(pid: pid_t, point: CGPoint) -> AXRef? {
        guard mode == .stitched, !isSwitching, !isDraggingHost,
              let activeID, followedID == activeID, let snapshot = snapshots[activeID], snapshot.pid == pid,
              let frame = clientFrame, frame.contains(point), point.y - frame.minY < 64 else { return nil }
        return snapshot.window?.ref
    }

    func toggleZoom(window: AXRef) {
        guard mode == .stitched, !isSwitching, !isDraggingHost, let frame = clientFrame,
              let activeID, followedID == activeID, let snapshot = snapshots[activeID],
              NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid,
              let current = snapshot.window, CFEqual(window.element, current.ref.element) else { return }
        let screen = Screens.visibleAXFrame(containing: frame)
        let target = fitted(Metrics.layout.toggleZoom(frame, in: screen, restoring: &restoreFrame))
        guard target != frame else { return }
        sharedOrigin = target.origin
        clientFrame = target
        lastMove = ProcessInfo.processInfo.systemUptime
        follow.zoom(from: frame, to: target, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func handleFollow(_ event: FollowLoop.Event) {
        guard !isSwitching, mode == .stitched, followedID == activeID else { return }
        switch event {
        case .zooming(let frame):
            delegate?.stitchApplyHost(mode: .stitched, frame: host(for: frame), dragging: false)
        case .moved(let frame, let dragging):
            sharedOrigin = frame.origin
            clientFrame = frame
            lastMove = ProcessInfo.processInfo.systemUptime
            applyHost(dragging: dragging)
        case .settled(let frame):
            guard !isDraggingHost, frame == clientFrame else { return }
            guard !fitClient(from: frame) else { return }
            rememberCurrentSize()
        case .minimized:
            hideHost()
        case .lost:
            hideHost()
            scan()
        }
    }

    func beginHostDrag() {
        guard mode == .stitched, !isSwitching, let activeID, followedID == activeID,
              let window = snapshots[activeID]?.window else { return }
        coordinator?.markFocused(self)
        hostDrag = (window.ref, LatestFrame())
        follow.boost()
    }

    func dragHost(toAppKit frame: CGRect) {
        guard let hostDrag, !isSwitching else { return }
        let origin = Metrics.layout.client(in: Screens.toAX(frame)).origin
        guard hostDrag.positions.offer(origin) else { return }
        actionQueue.async {
            guard let point = hostDrag.positions.take() else { return }
            AX.setPosition(point, of: hostDrag.window.element)
        }
    }

    func endHostDrag() {
        guard isDraggingHost else { return }
        hostDrag = nil
        actionQueue.async { [follow] in follow.boost() }
    }

    func screensChanged() {
        if mode == .stitched, let clientFrame { fitClient(from: clientFrame) }
    }

    private func rememberCurrentSize() {
        guard mode == .stitched, followedID == activeID, let frame = clientFrame,
              let activeID, let window = snapshots[activeID]?.window,
              !AX.bool(window.ref.element, "AXFullScreen") else { return }
        let sizeChanged = knownSize.map { $0 != frame.size } ?? false
        if sizeChanged { knownSize = frame.size }
        coordinator?.saveGroupLayout(origin: frame.origin, size: sizeChanged ? frame.size : nil, for: groupID)
    }

    @discardableResult
    private func fitClient(from frame: CGRect) -> Bool {
        guard let activeID, let window = snapshots[activeID]?.window else { return false }
        let target = fitted(frame)
        guard !target.isClose(to: frame, within: 1) else { return false }
        actionQueue.async { AX.setFrame(target, of: window.ref.element) }
        follow.boost()
        return true
    }

    private func host(for client: CGRect) -> CGRect {
        Metrics.layout.host(around: client)
    }

    private func fitted(_ client: CGRect) -> CGRect {
        let client = CGRect(
            origin: client.origin,
            size: CGSize(width: max(client.width, Metrics.minClient.width), height: max(client.height, Metrics.minClient.height))
        )
        return Metrics.layout.fit(client, in: Screens.visibleAXFrame(containing: client))
    }

    // MARK: - 应用列表

    func add(_ url: URL, dropped: AXRef? = nil, opening: Bool = true, at index: Int? = nil) {
        coordinator?.markFocused(self)
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            delegate?.stitchShowNotice("无法识别这个应用")
            return
        }
        guard bundleID != Bundle.main.bundleIdentifier else { return }
        if dropped != nil, mode == .standalone, let host = dropHost {
            let content = Metrics.layout.client(in: Screens.toAX(host.frame))
            sharedOrigin = content.origin
            if currentGroup.sharedWindowSize == nil { coordinator?.saveGroupWindowSize(content.size, for: groupID) }
        }
        if !apps.contains(where: { $0.id == bundleID }) {
            let entry = HostedAppEntry(bundleID: bundleID, path: url.path)
            let runningProc = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
            let pid = runningProc?.processIdentifier
            let state: AppRunState = runningProc == nil ? .stopped : .running
            let app = HostedApp(entry: entry, name: Self.displayName(url.path), pid: pid, runState: state)
            apps.insert(app, at: min(index ?? apps.count, apps.count))
            persistApps()
            // 静默加入已运行的应用时，如果本组当前已贴合其他应用，立即把它收进后台（不拉起、不抢焦点）。
            if !opening, mode == .stitched, activeID != bundleID, let pid {
                let protected = coordinator?.protectedPIDs(excluding: self) ?? []
                if !protected.contains(pid) {
                    hide([pid])
                    refreshAppRunStates()
                }
            }
            delegate?.stitchDidChange()
        }
        guard opening else {
            scan()
            return
        }
        if let hosted = apps.first(where: { $0.id == bundleID }) {
            beginSwitch(to: hosted, preferredWindow: dropped, extraHideBundleIDs: [])
        }
    }

    func releaseToDesktop(_ id: String, at point: CGPoint) {
        coordinator?.markFocused(self)
        let wasActive = activeID == id
        if wasActive {
            rememberCurrentSize()
            stopFollowing()
            activeID = nil
            clientFrame = nil
        }
        if switchingTargetID == id { cancelSwitch() }

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { !$0.isTerminated }
        let cached = snapshots.removeValue(forKey: id)
        if let pid = running?.processIdentifier ?? cached?.pid {
            coordinator?.clearHiddenByUs(pid)
        }
        apps.removeAll { $0.id == id }
        persistApps()
        delegate?.stitchDidChange()

        if let running {
            running.unhide()
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main {
                let drop = Screens.toAX(CGRect(origin: point, size: .zero)).origin
                let visible = Screens.toAX(screen.visibleFrame)
                let pid = running.processIdentifier
                let cachedRef = cached?.window?.ref
                Task { @MainActor in
                    for _ in 0..<25 {
                        if running.isTerminated { return }
                        if running.isHidden { running.unhide() }
                        let fresh = await Task.detached(priority: .userInitiated) {
                            AppScanner.snapshot(bundleID: id, pid: pid, current: cachedRef)
                        }.value
                        if let window = fresh.window, !window.isFullScreen {
                            await Task.detached(priority: .userInitiated) {
                                let ref = window.ref.element
                                if window.isMinimized { AX.setBool(false, kAXMinimizedAttribute, of: ref) }
                                let frame = AX.frame(ref) ?? window.frame
                                AX.setPosition(WindowDrag.desktopOrigin(at: drop, size: frame.size, visible: visible), of: ref)
                                AX.raise(ref)
                            }.value
                            return
                        }
                        try? await Task.sleep(nanoseconds: 30_000_000)
                    }
                }
            }
        }

        if wasActive {
            activateFallback()
        } else {
            reorderNow()
        }
    }

    func remove(_ id: String) {
        coordinator?.markFocused(self)
        if switchingTargetID == id { cancelSwitch() }
        apps.removeAll { $0.id == id }
        let pid = snapshots.removeValue(forKey: id)?.pid
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated })?.processIdentifier
        if let pid, coordinator?.clearHiddenByUs(pid) != nil {
            NSRunningApplication(processIdentifier: pid)?.unhide()
        }
        persistApps()
        if activeID == id {
            activateFallback()
        } else {
            delegate?.stitchDidChange()
            reorderNow()
        }
    }

    /// 将应用隐藏到后台；若正是当前前台应用则平滑切到组内下一可用应用。
    func hideApp(_ id: String) {
        coordinator?.markFocused(self)
        guard let proc = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated }) else {
            return
        }
        if activeID == id {
            rememberCurrentSize()
            stopFollowing()
            activeID = nil
            clientFrame = nil
        }
        let pid = proc.processIdentifier
        // 用户主动隐藏到后台不记入 hiddenByUs，使状态灯准确切换为「后台运行中（琥珀点）」。
        coordinator?.clearHiddenByUs(pid)
        proc.hide()
        refreshAppRunStates()
        if activeID == nil {
            let protected = coordinator?.protectedPIDs(excluding: self) ?? []
            if let next = apps.first(where: { $0.id != id && canShow($0) && !(snapshots[$0.id].map { protected.contains($0.pid) } ?? false) }) {
                activate(next.id)
            } else {
                setMode(.standalone)
                delegate?.stitchDidChange()
            }
        } else {
            delegate?.stitchDidChange()
        }
    }

    /// 退出（或强制退出）指定应用进程，但不从当前分组移除图标。
    func quitApp(_ id: String, force: Bool = false) {
        coordinator?.markFocused(self)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
        guard !running.isEmpty else { return }
        if switchingTargetID == id { cancelSwitch() }
        let wasActive = activeID == id
        if wasActive {
            rememberCurrentSize()
            stopFollowing()
            activeID = nil
            clientFrame = nil
        }
        for proc in running {
            coordinator?.clearHiddenByUs(proc.processIdentifier)
            if force { _ = proc.forceTerminate() } else { _ = proc.terminate() }
        }
        snapshots.removeValue(forKey: id)
        refreshAppRunStates()
        if wasActive {
            activateFallback()
        } else {
            delegate?.stitchDidChange()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.scan() }
    }

    func move(_ id: String, to index: Int) {
        apps.move(id: id, to: index)
        persistApps()
        delegate?.stitchDidChange()
    }

    private func persistApps() {
        coordinator?.saveGroupApps(apps.map(\.entry), for: groupID)
    }
}

@MainActor
enum Screens {
    private static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func toAppKit(_ rect: CGRect) -> CGRect {
        rect.flipped(primaryHeight: primaryHeight)
    }

    static func toAX(_ rect: CGRect) -> CGRect {
        rect.flipped(primaryHeight: primaryHeight)
    }

    static func visibleAXFrame(containing rect: CGRect) -> CGRect {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let area = toAX(screen.frame).intersection(rect)
            return area.isNull ? 0 : area.width * area.height
        }
        let best = NSScreen.screens.max { overlap($0) < overlap($1) }
        let screen = best.flatMap { overlap($0) > 0 ? $0 : nil } ?? NSScreen.screens.first
        return screen.map { toAX($0.visibleFrame) } ?? rect
    }
}
