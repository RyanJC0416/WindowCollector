import AppKit
import ApplicationServices
import WindowCollectorCore
import ServiceManagement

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
    var stitchPanel: NSPanel { get }
    var stitchRail: RailView { get }
    func stitchSetGrouped(_ grouped: Bool)
    func stitchShowNotice(_ text: String)
}

@MainActor
final class StitchController {
    weak var delegate: StitchControllerDelegate?

    private(set) var apps: [HostedApp]
    private(set) var activeID: String?
    private(set) var isTrusted = AX.isTrusted
    private(set) var mode: HostMode = .standalone
    private(set) var preferences: Preferences

    /// 本工具不依赖台前调度，始终以统一的多应用聚合切换逻辑工作。
    let stageEnabled = false
    let isGrouping = false

    /// 还没有保存过任何设置，用来决定是否显示开场引导。
    let isFirstRun: Bool
    private let file: PreferencesFile
    private lazy var hotKeys = HotKeys { [weak self] in self?.activate(position: $0) }
    /// 设置后由本应用接收 Esc，用完必须清空。
    var onEscape: (() -> Void)? {
        get { hotKeys.onEscape }
        set { hotKeys.onEscape = newValue }
    }
    private let scanQueue = DispatchQueue(label: "windowcollector.scan", qos: .userInitiated)
    private let actionQueue = DispatchQueue(label: "windowcollector.action", qos: .userInteractive)
    private lazy var follow = FollowLoop { [weak self] in self?.handleFollow($0) }

    private var snapshots: [String: AppSnapshot] = [:]
    /// 保留由本应用隐藏的进程快照，退出时统一恢复。
    private var hiddenByUs: [pid_t: AppSnapshot] = [:]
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
    private var switchingTargetID: String?
    private var switchingPreviousPID: pid_t?
    private var isSwitching: Bool { switchTask != nil }

    private var scanTimer: Timer?
    private var visibilityTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var inputMonitor: Any?
    private lazy var mouseMonitor = WindowMouseMonitor(controller: self)
    private var restoreFrame: CGRect?

    init(file: PreferencesFile) {
        self.file = file
        // 损坏的文件会在读取时移走，要先判断。
        isFirstRun = !file.exists
        preferences = file.read()
        apps = preferences.hostedApps.map { HostedApp(entry: $0, name: Self.displayName($0.path)) }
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

    func start() {
        hotKeys.apply(preferences.shortcuts)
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

    /// 退出前显示所有由本应用隐藏的应用。
    func shutdown() {
        cancelSwitch()
        rememberCurrentSize()
        activeID = nil
        scanTimer?.invalidate()
        visibilityTimer?.invalidate()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        mouseMonitor.stop()
        stopFollowing()
        hiddenByUs.keys.forEach { NSRunningApplication(processIdentifier: $0)?.unhide() }
        hiddenByUs.removeAll()
        save()
    }

    private func cancelSwitch() {
        switchGeneration += 1
        switchTask?.cancel()
        switchTask = nil
        switchingTargetID = nil
        switchingPreviousPID = nil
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
        let ids = Set(apps.map(\.id))
        let targets = apps.compactMap { app -> AppScanner.Target? in
            guard let process = running.first(where: { $0.bundleIdentifier == app.id }) else { return nil }
            let current = snapshots[app.id].flatMap { $0.pid == process.processIdentifier ? $0.window?.ref : nil }
            return AppScanner.Target(bundleID: app.id, pid: process.processIdentifier, current: current)
        }
        scanQueue.async { [weak self] in
            let result = AppScanner.snapshots(of: targets)
            let badges = AppScanner.dockBadges(for: ids)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.merge(result, badges: badges) }
            }
        }
    }

    private func merge(_ found: [AppSnapshot], badges: [String: String]) {
        isScanning = false
        guard scanTimer?.isValid == true else { return }
        let previousWindow = activeID.flatMap { snapshots[$0]?.window }
        // 保留运行中进程的新快照；若某应用当前处于隐藏态导致新扫描 window 为空，仍保留其 pid 与隐藏前记录。
        var merged: [String: AppSnapshot] = [:]
        for item in found {
            if item.window == nil, let cached = hiddenByUs[item.pid], cached.bundleID == item.bundleID {
                merged[item.bundleID] = AppSnapshot(bundleID: item.bundleID, pid: item.pid, window: cached.window)
            } else {
                merged[item.bundleID] = item
            }
        }
        snapshots = merged
        hiddenByUs = hiddenByUs.filter { snapshots[$0.value.bundleID]?.pid == $0.key }

        let previous = apps
        for index in apps.indices {
            apps[index].pid = snapshots[apps[index].id]?.pid
            apps[index].badge = badges[apps[index].id]
        }
        let isFirst = !didInitialScan
        didInitialScan = true

        if !isSwitching {
            if let activeID, snapshots[activeID] == nil {
                // 当前贴合的应用已退出：若用户仍在操作本组则切到下一项，否则安静收起底板。
                if NSApp.isActive || mode == .stitched {
                    activateFallback()
                } else {
                    self.activeID = nil
                    hideHost()
                }
            } else if let activeID, let window = snapshots[activeID]?.window,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshots[activeID]?.pid,
                      previousWindow.map({ !CFEqual(window.ref.element, $0.ref.element) }) ?? true {
                // 原窗口关闭后同应用切到了另一个窗口，平滑接管。
                alignAndAttach(window, id: activeID, pid: snapshots[activeID]!.pid)
            }
            if isFirst {
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let initial = apps.first { snapshots[$0.id]?.pid == frontPID && canShow($0) }
                    ?? apps.first(where: canShow)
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
        if let next = apps.first(where: canShow) ?? apps.first(where: { $0.pid != nil }) {
            activate(next.id)
        } else {
            setMode(.standalone)
        }
    }

    /// 运行中且有窗口，或被本应用暂时隐藏的应用均可直接切回。
    private func canShow(_ app: HostedApp) -> Bool {
        guard let snapshot = snapshots[app.id] else { return false }
        return snapshot.window != nil || hiddenByUs[snapshot.pid] != nil
    }

    /// 定期核对当前应用是否被最小化、隐藏、进入全屏或移到了其他桌面空间。
    private func reconcileActive() {
        if isDraggingHost, NSEvent.pressedMouseButtons & 1 == 0 { hostDrag = nil }
        guard !isSwitching, !isDraggingWindow else { return }
        guard let activeID, let snapshot = snapshots[activeID] else { return }
        guard let app = NSRunningApplication(processIdentifier: snapshot.pid), !app.isTerminated, !app.isHidden,
              snapshot.window != nil else {
            if mode == .stitched { hideHost() }
            return
        }
        if visibilityChecks == 0 { checkVisibility(delays: [0]) }
    }

    // MARK: - 切换（事务式、无台前调度依赖）

    /// 切换到侧栏中第 `position` 个应用（从 0 开始）。
    func activate(position: Int) {
        guard apps.indices.contains(position) else { return }
        activate(apps[position].id)
    }

    func activate(_ id: String) {
        guard let hosted = apps.first(where: { $0.id == id }) else { return }
        guard isTrusted else {
            setMode(.standalone)
            return
        }
        rememberCurrentSize()
        hostDrag = nil

        // 点击的就是当前已贴合的应用：直接确保它位于前台且底板紧贴在其正下方，绝不消失。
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

        beginSwitch(to: hosted, preferredWindow: nil)
    }

    private func beginSwitch(to hosted: HostedApp, preferredWindow: AXRef?) {
        cancelSwitch()
        let token = switchGeneration
        let id = hosted.id
        switchingTargetID = id
        switchingPreviousPID = activeID.flatMap { snapshots[$0]?.pid }

        // 切换基准：优先沿用当前贴合窗口的实际位置与尺寸。
        let baselineOrigin = clientFrame?.origin ?? sharedOrigin
        let baselineSize = clientFrame?.size ?? preferences.sharedWindowSize

        let existingRunning = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { !$0.isTerminated }
        let cachedSnapshot = snapshots[id]
        let cachedHidden = existingRunning.flatMap { hiddenByUs[$0.processIdentifier] }
        let wasRunning = existingRunning != nil

        // 1) 目标已运行且存在可访问窗口时，先在后台尝试预对齐，减少显现瞬间的位移跳动。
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

        // 2) 先显式解除隐藏，并通过 LaunchServices (activates: true) 激活/重开窗口/启动应用。
        //    绝对不在此处提前隐藏旧应用，确保任何异常下都不会出现“两头一起消失”。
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
                            self.hiddenByUs.removeValue(forKey: pid)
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

                            // 最多等待 ~1s 确认目标已真正成为前台，避免在旧应用仍为前台时过早隐藏旧应用。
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
                            self.commitSwitch(id: id, pid: pid, window: committedWindow, frame: finalFrame)
                            return
                        }
                    } else if !nudgedReopen && Date().timeIntervalSince(startedAt) > 0.45 {
                        // 进程在跑但暂无窗口（例如刚被 ⌘W 关闭），补发一次 openApplication 触发重建主窗。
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

    /// 只有目标应用已确认出现、对齐并绑定到底板后，才隐藏同组其余应用。
    private func commitSwitch(id: String, pid: pid_t, window: AppWindow, frame: CGRect) {
        snapshots[id] = AppSnapshot(bundleID: id, pid: pid, window: window)
        hiddenByUs.removeValue(forKey: pid)
        activeID = id
        sharedOrigin = frame.origin
        if preferences.sharedWindowSize == nil {
            preferences.sharedWindowSize = frame.size
        }
        clearSwitchState()
        attachHost(to: window, frame: frame)
        if let number = window.number {
            follow.setWindowNumber(number)
            delegate?.stitchOrderHost(below: number)
        }
        orderHost()
        // 严格保证：只有目标应用确实已成为系统前台，才隐藏同组其他应用。
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            hideOtherHostedApps(except: id)
        }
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
            size: preferences.sharedWindowSize ?? window.frame.size
        ))
    }

    private func alignAndAttach(_ window: AppWindow, id: String, pid: pid_t) {
        let target = sharedFrame(for: window)
        if preferences.sharedWindowSize == nil { preferences.sharedWindowSize = target.size }
        sharedOrigin = target.origin
        clientFrame = target
        lastMove = 0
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
        hideOtherHostedApps(except: id)
    }

    private func hideOtherHostedApps(except activeBundleID: String) {
        let pids: [pid_t] = apps.compactMap { entry in
            guard entry.id != activeBundleID else { return nil }
            if let pid = snapshots[entry.id]?.pid { return pid }
            return NSRunningApplication.runningApplications(withBundleIdentifier: entry.id)
                .first { !$0.isTerminated }?.processIdentifier
        }
        hide(pids)
    }

    /// 只恢复由 WindowCollector 主动隐藏的应用，保留用户自行隐藏的状态。
    private func hide(_ pids: [pid_t]) {
        for pid in pids {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated, !app.isHidden,
                  let id = app.bundleIdentifier else { continue }
            let snapshot = snapshots[id] ?? AppSnapshot(bundleID: id, pid: pid, window: nil)
            // hide() 的返回值不可靠，先登记保证退出时一定恢复。
            hiddenByUs[pid] = snapshot
            app.hide()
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

    /// 核对当前应用窗口是否真实显示在当前桌面空间，并把底板紧排在其正下方（AX 查询在后台执行，不阻塞主线程）。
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
                    // 若目标仍是当前系统前台且未隐藏，不因瞬时枚举抖动隐藏底板，待后续扫描核实。
                    let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid
                    if !isFront { self.hideHost() }
                }
                if !remaining.isEmpty { self.checkVisibility(delays: remaining) }
            }
        }
    }

    /// 窗口切换带动画，稍后多复核几次保证贴合。
    private func orderHost() {
        checkVisibility(delays: [0, 0.1, 0.25, 0.45])
    }

    private func applicationActivated(_ pid: pid_t) {
        if pid == ProcessInfo.processInfo.processIdentifier { return }

        // 若正在主动切换，只有当用户明确切到另一个普通第三方应用时才取消切换（不因冷启动或辅助进程误取消）。
        if isSwitching {
            let activated = NSRunningApplication(processIdentifier: pid)
            let isTarget = activated?.bundleIdentifier == switchingTargetID
            let isRegularThirdParty = activated?.activationPolicy == .regular
            if isRegularThirdParty && !isTarget && pid != switchingPreviousPID {
                cancelSwitch()
            }
            return
        }

        // 外部切换（例如用户点了 Dock 或 ⌘Tab 切进某个已托管的应用）：同步选中并贴合底板。
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isSwitching,
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == pid, !front.isHidden else { return }
            guard let id = front.bundleIdentifier, self.apps.contains(where: { $0.id == id }) else {
                self.reconcileActive()
                return
            }
            if id == self.activeID, self.snapshots[id]?.window != nil {
                self.orderHost()
                self.hideOtherHostedApps(except: id)
                return
            }
            self.adoptExternalActivation(id: id, pid: pid)
        }
    }

    private func adoptExternalActivation(id: String, pid: pid_t) {
        rememberCurrentSize()
        if let existing = snapshots[id], existing.pid == pid, let window = existing.window, !window.isFullScreen {
            hiddenByUs.removeValue(forKey: pid)
            activeID = id
            alignAndAttach(window, id: id, pid: pid)
            delegate?.stitchDidChange()
            return
        }
        // 之前被隐藏的应用从 Dock/⌘Tab 切回来时，先即时读取鲜活窗口再贴合。
        Task { @MainActor [weak self] in
            guard let self, !self.isSwitching else { return }
            let fresh = await Task.detached(priority: .userInitiated) {
                AppScanner.snapshot(bundleID: id, pid: pid, current: nil)
            }.value
            guard !self.isSwitching,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let window = fresh.window else { return }
            self.snapshots[id] = fresh
            self.hiddenByUs.removeValue(forKey: pid)
            self.activeID = id
            if window.isFullScreen {
                self.hideHost()
            } else {
                self.alignAndAttach(window, id: id, pid: pid)
            }
            self.delegate?.stitchDidChange()
        }
    }

    private func applicationHidden(_ pid: pid_t) {
        // 切换期间或我们自己隐藏后台应用时，绝不能把正在使用的底板收掉。
        guard !isSwitching, hiddenByUs[pid] == nil,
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

    /// 点击 Dock 图标或菜单栏「显示 WindowCollector」。
    func showMain() {
        if let id = activeID ?? (apps.first(where: canShow) ?? apps.first)?.id {
            activate(id)
        } else {
            setMode(.standalone)
        }
    }

    /// 本应用的设置/选择弹窗关闭后，把焦点还给当前应用。
    func returnFocus() {
        guard !isSwitching, mode == .stitched, let activeID else { return }
        activate(activeID)
    }

    func reorder() { orderHost() }

    /// 菜单弹出、松开图标或取消拖动后，同步把底板排回当前应用窗口正下方（纯本地窗口列表查询，零主线程 AX 阻塞）。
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
        guard mode == .stitched, followedID == activeID, let size = clientFrame?.size,
              let known = knownSize, size != known,
              let activeID, let window = snapshots[activeID]?.window,
              !AX.bool(window.ref.element, "AXFullScreen") else { return }
        knownSize = size
        preferences.sharedWindowSize = size
        save()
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

    /// 加入并切换到该应用；未运行时会启动它。`opening` 为否时只加入侧栏。
    func add(_ url: URL, dropped: AXRef? = nil, opening: Bool = true, at index: Int? = nil) {
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            delegate?.stitchShowNotice("无法识别这个应用")
            return
        }
        guard bundleID != Bundle.main.bundleIdentifier else { return }
        if dropped != nil, mode == .standalone, let host = dropHost {
            let content = Metrics.layout.client(in: Screens.toAX(host.frame))
            sharedOrigin = content.origin
            if preferences.sharedWindowSize == nil { preferences.sharedWindowSize = content.size }
        }
        if !apps.contains(where: { $0.id == bundleID }) {
            let entry = HostedAppEntry(bundleID: bundleID, path: url.path)
            let app = HostedApp(entry: entry, name: Self.displayName(url.path))
            apps.insert(app, at: min(index ?? apps.count, apps.count))
            save()
            delegate?.stitchDidChange()
        }
        guard opening else { return }
        if let hosted = apps.first(where: { $0.id == bundleID }) {
            beginSwitch(to: hosted, preferredWindow: dropped)
        }
    }

    /// 长按拖出侧栏放到桌面：移出侧栏并在落点恢复显示，同时保持其余托管应用与侧栏稳定。
    func releaseToDesktop(_ id: String, at point: CGPoint) {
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
            hiddenByUs.removeValue(forKey: pid)
        }
        apps.removeAll { $0.id == id }
        save()
        delegate?.stitchDidChange()

        // 1) 在桌面的松手位置恢复被拖出的应用窗口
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

        // 2) 如果移出的是当前窗口，用可靠的切换流程切到下一个可用应用；否则保持当前窗口不动。
        if wasActive {
            activateFallback()
        } else {
            reorderNow()
        }
    }

    /// 立即从侧栏移出（不退出应用，不依赖台前调度）。
    func remove(_ id: String) {
        if switchingTargetID == id { cancelSwitch() }
        apps.removeAll { $0.id == id }
        let pid = snapshots.removeValue(forKey: id)?.pid
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated })?.processIdentifier
        if let pid, hiddenByUs.removeValue(forKey: pid) != nil {
            NSRunningApplication(processIdentifier: pid)?.unhide()
        }
        save()
        if activeID == id {
            activateFallback()
        } else {
            delegate?.stitchDidChange()
            reorderNow()
        }
    }

    func move(_ id: String, to index: Int) {
        apps.move(id: id, to: index)
        save()
        delegate?.stitchDidChange()
    }

    // MARK: - 设置

    private(set) lazy var updates = UpdateChecker { [weak self] in self?.updatesChanged() }

    func setChecksForUpdates(_ enabled: Bool) {
        preferences.checksForUpdates = enabled
        save()
        updates.setAutomatic(enabled)
        delegate?.stitchDidChange()
    }

    private(set) lazy var usage = UsageReporter(
        load: { [weak self] in self?.preferences.usagePing },
        save: { [weak self] ping in
            self?.preferences.usagePing = ping
            self?.save()
        }
    )

    /// 关闭时一并删除当天的标识。
    func setSharesUsage(_ enabled: Bool) {
        preferences.sharesUsage = enabled
        if !enabled { preferences.usagePing = nil }
        save()
        usage.setEnabled(enabled)
        delegate?.stitchDidChange()
    }

    private func updatesChanged() {
        delegate?.stitchDidChange()
        if let problem = updates.problem, case .available = updates.state { delegate?.stitchShowNotice(problem) }
    }

    func setTheme(_ theme: Theme) {
        preferences.theme = theme
        save()
        delegate?.stitchDidChange()
    }

    /// 修改侧栏第 `position` 个位置的快捷键，`nil` 表示清除。不能使用时返回原因，并保持原样。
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

    /// 录制快捷键期间，已有的快捷键暂时失效。
    func setRecordingShortcut(_ isRecording: Bool) {
        if isRecording { hotKeys.suspend() } else { hotKeys.resume() }
    }

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// 看完或跳过开场引导后写入配置文件，之后不再出现。
    func finishFirstRun() { save() }

    private func save() {
        preferences.hostedApps = apps.map(\.entry)
        do {
            try file.write(preferences)
        } catch {
            delegate?.stitchShowNotice("设置保存失败：\(error.localizedDescription)")
        }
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

    /// 与窗口重叠面积最大的屏幕；完全在屏幕外时取主屏。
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
