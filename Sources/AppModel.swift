import AppKit
import SwiftUI
import ServiceManagement

private enum BatchWindow {
    case external(EngineSaved<AXUIElement>)
    case local(NSWindow)
}

final class AppModel: ObservableObject {
    @Published var shortcut: Shortcut = .standard
    @Published var shortcutReady = false
    @Published var isRecording = false
    @Published var trusted = AXIsProcessTrusted()
    @Published var busy = false
    @Published var message = "准备就绪。快捷键可在其他应用中使用。"
    @Published var details: [String] = []
    @Published var isError = false
    @Published var recoverableCount = 0
    @Published var nextAction: WindowToggleAction = .minimize
    @Published private(set) var minimizeMode = MinimizeMode.load(from: .standard)
    @Published private(set) var dockClickEnabled = DockClickPreference.load(from: .standard)
    @Published private(set) var escCloseEnabled = UserDefaults.standard.object(forKey: "escCloseEnabled.v1") as? Bool ?? false
    @Published private(set) var appDockVisible = AppDockPreference.load(from: .standard)
    @Published private(set) var windowsHotKeyEnabled = UserDefaults.standard.object(forKey: "windowsHotKeyEnabled.v1") as? Bool ?? true
    @Published private(set) var barsHotKeyEnabled = UserDefaults.standard.object(forKey: "barsHotKeyEnabled.v1") as? Bool ?? true
    @Published var loginEnabled = false
    @Published var loginApprovalNeeded = false
    @Published var showErrorAlert = false
    @Published var barsShortcut: Shortcut = .barsStandard
    @Published var barsShortcutReady = false
    @Published var barsBusy = false
    @Published private(set) var barTargets = BarTargets()
    @Published var windowExpanded = UserDefaults.standard.object(forKey: "windowExpanded.v1") as? Bool ?? true {
        didSet { UserDefaults.standard.set(windowExpanded, forKey: "windowExpanded.v1") }
    }
    @Published var barsExpanded = UserDefaults.standard.object(forKey: "barsExpanded.v1") as? Bool ?? true {
        didSet { UserDefaults.standard.set(barsExpanded, forKey: "barsExpanded.v1") }
    }
    @Published private(set) var recordingKind: ShortcutKind?
    var onMinimized: (() -> Void)?
    var onStateChanged: (() -> Void)?
    private var hotKey: GlobalHotKey?
    private var barsHotKey: GlobalHotKey?
    private var dockClickController: DockClickController?
    private var escapeMonitor: EscapeCloseMonitor?
    private var dockLedgers: [pid_t: DockLedger<AXUIElement>] = [:]
    private var dockBusy = false
    private let barsQueue = DispatchQueue(label: "local.jingzhuo.system-bars", qos: .userInitiated)
    private var permissionTimer: Timer?
    private var recoveryTimer: Timer?
    private var recoveryBaseline: RecoveryBaseline<AXUIElement>?
    private var recoveryTargetOffset = 0
    private var recoveryGeneration = 0
    private var recoveryChecking = false
    private var recoveryCheckCancellation: CancellationFlag?
    private enum RecoveryFollowUp { case toggle }
    private var recoveryFollowUp: RecoveryFollowUp?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "local.jingzhuo.windows", qos: .userInitiated)
    private var lastBatch = LastWindowBatch<BatchWindow>()
    private var cancellation: CancellationFlag?
    private var observers: [NSObjectProtocol] = []
    private static let shortcutKey = "minimizeShortcut.v1"
    private static let barsShortcutKey = "barsShortcut.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.shortcutKey),
           let stored = try? JSONDecoder().decode(Shortcut.self, from: data), stored.isValid { shortcut = stored }
        if let data = UserDefaults.standard.data(forKey: Self.barsShortcutKey),
           let stored = try? JSONDecoder().decode(Shortcut.self, from: data), stored.isValid { barsShortcut = stored }
        if let data = UserDefaults.standard.data(forKey: "barTargets.v1"),
           let stored = try? JSONDecoder().decode(BarTargets.self, from: data) { barTargets = stored }
        do {
            let hotKey = try GlobalHotKey()
            self.hotKey = hotKey
            hotKey.action = { [weak self] in self?.toggleWindows() }
            if windowsHotKeyEnabled {
                try hotKey.register(shortcut)
                shortcutReady = true
            }
        } catch { setMessage(error.localizedDescription, error: true) }
        do {
            let barsKey = try GlobalHotKey(signature: 0x4A5A4252)
            barsHotKey = barsKey
            barsKey.action = { [weak self] in self?.toggleSystemBars() }
            if barsHotKeyEnabled && !barTargets.isEmpty {
                guard !barsShortcut.matches(shortcut) else { throw ShortcutError.occupied }
                try barsKey.register(barsShortcut)
                barsShortcutReady = true
            }
        } catch { setMessage(error.localizedDescription, error: true) }
        updateLoginStatus()
        // ESC 关闭窗口：默认关闭，作为设置中的显式开关启用；只有用户打开过才恢复监听。
        if escCloseEnabled, trusted { startEscapeMonitor(quiet: true) }
        UserDefaults.standard.removeObject(forKey: "showAppDock.v1")
        dockClickController = DockClickController(
            onCollapseApp: { [weak self] pid in self?.collapseAppForDock(pid: pid) },
            onRestoreApp: { [weak self] pid in self?.restoreAppForDock(pid: pid) },
            hasDockLedger: { [weak self] pid in self?.hasDockLedger(pid: pid) ?? false },
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            isBusy: { [weak self] in
                guard let self else { return true }
                return self.busy || self.barsBusy || self.dockBusy || self.isRecording
            },
            isEnabled: { [weak self] in self?.dockClickEnabled ?? false })
        if dockClickEnabled { dockClickController?.start() }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let newValue = AXIsProcessTrusted()
            if self.trusted != newValue {
                self.trusted = newValue
                if newValue {
                    if self.dockClickEnabled { self.dockClickController?.start() }
                } else { self.dockClickController?.stop() }
            }
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.endRecording()
        })
        // Activation only requests a readback. It never invalidates a batch by itself.
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.checkRecovery()
            })
        }
        // 应用退出后清掉其程序坞账本，并使缓存的布局立即失效。
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.dockLedgers[app.processIdentifier] = nil
                self?.dockClickController?.invalidateCache()
            })
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.checkRecovery()
        }

    }

    func setMessage(_ value: String, error: Bool = false, presentAlert: Bool = true) {
        message = value; isError = error
        if error && presentAlert && !isRecording { showErrorAlert = true }
        onStateChanged?()
    }

    func beginRecording(_ kind: ShortcutKind = .windows) {
        guard !busy, !barsBusy else { return }
        recordingKind = kind
        isRecording = true; hotKey?.isSuspended = true; barsHotKey?.isSuspended = true
        setMessage("按下新的组合键；Esc 取消，20 秒未输入自动结束。")
    }
    func endRecording() {
        guard isRecording else { return }
        isRecording = false; recordingKind = nil
        hotKey?.isSuspended = false; barsHotKey?.isSuspended = false
        onStateChanged?()
    }
    func saveShortcut(_ value: Shortcut) -> Bool {
        guard let hotKey else { setMessage("快捷键服务未启动，请重新打开净桌。", error: true); return false }
        guard !value.matches(barsShortcut) else { setMessage("两组快捷键不能相同，请换一组。", error: true); return false }
        do {
            try hotKey.register(value)
            shortcut = value; shortcutReady = true
            if let encoded = try? JSONEncoder().encode(value) { UserDefaults.standard.set(encoded, forKey: Self.shortcutKey) }
            setMessage("快捷键已保存：\(value.display)。")
            onStateChanged?()
            return true
        } catch { setMessage(error.localizedDescription, error: true); return false }
    }
    func invalidShortcut() { setMessage(ShortcutError.invalid.localizedDescription, error: true) }

    func saveBarsShortcut(_ value: Shortcut) -> Bool {
        guard let barsHotKey else { setMessage("系统栏快捷键服务未启动，请重新打开净桌。", error: true); return false }
        guard !value.matches(shortcut) else { setMessage("两组快捷键不能相同，请换一组。", error: true); return false }
        do {
            guard value.isValid else { throw ShortcutError.invalid }
            if barsHotKeyEnabled && !barTargets.isEmpty { try barsHotKey.register(value) }
            barsShortcut = value; barsShortcutReady = barsHotKeyEnabled && !barTargets.isEmpty
            if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: Self.barsShortcutKey) }
            setMessage("系统栏快捷键已保存：\(value.display)。")
            return true
        } catch { setMessage(error.localizedDescription, error: true); return false }
    }

    func setBarTargets(_ targets: BarTargets) {
        guard !barsBusy, !isRecording else { return }
        do {
            if targets.isEmpty {
                barsHotKey?.unregister()
                barsShortcutReady = false
            } else {
                guard let barsHotKey else { throw ShortcutError.registration(-1) }
                guard !barsShortcut.matches(shortcut) else { throw ShortcutError.occupied }
                try barsHotKey.register(barsShortcut)
                barsShortcutReady = true
            }
            barTargets = targets
            if let data = try? JSONEncoder().encode(targets) { UserDefaults.standard.set(data, forKey: "barTargets.v1") }
            onStateChanged?()
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    // MARK: - 程序坞单击智能切换（按应用独立账本）

    func setDockClickEnabled(_ value: Bool) {
        guard dockClickEnabled != value else { return }
        dockClickEnabled = value
        DockClickPreference.save(value)
        if value { dockClickController?.start() } else { dockClickController?.stop() }
    }

    // MARK: - 快捷键开关（关闭后不再监听全局快捷键，偏好保留）

    func setWindowsHotKeyEnabled(_ value: Bool) {
        guard windowsHotKeyEnabled != value else { return }
        windowsHotKeyEnabled = value
        UserDefaults.standard.set(value, forKey: "windowsHotKeyEnabled.v1")
        do {
            if value {
                try hotKey?.register(shortcut)
                shortcutReady = true
            } else {
                hotKey?.unregister()
                shortcutReady = false
            }
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    func setBarsHotKeyEnabled(_ value: Bool) {
        guard barsHotKeyEnabled != value else { return }
        barsHotKeyEnabled = value
        UserDefaults.standard.set(value, forKey: "barsHotKeyEnabled.v1")
        do {
            if value {
                if !barTargets.isEmpty {
                    try barsHotKey?.register(barsShortcut)
                    barsShortcutReady = true
                }
            } else {
                barsHotKey?.unregister()
                barsShortcutReady = false
            }
        } catch { setMessage(error.localizedDescription, error: true) }
    }

    // MARK: - ESC 关闭最前窗口（显式开关，默认关闭）

    func setEscCloseEnabled(_ value: Bool) {
        guard escCloseEnabled != value else { return }
        escCloseEnabled = value
        UserDefaults.standard.set(value, forKey: "escCloseEnabled.v1")
        if value {
            guard trusted else { escCloseEnabled = false; UserDefaults.standard.set(false, forKey: "escCloseEnabled.v1"); setMessage(EscapeCloseError.permission.localizedDescription, error: true); return }
            startEscapeMonitor(quiet: false)
        } else {
            escapeMonitor?.stop(); escapeMonitor = nil
        }
    }

    // MARK: - 程序坞图标（显式开关，默认关闭）

    // 切换激活策略：.regular 会在程序坞占一个图标并可被 ⌘Tab 切换；.accessory 只留菜单栏项。
    // setActivationPolicy 返回 false 表示系统拒绝，此时不改状态、不落盘，保持与界面一致。
    func setAppDockVisible(_ visible: Bool) {
        guard appDockVisible != visible else { return }
        guard NSApp.setActivationPolicy(visible ? .regular : .accessory) else {
            setMessage("程序坞图标设置未能修改，请重试。", error: true)
            return
        }
        appDockVisible = visible
        AppDockPreference.save(visible, to: .standard)
        setMessage(visible ? "已显示程序坞图标。" : "已隐藏程序坞图标，仅保留菜单栏。")
    }

    private func startEscapeMonitor(quiet: Bool) {
        guard escapeMonitor == nil else { return }
        let monitor = EscapeCloseMonitor()
        monitor.onFailure = { [weak self] text in
            DispatchQueue.main.async {
                guard let self else { return }
                self.escCloseEnabled = false
                UserDefaults.standard.set(false, forKey: "escCloseEnabled.v1")
                self.escapeMonitor?.stop(); self.escapeMonitor = nil
                self.setMessage(text, error: true)
            }
        }
        monitor.onIssue = { [weak self] text in
            DispatchQueue.main.async { self?.setMessage(text) }
        }
        do {
            try monitor.start()
            escapeMonitor = monitor
            if !quiet { setMessage("已开启：按 ESC 关闭最前普通窗口。") }
        } catch {
            if !quiet { setMessage(error.localizedDescription, error: true) }
        }
    }

    func hasDockLedger(pid: pid_t) -> Bool {
        !(dockLedgers[pid]?.isEmpty ?? true)
    }

    func collapseAppForDock(pid: pid_t) {
        guard dockClickEnabled, !dockBusy, !busy, !isRecording else { return }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier == pid && !$0.isTerminated
        }) else { return }
        dockBusy = true
        // 丢弃进行中的全局观察，避免它的结果覆盖稍后的程序坞恢复合并。
        invalidateRecoveryCheck()
        let target = WindowTarget(pid: pid, name: app.localizedName ?? "应用 \(pid)", isHidden: app.isHidden)
        queue.async {
            let access = AXWindowAccess()
            let (_, saved) = WindowEngine(access: access).minimize([target], cancelled: { false })
            DispatchQueue.main.async {
                let hadLedger = self.hasDockLedger(pid: pid)
                self.dockClickController?.invalidateCache()
                if saved.isEmpty {
                    // 已在最前且没有可收起窗口：账本非空时转为恢复，不清空账本。
                    self.dockBusy = false
                    if hadLedger { self.restoreAppForDock(pid: pid) }
                    return
                }
                var ledger = self.dockLedgers[pid] ?? DockLedger()
                // 上次恢复失败、仍处于最小化的窗口不进 saved，必须原样保留在账本中。
                ledger.mergeCollapse(with: saved, same: access.same)
                self.dockLedgers[pid] = ledger
                self.dockBusy = false
            }
        }
    }

    func restoreAppForDock(pid: pid_t) {
        guard dockClickEnabled, !dockBusy, !busy, !isRecording else { return }
        guard let ledger = dockLedgers[pid], !ledger.isEmpty else { return }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier == pid && !$0.isTerminated
        }) else {
            dockLedgers[pid] = nil
            dockClickController?.invalidateCache()
            return
        }
        dockBusy = true
        invalidateRecoveryCheck()
        // 前置激活：目标应用先到前台，恢复动画与窗口前置一起完成。
        app.activate(options: [.activateIgnoringOtherApps])
        let saved = ledger.entries
        queue.async {
            var accepted: [EngineSaved<AXUIElement>] = []
            let (_, pending, _) = WindowEngine(access: AXWindowAccess()).restore(saved, cancelled: { false },
                onRestoreAccepted: { accepted.append($0) })
            // 合并先于同一串行队列中后续的全局观察任务完成，避免恢复出的窗口
            // 在写入来源标记前被判为用户手动展开（主线程当前未等待本队列）。
            DispatchQueue.main.sync {
                if let baseline = self.recoveryBaseline {
                    self.recoveryBaseline = baseline.mergingDockRestores(accepted, pid: pid)
                }
            }
            DispatchQueue.main.async {
                self.dockLedgers[pid]?.consumeRestore(pending: pending)
                if self.dockLedgers[pid]?.isEmpty ?? true { self.dockLedgers[pid] = nil }
                self.dockBusy = false
                self.dockClickController?.invalidateCache()
            }
        }
    }

    func toggleSystemBars() {
        guard !barsBusy, !isRecording, !barTargets.isEmpty else { return }
        let targets = barTargets
        barsBusy = true
        onStateChanged?()
        barsQueue.async {
            let result = Result { try SystemBarController(access: AppleScriptBarAccess()).toggle(targets) }
            DispatchQueue.main.async {
                self.barsBusy = false
                switch result {
                case .success(let state):
                    let hide = (targets.menuBar && state.menuBar) || (targets.dock && state.dock)
                    self.setMessage(hide ? "已启用所选系统栏自动隐藏，鼠标触边时显示。" : "已关闭所选系统栏自动隐藏。")
                case .failure(let error): self.setMessage(error.localizedDescription, error: true)
                }
                self.onStateChanged?()
            }
        }
    }

    func openAutomation() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    }

    func selectMode(_ mode: MinimizeMode) {
        guard !busy, !isRecording else { return }
        minimizeMode = mode
        mode.save(to: .standard)
        onStateChanged?()
    }

    func openAccessibility() {
        // Checking trust does not grant access. The user enables this app in System Settings.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }

    func toggleWindows() {
        guard !busy, !isRecording, !dockBusy else { return }
        // A partial result is informational; it cannot capture the next shortcut.
        showErrorAlert = false
        guard !lastBatch.windows.isEmpty else { minimizeAll(); return }
        checkRecovery(followUp: .toggle)
    }

    private func recoveryTargets() -> [WindowTarget] {
        let savedPIDs = Set(recoveryBaseline?.saved.map(\.pid) ?? [])
        let applications = NSWorkspace.shared.runningApplications
            .filter { ($0.activationPolicy == .regular || savedPIDs.contains($0.processIdentifier)) && !$0.isTerminated && $0.processIdentifier != getpid() }
            .sorted { $0.processIdentifier < $1.processIdentifier }
        guard !applications.isEmpty else { return [] }
        let offset = recoveryTargetOffset % applications.count
        recoveryTargetOffset = (offset + 1) % applications.count
        let rotated = Array(applications[offset...]) + Array(applications[..<offset])
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Newly opened foreground work is checked first; rotate the rest so a
        // slow AX server cannot permanently starve later apps of observation.
        let ordered = rotated.filter { $0.processIdentifier == frontPID }
            + rotated.filter { $0.processIdentifier != frontPID && savedPIDs.contains($0.processIdentifier) }
            + rotated.filter { $0.processIdentifier != frontPID && !savedPIDs.contains($0.processIdentifier) }
        return ordered.map { WindowTarget(pid: $0.processIdentifier, name: $0.localizedName ?? "应用 \($0.processIdentifier)", isHidden: $0.isHidden) }
    }

    private func invalidateRecoveryCheck() {
        recoveryGeneration += 1
        recoveryCheckCancellation?.cancel()
        recoveryCheckCancellation = nil
        recoveryChecking = false
        recoveryFollowUp = nil
    }

    private func checkRecovery(followUp: RecoveryFollowUp? = nil) {
        guard !busy, !isRecording, !dockBusy, !lastBatch.windows.isEmpty else { return }
        guard AXIsProcessTrusted() else {
            if followUp != nil { setMessage("请先在系统设置中允许净桌控制窗口。", error: true) }
            return
        }
        if let followUp {
            // A shortcut needs a new snapshot, not an observation begun before
            // the user may have reopened a window.
            if recoveryChecking { invalidateRecoveryCheck() }
            recoveryFollowUp = followUp
            busy = true
            onStateChanged?()
        }
        guard !recoveryChecking else { return }
        guard let baseline = recoveryBaseline else {
            busy = false
            let action = recoveryFollowUp; recoveryFollowUp = nil
            if action != nil { performRestore() }
            return
        }
        recoveryChecking = true
        let generation = recoveryGeneration
        let targets = recoveryTargets()
        let criticalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let cancel = CancellationFlag()
        recoveryCheckCancellation = cancel
        queue.async {
            let result = RecoveryInspector(access: AXWindowAccess(messagingTimeout: followUp == nil ? 0.05 : 0.2)).inspect(baseline, targets: targets, criticalPID: criticalPID, cancelled: { cancel.cancelled })
            DispatchQueue.main.async {
                guard generation == self.recoveryGeneration, !cancel.cancelled else { return }
                self.recoveryChecking = false
                self.recoveryCheckCancellation = nil
                self.recoveryBaseline = result.baseline
                let own = self.lastBatch.windows.compactMap { item -> NSWindow? in
                    if case .local(let window) = item, window.isMiniaturized { return window }
                    return nil
                }
                if result.reset {
                    self.lastBatch.replace(with: [])
                    self.recoveryBaseline = nil
                } else {
                    self.lastBatch.replace(with: result.saved.map { .external($0) } + own.map { .local($0) })
                    if self.lastBatch.windows.isEmpty { self.recoveryBaseline = nil }
                }
                self.updateRecoveryCount()
                let action = self.recoveryFollowUp
                self.recoveryFollowUp = nil
                if action != nil { self.busy = false }
                guard let action else { return }
                switch action {
                case .toggle:
                    if self.lastBatch.windows.isEmpty { self.minimizeAll() }
                    else { self.performRestore() }
                }
            }
        }
    }

    func minimizeAll() {
        guard !busy else { return }
        guard !isRecording, !dockBusy else { return }
        trusted = AXIsProcessTrusted()
        guard trusted else { setMessage("请先在系统设置 → 隐私与安全性 → 辅助功能中允许“净桌”。", error: true); return }
        invalidateRecoveryCheck()
        recoveryBaseline = nil
        busy = true; details = []
        let mode = minimizeMode
        setMessage(mode == .sequential ? "正在顺序收起窗口…" : "正在批量收起窗口…")
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targets = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != getpid() }
            .sorted { lhs, rhs in
                if lhs.processIdentifier == frontPID { return false }
                if rhs.processIdentifier == frontPID { return true }
                return (lhs.localizedName ?? "") < (rhs.localizedName ?? "")
            }
            .map { WindowTarget(pid: $0.processIdentifier, name: $0.localizedName ?? "应用 \($0.processIdentifier)", isHidden: $0.isHidden) }
        let ownCandidates = NSApp.windows.filter {
            $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.miniaturizable) && !$0.styleMask.contains(.fullScreen)
        }
        let cancel = CancellationFlag(); cancellation = cancel
        queue.async {
            var ownIssued: [NSWindow] = []
            var ownRequestedAt: TimeInterval = 0
            let engine = WindowEngine(access: AXWindowAccess())
            let (report, updated) = engine.minimize(targets, mode: mode, cancelled: { cancel.cancelled }, onRequestsDispatched: {
                DispatchQueue.main.sync {
                    guard !cancel.cancelled else { return }
                    ownRequestedAt = ProcessInfo.processInfo.systemUptime
                    for window in ownCandidates where window.isVisible && !window.isMiniaturized {
                        window.miniaturize(nil); ownIssued.append(window)
                    }
                }
            })
            let baseline = RecoveryInspector(access: AXWindowAccess(messagingTimeout: 0.05)).capture(saved: updated, targets: targets)
            DispatchQueue.main.async {
                self.recoveryBaseline = baseline
                self.details = report.details
                var finalReport = report
                // In simultaneous mode our window joins the burst; sequential mode handles it last.
                let settle = ownIssued.isEmpty ? 0 : max(0, 0.7 - (ProcessInfo.processInfo.systemUptime - ownRequestedAt))
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                    var batch = baseline.saved.map { BatchWindow.external($0) }
                    for window in ownIssued {
                        if window.isMiniaturized {
                            finalReport.succeeded += 1
                        } else {
                            finalReport.failed += 1; self.details.append("净桌：设置窗口未能最小化。")
                        }
                        batch.append(.local(window))
                    }
                    self.lastBatch.replace(with: batch)
                    self.busy = false; self.cancellation = nil
                    // 窗口布局已变化，程序坞几何缓存立即失效。
                    self.dockClickController?.invalidateCache()
                    self.updateRecoveryCount()
                    let hint = batch.isEmpty ? "" : " 再按同一快捷键，仅恢复上次收起的窗口。"
                    self.setMessage(finalReport.summary + hint, error: finalReport.failed > 0 || finalReport.interrupted, presentAlert: false)
                    self.onMinimized?()
                }
            }
        }
    }

    func restoreWindows() {
        guard !busy, !isRecording, !dockBusy, !lastBatch.windows.isEmpty else { return }
        // This explicit menu action restores only the saved batch, even while
        // discovery of unrelated apps is slow or unavailable.
        showErrorAlert = false
        performRestore()
    }

    private func performRestore() {
        guard !busy, !isRecording, !dockBusy, !lastBatch.windows.isEmpty else { return }
        trusted = AXIsProcessTrusted()
        guard trusted else { setMessage("恢复其他应用窗口也需要“辅助功能”权限，请先授权。", error: true); return }
        invalidateRecoveryCheck()
        let targets = recoveryTargets()
        let previousOwnRestores = recoveryBaseline?.ownRestores ?? []
        busy = true; details = []
        setMessage("正在恢复上次收起的那批窗口…")
        let saved = lastBatch.windows.compactMap { window -> EngineSaved<AXUIElement>? in
            if case .external(let value) = window { return value }; return nil
        }
        let ownSaved = lastBatch.windows.compactMap { window -> NSWindow? in
            if case .local(let value) = window { return value }; return nil
        }
        let cancel = CancellationFlag(); cancellation = cancel
        queue.async {
            var ownToRestore: [NSWindow] = []
            var acceptedRestores = previousOwnRestores
            var ownRequestedAt: TimeInterval = 0
            let (count, pending, details) = WindowEngine(access: AXWindowAccess()).restore(saved, cancelled: { cancel.cancelled }, onRequestsDispatched: {
                DispatchQueue.main.sync {
                    guard !cancel.cancelled else { return }
                    ownToRestore = ownSaved.filter { $0.isMiniaturized }
                    ownRequestedAt = ProcessInfo.processInfo.systemUptime
                    for window in ownToRestore { window.deminiaturize(nil) }
                }
            }, onRestoreAccepted: { acceptedRestores.append($0) })
            let baseline = RecoveryInspector(access: AXWindowAccess(messagingTimeout: 0.05)).capture(saved: pending, targets: targets, ownRestores: acceptedRestores)
            DispatchQueue.main.async {
                self.recoveryBaseline = baseline
                let settle = ownToRestore.isEmpty ? 0 : max(0, 0.7 - (ProcessInfo.processInfo.systemUptime - ownRequestedAt))
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                    let restored = count + ownToRestore.filter { !$0.isMiniaturized }.count
                    let ownPending = ownSaved.filter { $0.isMiniaturized }
                    self.lastBatch.finishRestore(pending: baseline.saved.map { .external($0) } + ownPending.map { .local($0) })
                    self.details = details
                    self.busy = false; self.cancellation = nil; self.updateRecoveryCount()
                    self.dockClickController?.invalidateCache()
                    let remaining = self.lastBatch.windows.count
                    let suffix = remaining == 0 ? "。下次按快捷键将开始新一轮收起。" : "，仍有 \(remaining) 个窗口待恢复，再按快捷键重试。"
                    self.setMessage("已恢复上次的 \(restored) 个窗口" + suffix, error: remaining > 0, presentAlert: false)
                }
            }
        }
    }

    func cancelOperation() {
        cancellation?.cancel()
        if recoveryFollowUp != nil {
            invalidateRecoveryCheck(); busy = false
        }
        setMessage("正在停止，已完成的窗口仍可恢复…")
    }

    private func updateRecoveryCount() {
        recoverableCount = lastBatch.windows.count
        nextAction = lastBatch.nextAction
        onStateChanged?()
    }

    func updateLoginStatus() {
        loginEnabled = SMAppService.mainApp.status == .enabled
        loginApprovalNeeded = SMAppService.mainApp.status == .requiresApproval
    }
    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            updateLoginStatus()
            if loginApprovalNeeded { setMessage("请在系统设置 → 通用 → 登录项中批准净桌。") }
        } catch { updateLoginStatus(); setMessage("登录时启动设置失败：\(error.localizedDescription)", error: true) }
    }

    func stop() {
        invalidateRecoveryCheck()
        dockClickController?.stop()
        escapeMonitor?.stop(); escapeMonitor = nil
        recoveryTimer?.invalidate()
        cancellation?.cancel(); hotKey?.stop(); barsHotKey?.stop(); permissionTimer?.invalidate()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }
}
