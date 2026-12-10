import AppKit
import Carbon
import ApplicationServices

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

final class FakeWindow {
    var minimized = false
    var fullScreen = false
    var onScreen = true
    var onScreenError: AXError?
    var role: String? = kAXWindowRole
    var subrole: String = kAXStandardWindowSubrole
    var writable = true
    var writeError: AXError = .success
    var applyWrite = true
    var readError: AXError?
    var writes: [Bool] = []
    var delay: TimeInterval = 0
    var pending: (TimeInterval, Bool)?
}

final class FakeAccess: WindowAccess {
    typealias Element = FakeWindow
    var applications: [pid_t: [FakeWindow]] = [:]
    var failures: [pid_t: AXError] = [:]
    var calls: [pid_t] = []
    var time: TimeInterval = 0
    var queryCost: TimeInterval = 0
    var writeTimes: [TimeInterval] = []
    var operations: [String] = []
    var afterWrite: (() -> Void)?
    func windows(pid: pid_t) -> AccessResult<[FakeWindow]> {
        calls.append(pid); time += queryCost
        if let error = failures[pid] { return .failure(error) }
        return .success(applications[pid] ?? [])
    }
    func bool(_ element: FakeWindow, _ attribute: String) -> AccessResult<Bool> {
        operations.append("read")
        if let error = element.readError { return .failure(error) }
        if let pending = element.pending, time >= pending.0 { element.minimized = pending.1; element.pending = nil }
        return .success(attribute == "AXFullScreen" ? element.fullScreen : element.minimized)
    }
    func string(_ element: FakeWindow, _ attribute: String) -> String? { attribute == kAXRoleAttribute ? element.role : element.subrole }
    func canWriteMinimized(_ element: FakeWindow) -> Bool { element.writable }
    func setMinimized(_ element: FakeWindow, _ minimized: Bool) -> AXError {
        operations.append(minimized ? "minimize" : "restore")
        writeTimes.append(time)
        element.writes.append(minimized)
        if element.applyWrite {
            if element.delay > 0 { element.pending = (time + element.delay, minimized) }
            else { element.minimized = minimized }
        }
        afterWrite?()
        return element.writeError
    }
    func same(_ lhs: FakeWindow, _ rhs: FakeWindow) -> Bool { lhs === rhs }
    func isOnScreen(_ element: FakeWindow, pid: pid_t) -> AccessResult<Bool> {
        if let error = element.onScreenError { return .failure(error) }
        return .success(element.onScreen)
    }
}

func target(_ pid: pid_t = 100) -> WindowTarget { WindowTarget(pid: pid, name: "测试应用 \(pid)") }
func engine(_ access: FakeAccess) -> WindowEngine<FakeAccess> {
    WindowEngine(access: access, now: { access.time }, pause: { access.time += $0 })
}

do {
    let access = FakeAccess()
    let regular = FakeWindow(), old = FakeWindow(), full = FakeWindow(), dialog = FakeWindow(), fixed = FakeWindow()
    old.minimized = true; full.fullScreen = true; dialog.subrole = kAXDialogSubrole; fixed.writable = false
    access.applications[100] = [regular, old, full, dialog, fixed]
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 1 && report.already == 1 && report.skipped == 3 && report.failed == 0, "mixed window result is accurate")
    expect(saved.count == 1, "only newly minimized window is saved")
    expect(full.writes.isEmpty && dialog.writes.isEmpty && fixed.writes.isEmpty && old.writes.isEmpty, "fullscreen, dialogs and existing minimized windows untouched")
    let (restored, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(restored == 1 && pending.isEmpty && !regular.minimized, "restore newly minimized window")
    expect(old.minimized, "pre-existing minimized window remains minimized")
}

do {
    let access = FakeAccess(), window = FakeWindow()
    window.writeError = .cannotComplete
    access.applications[100] = [window]
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 1 && saved.count == 1, "timeout followed by positive readback counts as success")
}
do {
    let access = FakeAccess(), window = FakeWindow()
    window.applyWrite = false
    access.applications[100] = [window]
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 0 && report.failed == 1, "write success without confirmation is not success")
    expect(saved.count == 1, "uncertain write retained for recovery")
}
do {
    let access = FakeAccess(), window = FakeWindow()
    window.applyWrite = false; window.writeError = .notImplemented
    access.applications[100] = [window]; access.failures[101] = .apiDisabled
    let (report, saved) = engine(access).minimize([target(), target(101)], cancelled: { false })
    expect(report.failed == 2 && report.succeeded == 0 && saved.isEmpty, "permission and unsupported writes reported accurately")
}
do {
    let access = FakeAccess(), window = FakeWindow()
    window.readError = .cannotComplete; access.applications[100] = [window]
    let (report, _) = engine(access).minimize([target()], cancelled: { false })
    expect(report.failed == 1 && window.writes.isEmpty, "state read failure does not change window")
}
do {
    let access = FakeAccess(); access.queryCost = 4
    access.applications[100] = [FakeWindow()]
    var worker = engine(access); worker.globalBudget = 3
    let (report, _) = worker.minimize([target(), target(101)], cancelled: { false })
    expect(report.interrupted && access.calls == [100], "global budget stops following applications")
}
do {
    let access = FakeAccess()
    let (report, _) = engine(access).minimize([target()], cancelled: { true })
    expect(report.interrupted && access.calls.isEmpty, "cancellation stops before window access")
}
do {
    let access = FakeAccess(), userRestored = FakeWindow(), closed = FakeWindow(), failed = FakeWindow()
    closed.readError = .invalidUIElement; failed.minimized = true; failed.applyWrite = false
    let saved = [userRestored, closed, failed].map { EngineSaved(pid: 100, application: "测试", element: $0) }
    let (count, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(count == 0 && pending.count == 1, "closed and user-restored windows removed; failed restore retained")
    expect(userRestored.writes.isEmpty && closed.writes.isEmpty, "restore never touches restored or closed windows")
}
do {
    let access = FakeAccess(), window = FakeWindow()
    window.minimized = true; window.readError = .apiDisabled
    let saved = [EngineSaved(pid: 100, application: "测试", element: window)]
    let (_, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(pending.count == 1 && window.writes.isEmpty, "permission revoked preserves recovery intent")
}
do {
    let flag = CancellationFlag()
    expect(!flag.cancelled, "cancel defaults false"); flag.cancel(); expect(flag.cancelled, "cancel updates")
    expect(Shortcut.standard.isValid, "default shortcut valid")
    expect(!Shortcut(keyCode: UInt32(kVK_ANSI_M), modifiers: 0, label: "M").isValid, "plain letter rejected")
    expect(!Shortcut(keyCode: 999, modifiers: UInt32(cmdKey), label: "M").isValid, "invalid keycode rejected")
    expect(!Shortcut(keyCode: UInt32(kVK_Command), modifiers: UInt32(cmdKey), label: "⌘").isValid, "modifier only rejected")
    let data = try JSONEncoder().encode(Shortcut.standard)
    let decoded = try JSONDecoder().decode(Shortcut.self, from: data)
    expect(decoded == .standard, "shortcut survives serialization")
}

do {
    let access = FakeAccess(), window = FakeWindow()
    window.delay = 0.6; access.applications[100] = [window]
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 1 && saved.count == 1, "wait for asynchronous minimize animation")
    let (count, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(count == 1 && pending.isEmpty, "wait for asynchronous restore animation")
}
do {
    let access = FakeAccess(), window = FakeWindow()
    access.applications[100] = [window]
    let (_, _) = engine(access).minimize([target()], cancelled: { false })
    window.minimized = false
    let (report, savedAgain) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 1 && savedAgain.count == 1, "repeated minimization produces a fresh batch")
}

do {
    let access = FakeAccess()
    let first = FakeWindow(), keptFromEarlier = FakeWindow(), newWindow = FakeWindow(), originallyMinimized = FakeWindow()
    originallyMinimized.minimized = true
    access.applications[100] = [first, keptFromEarlier, originallyMinimized]
    var batch = LastWindowBatch<EngineSaved<FakeWindow>>()
    expect(batch.nextAction == .minimize, "first shortcut action minimizes")
    let (_, roundOne) = engine(access).minimize([target()], cancelled: { false })
    batch.replace(with: roundOne)
    expect(batch.windows.count == 2 && batch.nextAction == .restore, "second shortcut action restores only latest batch")

    // A new minimize round after some manual window changes must replace the old batch.
    // One window from the earlier round stays minimized throughout.
    first.minimized = false
    access.applications[100] = [first, keptFromEarlier, newWindow, originallyMinimized]
    let (_, roundTwo) = engine(access).minimize([target()], cancelled: { false })
    batch.replace(with: roundTwo)
    expect(batch.windows.count == 2, "new round replaces rather than accumulates earlier batch")
    expect(batch.windows.contains(where: { $0.element === first }) && batch.windows.contains(where: { $0.element === newWindow }), "latest batch contains only windows newly collected in round two")
    expect(!batch.windows.contains(where: { $0.element === keptFromEarlier || $0.element === originallyMinimized }), "earlier and originally minimized windows excluded")
    let (restored, pending, _) = engine(access).restore(batch.windows, cancelled: { false })
    batch.finishRestore(pending: pending)
    expect(restored == 2 && !first.minimized && !newWindow.minimized, "restore reopens precisely latest batch")
    expect(keptFromEarlier.minimized && originallyMinimized.minimized, "restore leaves earlier and user-minimized windows closed")
    expect(batch.windows.isEmpty && batch.nextAction == .minimize, "third shortcut starts a fresh minimize cycle")
}
do {
    let access = FakeAccess(), successful = FakeWindow(), failed = FakeWindow()
    access.applications[100] = [successful, failed]
    var batch = LastWindowBatch<EngineSaved<FakeWindow>>()
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    batch.replace(with: saved)
    failed.applyWrite = false
    let (count, pending, _) = engine(access).restore(batch.windows, cancelled: { false })
    batch.finishRestore(pending: pending)
    expect(count == 1 && batch.windows.count == 1 && batch.windows[0].element === failed, "partial restore keeps only failures in latest batch")
    expect(batch.nextAction == .restore, "next shortcut retries pending restoration instead of minimizing more")
    failed.applyWrite = true
    let (retryCount, retryPending, _) = engine(access).restore(batch.windows, cancelled: { false })
    batch.finishRestore(pending: retryPending)
    expect(retryCount == 1 && batch.nextAction == .minimize, "successful retry returns to minimize mode")
    expect(successful.writes == [true, false], "successful prior restore is not repeated")
}
do {
    var batch = LastWindowBatch<Int>()
    batch.replace(with: [1, 2])
    batch.replace(with: [])
    expect(batch.windows.isEmpty && batch.nextAction == .minimize, "empty latest round cannot expose historical windows")
}

do {
    let access = FakeAccess()
    let windows = (0..<8).map { _ -> FakeWindow in let window = FakeWindow(); window.delay = 0.6; return window }
    access.applications[100] = Array(windows.prefix(4))
    access.applications[101] = Array(windows.suffix(4))
    var callbackCount = 0
    let (report, saved) = engine(access).minimize([target(), target(101)], cancelled: { false }, onRequestsDispatched: {
        callbackCount += 1; access.operations.append("local")
    })
    expect(report.succeeded == 8 && saved.count == 8, "batch minimizes windows across applications")
    expect(access.writeTimes.count == 8 && Set(access.writeTimes).count == 1, "all writes precede every animation wait")
    let firstWrite = access.operations.firstIndex(of: "minimize")!
    expect(Array(access.operations[firstWrite..<(firstWrite + 8)]) == Array(repeating: "minimize", count: 8), "no readback between minimize writes")
    expect(access.operations[firstWrite + 8] == "local" && callbackCount == 1, "local window request joins burst before readback")
    expect(access.time < 0.8, "eight animations share one settle interval instead of eight")
    access.operations = []; access.writeTimes = []
    let restoreStart = access.time
    let (count, pending, _) = engine(access).restore(saved, cancelled: { false }, onRequestsDispatched: { access.operations.append("local") })
    expect(count == 8 && pending.isEmpty, "batch restoration confirms all windows")
    expect(Set(access.writeTimes).count == 1, "restore writes do not wait for earlier animations")
    let firstRestore = access.operations.firstIndex(of: "restore")!
    expect(Array(access.operations[firstRestore..<(firstRestore + 8)]) == Array(repeating: "restore", count: 8), "no readback between restore requests")
    expect(access.operations[firstRestore + 8] == "local" && access.time - restoreStart < 0.8, "local restore and shared verification do not add per-window delay")
}
do {
    let access = FakeAccess(), slow = FakeWindow(), quick = FakeWindow()
    slow.delay = 2; quick.delay = 0.24
    access.applications[100] = [slow, quick]
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 1 && report.failed == 1 && saved.count == 2, "one slow animation does not block another; uncertain write is recoverable")
    expect(access.writeTimes == [0, 0], "slow first window cannot delay later write")
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    first.delay = 0.6
    access.applications[100] = [first, second]
    let cancel = CancellationFlag()
    access.afterWrite = { cancel.cancel() }
    var localCalled = false
    let (report, saved) = engine(access).minimize([target()], cancelled: { cancel.cancelled }, onRequestsDispatched: { localCalled = true })
    expect(first.writes == [true] && second.writes.isEmpty, "cancellation stops unsent requests")
    expect(report.interrupted && saved.count == 1 && saved[0].element === first, "cancel preserves already issued uncertain request")
    expect(!localCalled, "cancellation prevents local request")
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    first.minimized = true; second.minimized = true
    first.delay = 0.6
    let saved = [first, second].map { EngineSaved(pid: 100, application: "测试", element: $0) }
    let cancel = CancellationFlag()
    access.afterWrite = { cancel.cancel() }
    let (count, pending, _) = engine(access).restore(saved, cancelled: { cancel.cancelled })
    expect(count == 0 && pending.count == 2, "cancelled restore keeps issued uncertain and unsent snapshots")
    expect(first.writes == [false] && second.writes.isEmpty, "cancelled restore does not write later windows")
}

do {
    let access = FakeAccess()
    let windows = (0..<3).map { _ -> FakeWindow in let window = FakeWindow(); window.delay = 0.6; return window }
    access.applications[100] = windows
    var callbackTime: TimeInterval = -1
    let (report, saved) = engine(access).minimize([target()], mode: .sequential, cancelled: { false }, onRequestsDispatched: { callbackTime = access.time })
    expect(report.succeeded == 3 && saved.count == 3, "sequential mode saves exactly its successful batch")
    expect(access.writeTimes.count == 3 && access.writeTimes[1] - access.writeTimes[0] >= 0.6 && access.writeTimes[2] - access.writeTimes[1] >= 0.6, "sequential mode waits before issuing next window")
    expect(callbackTime >= 1.8, "own window is requested after sequential window confirmations")
    let first = access.operations.firstIndex(of: "minimize")!
    expect(access.operations[first + 1] == "read", "sequential mode reads state before next write")
    let (restored, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(restored == 3 && pending.isEmpty, "sequential batch retains normal last-batch restoration")
}
do {
    let access = FakeAccess(), slow = FakeWindow(), quick = FakeWindow()
    slow.delay = 3; quick.delay = 0.24
    access.applications[100] = [slow, quick]
    let (report, saved) = engine(access).minimize([target()], mode: .sequential, cancelled: { false })
    expect(report.failed == 1 && report.succeeded == 1 && saved.count == 2, "sequential confirmation timeout retains uncertain intent and continues")
    expect(access.writeTimes[1] >= 1.19 && access.writeTimes[1] <= 1.21, "sequential timeout wait is bounded")
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    first.delay = 0.6
    access.applications[100] = [first, second]
    let cancel = CancellationFlag(); access.afterWrite = { cancel.cancel() }
    let (report, saved) = engine(access).minimize([target()], mode: .sequential, cancelled: { cancel.cancelled })
    expect(report.interrupted && second.writes.isEmpty && saved.count == 1, "sequential cancellation retains only issued request")
}
do {
    let access = FakeAccess()
    let windows = (0..<4).map { _ -> FakeWindow in let window = FakeWindow(); window.delay = 0.6; return window }
    access.applications[100] = windows
    var worker = engine(access); worker.globalBudget = 0.8
    let (report, saved) = worker.minimize([target()], mode: .sequential, cancelled: { false })
    expect(report.interrupted && access.writeTimes.count == 2 && saved.count == 2, "sequential mode respects overall timeout without losing issued requests")
}
for mode in MinimizeMode.allCases {
    let access = FakeAccess(), old = FakeWindow(), newWindow = FakeWindow(), dialog = FakeWindow()
    old.minimized = true; dialog.subrole = kAXDialogSubrole
    access.applications[100] = [old, newWindow, newWindow, dialog]
    let (report, saved) = engine(access).minimize([target()], mode: mode, cancelled: { false })
    expect(report.succeeded == 1 && saved.count == 1 && newWindow.writes == [true], "both modes deduplicate and exclude previous minimized windows")
    let (_, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(pending.isEmpty && old.minimized && !newWindow.minimized, "both modes restore only latest newly collected windows")
    expect(MinimizeMode(rawValue: mode.rawValue) == mode, "mode raw value roundtrips for settings")
}
expect(MinimizeMode(rawValue: "unsupported") == nil, "invalid stored mode rejected")

// Recovery state resets on real window changes, never app activation alone.
func inspector(_ access: FakeAccess, budget: TimeInterval = 1.5) -> RecoveryInspector<FakeAccess> {
    RecoveryInspector(access: access, now: { access.time }, globalBudget: budget)
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    access.applications[100] = [first, second]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(saved.allSatisfy(\.confirmedMinimized), "successful minimize snapshots record confirmed baseline")
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    let unchanged = inspector(access).inspect(baseline, targets: [target()])
    expect(!unchanged.reset && unchanged.saved.count == 2, "no window change preserves last batch without a timer")
    first.minimized = false
    let result = inspector(access).inspect(unchanged.baseline, targets: [target()])
    expect(result.reset && result.saved.isEmpty, "manual expansion of one window invalidates entire previous batch")
    expect(second.minimized && second.writes == [true], "forgetting recovery never expands or alters other windows")
    let (_, next) = engine(access).minimize([target()], cancelled: { false })
    expect(next.count == 1 && next[0].element === first, "next minimize only collects currently expanded windows")
}
do {
    let access = FakeAccess(), first = FakeWindow(), oldVisible = FakeWindow()
    oldVisible.writable = false; access.applications[100] = [first, oldVisible]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    expect(!inspector(access).inspect(baseline, targets: [target()]).reset, "unchanged unsupported visible window does not immediately reset")
    let newWindow = FakeWindow(); access.applications[100]?.append(newWindow)
    expect(inspector(access).inspect(baseline, targets: [target()]).reset, "new ordinary window in existing app resets recovery")
}
do {
    let access = FakeAccess(), first = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target(), target(101)])
    expect(!inspector(access).inspect(baseline, targets: [target(101), target()]).reset, "activation order alone does not reset")
    expect(!inspector(access).inspect(baseline, targets: [target(), target(102)]).reset, "new process without ordinary window does not reset")
    access.applications[102] = [FakeWindow()]
    expect(inspector(access).inspect(baseline, targets: [target(), target(102)]).reset, "new process showing ordinary window resets")
}
do {
    let access = FakeAccess(), first = FakeWindow(), image = FakeWindow(), content = FakeWindow(), full = FakeWindow()
    image.subrole = "AXFloatingWindow"; content.role = kAXGroupRole; full.fullScreen = true
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    access.applications[100]?.append(contentsOf: [image, content, full])
    expect(!inspector(access).inspect(baseline, targets: [target()]).reset, "floating preview, internal content and fullscreen do not count as new ordinary window")
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    access.applications[100] = [first]; access.applications[101] = [second]
    let (_, saved) = engine(access).minimize([target(), target(101)], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target(), target(101)])
    access.applications[100] = []
    let closed = inspector(access).inspect(baseline, targets: [target(), target(101)])
    expect(!closed.reset && closed.saved.count == 1 && closed.saved[0].pid == 101, "closed window prunes only itself without resetting other saved windows")
    let exited = inspector(access).inspect(baseline, targets: [target(101)])
    expect(!exited.reset && exited.saved.count == 1 && exited.saved[0].pid == 101, "terminated app prunes only its snapshots")
    let allGone = inspector(access).inspect(baseline, targets: [])
    expect(!allGone.reset && allGone.saved.isEmpty, "all windows gone returns naturally to minimize")
}
do {
    let access = FakeAccess(), first = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    access.failures[100] = .cannotComplete
    let unavailable = inspector(access).inspect(baseline, targets: [target()])
    expect(!unavailable.reset && unavailable.saved.count == 1 && unavailable.incomplete, "failed app query preserves recovery rather than pretending app closed")
    access.failures = [:]; first.readError = .cannotComplete
    let stateUnavailable = inspector(access).inspect(baseline, targets: [target()])
    expect(!stateUnavailable.reset && stateUnavailable.saved.count == 1, "failed minimized query does not pretend manual expansion")
}
do {
    let access = FakeAccess(), first = FakeWindow(), unknown = FakeWindow()
    access.applications[100] = [first];access.applications[101] = [unknown];access.failures[101] = .cannotComplete
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target(), target(101)])
    access.failures = [:]
    let readable = inspector(access).inspect(baseline, targets: [target(), target(101)])
    expect(!readable.reset, "previously unreadable app establishes neutral first baseline rather than false new window")
    access.applications[101]?.append(FakeWindow())
    expect(inspector(access).inspect(readable.baseline, targets: [target(), target(101)]).reset, "new window after previously unknown app baseline is detectable")
}
do {
    let access = FakeAccess(), first = FakeWindow(), uncertain = FakeWindow()
    uncertain.applyWrite = false;access.applications[100] = [first, uncertain]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(saved[0].confirmedMinimized && !saved[1].confirmedMinimized, "uncertain write is distinguishable from confirmed minimization")
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    let unchanged = inspector(access).inspect(baseline, targets: [target()])
    expect(!unchanged.reset && unchanged.saved.count == 2, "never-minimized uncertain window cannot invalidate new batch")
    uncertain.minimized = true
    let settled = inspector(access).inspect(unchanged.baseline, targets: [target()])
    expect(settled.saved.allSatisfy(\.confirmedMinimized), "later positive minimized readback promotes uncertain write")
    uncertain.minimized = false
    expect(inspector(access).inspect(settled.baseline, targets: [target()]).reset, "subsequent expansion of delayed minimize is detected")
}
do {
    let access = FakeAccess(), first = FakeWindow(), unknown = FakeWindow()
    access.applications[100] = [first, unknown]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    unknown.readError = .cannotComplete
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    unknown.readError = nil
    let next = inspector(access).inspect(baseline, targets: [target()])
    expect(!next.reset, "unknown initial window state becoming readable does not imply expansion")
}
do {
    let access = FakeAccess(), first = FakeWindow();first.minimized = true
    access.applications[100] = [first];access.queryCost = 2
    let saved = [EngineSaved(pid: 100, application: "测试", element: first, confirmedMinimized: true)]
    let result = inspector(access, budget: 0.2).inspect(RecoveryBaseline(knownPIDs: [100,101], saved: saved), targets: [target(), target(101)])
    expect(result.incomplete && access.calls == [100] && result.saved.count == 1 && !result.reset, "observation budget bounds following queries and preserves recovery")
    access.calls = []
    let cancelled = inspector(access).inspect(result.baseline, targets: [target()], cancelled: { true })
    expect(cancelled.incomplete && access.calls.isEmpty && cancelled.saved.count == 1, "cancelled observation performs no AX calls or destructive state transition")
}

do {
    let access = FakeAccess(), first = FakeWindow(), hiddenWindow = FakeWindow()
    first.minimized = true
    access.applications[100] = [first];access.applications[101] = [hiddenWindow]
    let saved = [EngineSaved(pid: 100, application: "测试", element: first, confirmedMinimized: true)]
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    let hiddenTarget = WindowTarget(pid: 101, name: "隐藏应用", isHidden: true)
    let hidden = inspector(access).inspect(baseline, targets: [target(), hiddenTarget])
    expect(!hidden.reset && hidden.saved.count == 1, "hidden app with AXMinimized false is not a visible new-window signal")
    let visible = inspector(access).inspect(hidden.baseline, targets: [target(), target(101)])
    expect(visible.reset, "explicit hidden-to-visible ordinary window transition resets recovery")
}

// Accepted delayed restore completion is our own operation, not user activity.
do {
    let access = FakeAccess(), delayed = FakeWindow(), failed = FakeWindow()
    access.applications[100] = [delayed, failed]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    delayed.delay = 2; failed.applyWrite = false; failed.writeError = .notImplemented
    let (_, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(pending.count == 2 && pending.contains(where: { $0.element === delayed && $0.restoreRequested }), "pending accepted restore keeps its operation source")
    expect(pending.contains(where: { $0.element === failed && !$0.restoreRequested }), "rejected restore is not falsely tagged as own expansion")
    let baseline = inspector(access).capture(saved: pending, targets: [target()])
    access.time += 2
    let completed = inspector(access).inspect(baseline, targets: [target()])
    expect(!completed.reset && completed.saved.count == 1 && completed.saved[0].element === failed, "delayed own restore completion only prunes its target, preserving other failed windows")
    expect(!completed.criticalUnknown, "remaining minimized target has readable recovery state")
    expect(!inspector(access).inspect(completed.baseline, targets: [target()]).reset, "later polls do not rediscover our completed restore as manual work")
    let newWindow = FakeWindow();access.applications[100]?.append(newWindow)
    expect(inspector(access).inspect(completed.baseline, targets: [target()]).reset, "own delayed completion does not suppress other newly opened windows")
}
do {
    let access = FakeAccess(), first = FakeWindow(), newWindow = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    newWindow.readError = .cannotComplete;access.applications[101] = [newWindow]
    let unknown = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101)
    expect(!unknown.reset && unknown.criticalUnknown && unknown.baseline.pendingNewPIDs.contains(101), "new app attribute failure remains pending without inventing a manual expansion")
    newWindow.readError = nil
    expect(inspector(access).inspect(unknown.baseline, targets: [target(), target(101)], criticalPID: 101).reset, "new app first readable visible window still invalidates batch after temporary failure")
}
do {
    let access = FakeAccess(), first = FakeWindow(), newWindow = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    newWindow.role = nil;access.applications[101] = [newWindow]
    let unknown = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101)
    expect(unknown.criticalUnknown && !unknown.reset, "unknown foreground role is not assumed to be a sheet or empty app")
    newWindow.role = kAXWindowRole
    expect(inspector(access).inspect(unknown.baseline, targets: [target(), target(101)], criticalPID: 101).reset, "new process origin survives temporary missing role")
}
do {
    let access = FakeAccess(), first = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target(), target(101)])
    access.failures[101] = .cannotComplete
    let background = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 100)
    expect(!background.criticalUnknown && background.incomplete, "unrelated unavailable background app does not block restoration")
    let foreground = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101)
    expect(foreground.criticalUnknown && !foreground.reset && foreground.saved.count == 1, "unavailable foreground query records uncertainty and preserves recovery targets")
    first.readError = .cannotComplete
    expect(inspector(access).inspect(baseline, targets: [target()]).criticalUnknown, "unknown saved window state is diagnostic rather than a whole-batch veto")
}
do {
    let access = FakeAccess(), first = FakeWindow(), sheet = FakeWindow()
    access.applications[100] = [first];sheet.subrole = kAXDialogSubrole;access.applications[101] = [sheet]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    expect(!inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101).criticalUnknown, "legitimate foreground sheet without ordinary window does not block decision")
    access.applications[101] = []
    expect(!inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101).criticalUnknown, "foreground app with positively empty window list is not unknown")
}

// A partial minimize report must not trap all confirmed windows behind one
// unresponsive or unconfirmed snapshot. Restore examines each saved window.
do {
    let access = FakeAccess()
    let regular = [FakeWindow(), FakeWindow(), FakeWindow()]
    let uncertain = FakeWindow(), old = FakeWindow()
    uncertain.applyWrite = false; old.minimized = true
    let skipped = (0..<4).map { _ -> FakeWindow in let w = FakeWindow(); w.writable = false; return w }
    access.applications[100] = regular + [uncertain, old] + skipped
    let (report, saved) = engine(access).minimize([target()], cancelled: { false })
    expect(report.succeeded == 3 && report.already == 1 && report.skipped == 4 && report.failed == 1,
           "reported 3 minimized / 1 already / 4 skipped / 1 unfinished is reproducible")
    expect(saved.count == 4 && saved.filter(\.confirmedMinimized).count == 3,
           "partial report retains all confirmed windows plus only uncertain accepted intent")
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    uncertain.readError = .cannotComplete
    let checked = inspector(access).inspect(baseline, targets: [target()])
    expect(!checked.reset && checked.criticalUnknown && checked.saved.count == 4,
           "one unreadable snapshot does not invent user activity or lose the three confirmed targets")
    let (restored, pending, _) = engine(access).restore(checked.saved, cancelled: { false })
    expect(restored == 3 && regular.allSatisfy { !$0.minimized },
           "three readable windows restore despite a fourth snapshot timing out")
    expect(regular.allSatisfy { $0.writes == [true, false] } && old.writes.isEmpty,
           "confirmed windows receive one restore and originally minimized window remains untouched")
    expect(pending.count == 1 && pending[0].element === uncertain,
           "only unreadable target is retained for a later retry")
    var batch = LastWindowBatch<EngineSaved<FakeWindow>>()
    batch.replace(with: checked.saved); batch.finishRestore(pending: pending)
    expect(batch.nextAction == .restore && batch.windows.count == 1,
           "partial restore remains a retry action instead of starting another minimize round")
    uncertain.readError = nil
    let (_, retried, _) = engine(access).restore(batch.windows, cancelled: { false })
    expect(retried.isEmpty && regular.allSatisfy { $0.writes == [true, false] },
           "later positive already-visible read removes uncertain intent without repeating successful restores")
}
for unknownKind in ["app-timeout", "missing-role", "sheet"] {
    let access = FakeAccess(), window = FakeWindow(), front = FakeWindow()
    access.applications[100] = [window]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target(), target(101)])
    access.applications[101] = [front]
    if unknownKind == "app-timeout" { access.failures[101] = .cannotComplete }
    if unknownKind == "missing-role" { front.role = nil }
    if unknownKind == "sheet" { front.subrole = kAXDialogSubrole }
    let result = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101)
    expect(!result.reset && result.saved.count == 1,
           "unrelated foreground \(unknownKind) preserves actual recovery batch")
    let (restored, pending, _) = engine(access).restore(result.saved, cancelled: { false })
    expect(restored == 1 && pending.isEmpty && !window.minimized,
           "unrelated foreground \(unknownKind) cannot veto normal window restoration")
}
do {
    let access = FakeAccess(), readable = FakeWindow(), closed = FakeWindow(), unreadable = FakeWindow()
    readable.minimized = true; closed.readError = .invalidUIElement
    unreadable.minimized = true; unreadable.readError = .cannotComplete
    let saved = [closed, unreadable, readable].map { EngineSaved(pid: 100, application: "测试", element: $0, confirmedMinimized: true) }
    let (count, pending, _) = engine(access).restore(saved, cancelled: { false })
    expect(count == 1 && !readable.minimized, "closed and unavailable targets before a healthy target do not stop restoration")
    expect(pending.count == 1 && pending[0].element === unreadable,
           "closed target is removed while temporarily unreadable target remains recoverable")
    expect(closed.writes.isEmpty && unreadable.writes.isEmpty,
           "restore never writes to known closed or unreadable target")
}

// Non-minimized does not mean visible: apps may expose inactive internal
// windows and windows on another Space in AXWindows.
do {
    let access = FakeAccess(), first = FakeWindow(), internalWindow = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    internalWindow.onScreen = false; access.applications[100]?.append(internalWindow)
    let hidden = inspector(access).inspect(baseline, targets: [target()])
    expect(!hidden.reset && hidden.saved.count == 1, "new non-minimized offscreen/internal AX window does not clear recovery")
    expect(!inspector(access).inspect(hidden.baseline, targets: [target()]).reset,
           "repeated reads of offscreen window never turn activation into a batch reset")
    internalWindow.onScreen = true
    expect(inspector(access).inspect(hidden.baseline, targets: [target()]).reset,
           "previously offscreen ordinary window becoming truly onscreen counts as new visible work")
}
do {
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    access.applications[100] = [first, second]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    first.minimized = false; first.onScreen = false
    let offscreen = inspector(access).inspect(baseline, targets: [target()])
    expect(!offscreen.reset && offscreen.saved.count == 2,
           "saved window non-minimized on another Space is not proof of user expansion")
    first.onScreen = true
    expect(inspector(access).inspect(offscreen.baseline, targets: [target()]).reset,
           "confirmed saved window truly visible after expansion still resets the batch")
}
do {
    let access = FakeAccess(), first = FakeWindow(), unknown = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    unknown.onScreenError = .cannotComplete;access.applications[101] = [unknown]
    let unreadable = inspector(access).inspect(baseline, targets: [target(), target(101)], criticalPID: 101)
    expect(!unreadable.reset && unreadable.saved.count == 1 && unreadable.incomplete,
           "missing CG/AX geometry information is unknown rather than visible work")
    let (restored, pending, _) = engine(access).restore(unreadable.saved, cancelled: { false })
    expect(restored == 1 && pending.isEmpty,
           "visibility detector failure cannot block normal saved-window restoration")
}
do {
    let access = FakeAccess(), first = FakeWindow(), hiddenNew = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    let baseline = inspector(access).capture(saved: saved, targets: [target()])
    hiddenNew.onScreen = false;access.applications[101] = [hiddenNew]
    let newProcess = inspector(access).inspect(baseline, targets: [target(), target(101)])
    expect(!newProcess.reset, "new app process without an actual onscreen window cannot clear recovery")
    hiddenNew.onScreen = true
    expect(inspector(access).inspect(newProcess.baseline, targets: [target(), target(101)]).reset,
           "new app visible window is detected when it actually appears onscreen")
}
do {
    let frame = CGRect(x: 100, y: 200, width: 600, height: 400)
    let surface = OnScreenWindowGeometry(pid: 100, layer: 0, alpha: 1, frame: frame)
    expect(surface.matches(pid: 100, frame: frame), "same owner and exact top-left geometry identifies onscreen ordinary window")
    expect(surface.matches(pid: 100, frame: CGRect(x: 102, y: 198, width: 602, height: 398)),
           "two point geometry tolerance covers rounding")
    expect(!surface.matches(pid: 101, frame: frame), "same rectangle in another app is never a visible match")
    expect(!surface.matches(pid: 100, frame: CGRect(x: 100, y: 203, width: 600, height: 400)),
           "nearby but different window frame is not an onscreen match")
    expect(!OnScreenWindowGeometry(pid: 100, layer: 3, alpha: 1, frame: frame).matches(pid: 100, frame: frame),
           "raised overlay surface does not prove ordinary window visibility")
    expect(!OnScreenWindowGeometry(pid: 100, layer: 0, alpha: 0, frame: frame).matches(pid: 100, frame: frame),
           "fully transparent surface is not visible work")
}

// AX success can precede the on-screen animation. Keep provenance even for
// successful targets no longer in pending, until their first visible readback.
do {
    let access = FakeAccess(), successful = FakeWindow(), failed = FakeWindow()
    access.applications[100] = [successful, failed]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    successful.onScreen = false
    failed.applyWrite = false; failed.writeError = .notImplemented
    var accepted: [EngineSaved<FakeWindow>] = []
    let (restored, pending, _) = engine(access).restore(saved, cancelled: { false }, onRestoreAccepted: { accepted.append($0) })
    expect(restored == 1 && pending.count == 1 && pending[0].element === failed,
           "successful AX restore is removed from pending even while its window animation remains offscreen")
    expect(accepted.count == 1 && accepted[0].element === successful && accepted[0].restoreRequested,
           "accepted restore callback records successful window and excludes rejected request")
    let baseline = inspector(access).capture(saved: pending, targets: [target()], ownRestores: accepted)
    expect(baseline.ownRestores.count == 1 && baseline.ownRestores[0].element === successful,
           "capture retains accepted provenance independently of pending recovery list")
    let notVisibleYet = inspector(access).inspect(baseline, targets: [target()])
    expect(!notVisibleYet.reset && notVisibleYet.saved.count == 1 && notVisibleYet.baseline.ownRestores.count == 1,
           "offscreen animation preserves remaining failed window and provenance")
    successful.onScreen = true
    let visible = inspector(access).inspect(notVisibleYet.baseline, targets: [target()])
    expect(!visible.reset && visible.saved.count == 1 && visible.saved[0].element === failed,
           "own successful window appearing onscreen does not clear unrelated pending recovery")
    expect(visible.baseline.ownRestores.isEmpty,
           "first on-screen confirmation consumes accepted restore provenance")
    expect(!inspector(access).inspect(visible.baseline, targets: [target()]).reset,
           "own completed animation remains a neutral baseline on later polls")
    access.applications[100]?.append(FakeWindow())
    expect(inspector(access).inspect(visible.baseline, targets: [target()]).reset,
           "consumed restore provenance does not suppress later genuinely new windows")
}
do {
    let access = FakeAccess(), first = FakeWindow()
    access.applications[100] = [first]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    var accepted: [EngineSaved<FakeWindow>] = []
    let (_, pending, _) = engine(access).restore(saved, cancelled: { false }, onRestoreAccepted: { accepted.append($0) })
    expect(pending.isEmpty && accepted.count == 1,
           "callback includes accepted restore when the whole operation succeeds")
    expect(inspector(access).capture(saved: pending, targets: [target()], ownRestores: accepted).ownRestores.isEmpty,
           "already on-screen accepted restore does not retain unnecessary provenance")
}
do {
    let access = FakeAccess(), first = FakeWindow(), other = FakeWindow()
    access.applications[100] = [first, other]
    let (_, saved) = engine(access).minimize([target()], cancelled: { false })
    first.onScreen = false;other.applyWrite = false;other.writeError = .notImplemented
    var accepted: [EngineSaved<FakeWindow>] = []
    let (_, pending, _) = engine(access).restore(saved, cancelled: { false }, onRestoreAccepted: { accepted.append($0) })
    let baseline = inspector(access).capture(saved: pending, targets: [target()], ownRestores: accepted)
    // A retry must carry the outstanding list into its new capture, as AppModel
    // does, even if this attempt sends no new accepted requests for that window.
    let (_, retryPending, _) = engine(access).restore(pending, cancelled: { false })
    let recaptured = inspector(access).capture(saved: retryPending, targets: [target()], ownRestores: baseline.ownRestores)
    first.onScreen = true
    expect(!inspector(access).inspect(recaptured, targets: [target()]).reset,
           "outstanding successful animation provenance survives a retry and recapture")
}

final class FakeBarAccess: SystemBarAccess {
    var state: BarState
    var writes: [(BarState, BarTargets)] = []
    var reads = 0
    var failRead = false
    var failWriteOnce = false
    var ignoreWriteOnce = false
    init(_ state: BarState) { self.state = state }
    func read() throws -> BarState {
        reads += 1
        if failRead { throw SystemBarError.automationDenied }
        return state
    }
    func write(_ new: BarState, targets: BarTargets) throws {
        writes.append((new, targets))
        if ignoreWriteOnce { ignoreWriteOnce = false; return }
        if targets.menuBar { state.menuBar = new.menuBar }
        if failWriteOnce { failWriteOnce = false; throw SystemBarError.execution("partial write") }
        if targets.dock { state.dock = new.dock }
    }
}

for menu in [false, true] {
    for dock in [false, true] {
        for targets in [BarTargets(menuBar: true, dock: false), BarTargets(menuBar: false, dock: true), BarTargets()] {
            let access = FakeBarAccess(BarState(menuBar: menu, dock: dock))
            let controller = SystemBarController(access: access)
            let result = try controller.toggle(targets)
            let hide = !((!targets.menuBar || menu) && (!targets.dock || dock))
            expect(result.menuBar == (targets.menuBar ? hide : menu), "menu bar only follows selected target")
            expect(result.dock == (targets.dock ? hide : dock), "dock only follows selected target")
            expect(access.reads == 2 && access.writes.count == 1, "system setting is read before and verified after mutation")
            let second = try controller.toggle(targets)
            expect(second.menuBar == (targets.menuBar ? !hide : menu) && second.dock == (targets.dock ? !hide : dock), "second invocation shows selected system bars and preserves unselected state")
        }
    }
}
do {
    let access = FakeBarAccess(BarState(menuBar: false, dock: true))
    do { _ = try SystemBarController(access: access).toggle(BarTargets(menuBar: false, dock: false)); expect(false, "empty targets rejected") }
    catch { expect(access.reads == 0 && access.writes.isEmpty, "empty targets do not access system settings") }
}
do {
    let access = FakeBarAccess(BarState(menuBar: false, dock: true)); access.failRead = true
    do { _ = try SystemBarController(access: access).toggle(BarTargets()); expect(false, "denied automation rejected") }
    catch { expect(access.writes.isEmpty, "automation denial never changes settings") }
}
do {
    let before = BarState(menuBar: false, dock: false)
    let access = FakeBarAccess(before); access.failWriteOnce = true
    do { _ = try SystemBarController(access: access).toggle(BarTargets()); expect(false, "partial failure rejected") }
    catch { expect(access.state == before && access.writes.count == 2, "partial setting write rolls back selected settings") }
}
do {
    let before = BarState(menuBar: false, dock: true)
    let access = FakeBarAccess(before); access.ignoreWriteOnce = true
    do { _ = try SystemBarController(access: access).toggle(BarTargets(menuBar: true, dock: false)); expect(false, "unconfirmed result rejected") }
    catch {
        expect(access.state == before && access.writes.count == 2, "verification mismatch restores original selected preference")
        expect(access.writes.allSatisfy { !$0.1.dock }, "rollback never touches unselected dock")
    }
}
expect(Shortcut.barsStandard.isValid && !Shortcut.barsStandard.matches(.standard), "default hotkeys are valid and independent")
expect(Shortcut(keyCode: Shortcut.standard.keyCode, modifiers: Shortcut.standard.modifiers, label: "different label").matches(.standard), "duplicate detection uses physical shortcut rather than display label")
let selected = BarTargets(menuBar: false, dock: true)
let serialized = try JSONEncoder().encode(selected)
let decodedTargets = try JSONDecoder().decode(BarTargets.self, from: serialized)
expect(decodedTargets == selected, "multi-select targets serialize independently")

func layer(_ id: Int, _ kind: EscapeLayerKind, close: Int? = nil, cancel: Int? = nil, nativeCancel: Bool = false) -> EscapeLayer<Int> {
    EscapeLayer(element: id, kind: kind, close: close, cancel: cancel, supportsCancel: nativeCancel)
}
do {
    let result = EscapeSelectionPolicy.select([layer(1, .window, close: 10)])
    expect(result?.layer == 1 && result?.control == 10 && result?.action == .closeButton, "ordinary window requests its own normal close")
    expect(EscapeSelectionPolicy.select([layer(1, .window)]) == nil, "disabled close is not forced")
}
do {
    let result = EscapeSelectionPolicy.select([layer(2, .overlay, close: 20), layer(1, .window, close: 10)])
    expect(result?.layer == 2 && result?.control == 20, "top preview closes without choosing parent")
    expect(EscapeSelectionPolicy.select([layer(2, .overlay), layer(1, .window, close: 10)]) == nil, "unclosable overlay never falls through to parent")
    let cancel = EscapeSelectionPolicy.select([layer(2, .overlay, cancel: 21)])
    expect(cancel?.control == 21 && cancel?.action == .cancelButton, "dialog cancel control is normal native cancellation")
    let direct = EscapeSelectionPolicy.select([layer(2, .overlay, nativeCancel: true)])
    expect(direct?.control == 2 && direct?.action == .cancel, "semantic cancel action closes only overlay")
}
do {
    // Internal page controls never enter the ordered top-level layer list.
    let result = EscapeSelectionPolicy.select([layer(1, .window, close: 10)])
    expect(result?.control == 10 && result?.control != 99, "tab close button is never used instead of window control")
    expect(EscapeSelectionPolicy.select([layer(3, .content, close: 99), layer(1, .window, close: 10)]) == nil, "content is not a closable top-level surface")
}
for route in [EscapeTransaction.Route.native, .close] {
    var press = EscapeTransaction()
    expect(press.resolve(route), "one physical press commits one action")
    expect(!press.resolve(.native) && !press.resolve(.close), "same ESC cannot cancel overlay and close exposed parent")
}
do {
    var first = EscapeTransaction()
    let target = EscapeSelectionPolicy.select([layer(2, .overlay, close: 20), layer(1, .window, close: 10)])!
    expect(first.resolve(.close) && target.control == 20, "first key targets image overlay")
    let exposedParent = EscapeSelectionPolicy.select([layer(1, .window, close: 10)])!
    expect(!first.resolve(.close), "late event for same physical press cannot use exposed parent")
    var second = EscapeTransaction()
    expect(second.resolve(.close) && exposedParent.control == 10, "separate second physical press targets main window")
}
do {
    var press = EscapeTransaction()
    expect(press.resolve(.native), "screenshot Escape delivered to system")
    expect(!press.resolve(.close), "native screenshot cancel cannot later close underlying app")
}
do {
    var press = EscapeTransaction(); press.cancel()
    expect(!press.resolve(.close) && !press.resolve(.native), "cancelled operation stays cancelled")
}
expect(EscapeSelectionPolicy.mayCloseSameTarget(sameRoot: true, sameLayer: true, sameControl: true, cancelled: false), "stable current top layer may close")
for flags in [(false,true,true,false), (true,false,true,false), (true,true,false,false), (true,true,true,true)] {
    expect(!EscapeSelectionPolicy.mayCloseSameTarget(sameRoot: flags.0, sameLayer: flags.1, sameControl: flags.2, cancelled: flags.3), "focus/layer/control change or cancellation prevents stale close")
}
// Saving is not a branch: one normal close request is committed, whatever dialog
// the application presents afterwards belongs to the app, not a second action.
do {
    var press = EscapeTransaction()
    let result = EscapeSelectionPolicy.select([layer(1, .window, close: 10)])
    expect(result?.action == .closeButton && press.resolve(.close), "unsaved document receives one normal close request")
    expect(!press.resolve(.close) && !press.resolve(.native), "save prompt cannot receive a second action from same press")
}
expect(EscapeSelectionPolicy.actionTimeout >= 1.5, "normal close actions do not inherit discovery timeout")
expect(!EscapeSelectionPolicy.blocksForForeignWindow(layer: 0, width: 1920, height: 1080), "ordinary VM/app ahead is not a capture overlay")
expect(EscapeSelectionPolicy.blocksForForeignWindow(layer: 1000, width: 1920, height: 1080), "screen capture layer keeps native cancel")
expect(EscapeSelectionPolicy.isCancelControl(identifier: "CancelButton", title: nil, role: kAXButtonRole, enabled: true), "standard save sheet child Cancel supported")
expect(!EscapeSelectionPolicy.isCancelControl(identifier: "DontSaveButton", title: "删除", role: kAXButtonRole, enabled: true), "never choose discard document")
expect(!EscapeSelectionPolicy.isCancelControl(identifier: "OKButton", title: "保存", role: kAXButtonRole, enabled: true), "never choose Save automatically")
expect(!EscapeSelectionPolicy.isCancelControl(identifier: "CancelButton", title: "取消", role: kAXButtonRole, enabled: false), "disabled cancel cannot be chosen")
expect(!EscapeSelectionPolicy.mayForwardUnknown(isRecognizedOverlay: false), "failed ordinary-window detection must not replay ESC and close an internal page")
expect(EscapeSelectionPolicy.mayForwardUnknown(isRecognizedOverlay: true), "identified native overlay may receive original cancellation")
expect(!EscapeSelectionPolicy.blocksForForeignWindow(layer: 20, width: 1920, height: 1080, systemAuxiliary: true), "Dock system helper is not a screenshot blocker")
expect(!EscapeSelectionPolicy.blocksForForeignWindow(layer: 3, width: 500, height: 300, systemAuxiliary: true), "known system auxiliary layer does not disable every application")
expect(EscapeSelectionPolicy.blocksForForeignWindow(layer: 1000, width: 1920, height: 1080, systemAuxiliary: false), "third-party screenshot selection retains native Escape")
do {
    var press = EscapeTransaction()
    press.cancel()
    expect(!press.resolve(.native) && !press.resolve(.close), "failed ordinary inspection cannot replay key and close a tab")
}
// Fullscreen takes precedence over the overlay's own windowed state. AX failures
// must not become permission to close; unsupported optional attributes stay compatible.
do {
    let evaluate = EscapeFullScreenPolicy.evaluate
    let permits = EscapeFullScreenPolicy.permitsClose
    expect(!permits(evaluate([.fullScreen])), "fullscreen window cannot close")
    expect(!permits(evaluate([.windowed, .fullScreen])), "fullscreen parent protects its floating panel")
    expect(!permits(evaluate([.unsupported, .fullScreen])), "unsupported sheet cannot bypass fullscreen owner")
    expect(!permits(evaluate([.unavailable, .fullScreen])), "known fullscreen remains protected even when another query fails")
    expect(permits(evaluate([.windowed])), "ordinary window retains close behavior")
    expect(permits(evaluate([.windowed, .windowed])), "ordinary overlay and owner retain close behavior")
    expect(permits(evaluate([.unsupported])), "apps without optional fullscreen attribute still work")
    expect(!permits(evaluate([.unavailable])), "fullscreen lookup timeout cannot authorize close")
    expect(!permits(evaluate([.windowed, .unavailable])), "owner query failure cannot authorize close")
    expect(!permits(evaluate([])), "missing fullscreen inspection cannot authorize close")
    let before = evaluate([.windowed]), after = evaluate([.fullScreen])
    expect(permits(before) && !permits(after), "entering fullscreen before execution blocks a previously prepared action")
    expect(permits(evaluate([.windowed])), "leaving fullscreen re-enables ordinary close on a separate key")
}
// —— 程序坞单击智能切换：纯逻辑覆盖（假 locator / 假元素，不依赖真实 AX）——

final class StubDockLocator: DockIconLocator {
    var result: DockLayout?
    var calls = 0
    init(_ result: DockLayout? = nil) { self.result = result }
    func locate() -> DockLayout? { calls += 1; return result }
}

do {
    let frame = CGRect(x: 100, y: 200, width: 60, height: 40)
    let icon = DockIcon(frame: frame, title: "测试应用", subrole: "AXApplicationDockItem")
    let ax = DockLayout(bounds: frame, icons: [icon], stampedAt: 0)
    var estimated = DockLayout(bounds: frame, icons: [icon], stampedAt: 0)
    estimated.estimated = true
    expect(DockGeometry.hitMargin == 2, "dock hit margin is two points")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 130, y: 220), in: ax) == icon, "dock icon center is hit")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 98.5, y: 220), in: ax) == icon, "hit inside expanded margin")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 97, y: 220), in: ax) == nil, "hit beyond margin passes through")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 130, y: 197), in: ax) == nil, "vertical miss beyond margin passes through")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 130, y: 220), in: estimated) == icon, "estimated slot center is in confidence band")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 106, y: 220), in: estimated) == nil, "estimated slot edge is outside confidence band")
    expect(DockGeometry.hitIcon(at: CGPoint(x: 101, y: 220), in: ax) == icon, "AX layout has no confidence band restriction")
    expect(DockGeometry.inConfidenceBand(CGPoint(x: 130, y: 220), slot: frame), "central band accepts middle point")
    expect(!DockGeometry.inConfidenceBand(CGPoint(x: 100, y: 200), slot: frame), "central band rejects slot corner")
}

do {
    let horizontal = DockGeometry.evenSplit(bounds: CGRect(x: 10, y: 20, width: 300, height: 60), count: 3)
    expect(horizontal.count == 3, "horizontal dock splits into all slots")
    expect(horizontal[0] == CGRect(x: 10, y: 20, width: 100, height: 60), "horizontal first slot")
    expect(horizontal[2] == CGRect(x: 210, y: 20, width: 100, height: 60), "horizontal last slot")
    let vertical = DockGeometry.evenSplit(bounds: CGRect(x: 5, y: 0, width: 60, height: 240), count: 4)
    expect(vertical.count == 4, "vertical dock splits into all slots")
    expect(vertical[0] == CGRect(x: 5, y: 0, width: 60, height: 60), "vertical first slot")
    expect(vertical[3] == CGRect(x: 5, y: 180, width: 60, height: 60), "vertical last slot")
    expect(DockGeometry.evenSplit(bounds: .zero, count: 3).isEmpty, "empty dock bounds produce no slots")
    expect(DockGeometry.evenSplit(bounds: CGRect(x: 0, y: 0, width: 100, height: 50), count: 0).isEmpty, "zero slot count produces no slots")
}

do {
    let icon = DockIcon(frame: CGRect(x: 0, y: 0, width: 60, height: 60), title: "A", subrole: "AXApplicationDockItem")
    let other = DockIcon(frame: CGRect(x: 60, y: 0, width: 60, height: 60), title: "B", subrole: "AXApplicationDockItem")
    var session = DockClickSession()
    expect(session.current == nil, "session starts with no press")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    let valid = session.endPress(location: CGPoint(x: 32, y: 31), time: 100.3, releasedIcon: icon)
    expect(valid?.pid == 7 && valid?.time == 100, "short click keeps target pid and monotonic timestamp")
    expect(valid?.action == .collapse(7), "press keeps the action decided at mouse-down")
    expect(session.current == nil, "completed press is consumed")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    expect(session.endPress(location: CGPoint(x: 35, y: 30), time: 100.3, releasedIcon: icon) == nil,
           "displacement of five points is a drag, not a click")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    expect(session.endPress(location: CGPoint(x: 34.9, y: 30), time: 100.3, releasedIcon: icon)?.pid == 7,
           "displacement below five points stays a click")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    expect(session.endPress(location: CGPoint(x: 30, y: 30), time: 100.6, releasedIcon: icon) == nil,
           "press held for six tenths of a second is released untouched")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    expect(session.endPress(location: CGPoint(x: 30, y: 30), time: 100.59, releasedIcon: icon)?.pid == 7,
           "press shorter than six tenths is a click")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    session.noteMovement(location: CGPoint(x: 36, y: 30))
    expect(session.endPress(location: CGPoint(x: 36, y: 30), time: 100.2, releasedIcon: icon) == nil,
           "drag event invalidates a pending press")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    session.noteMovement(location: CGPoint(x: 33, y: 30))
    expect(session.endPress(location: CGPoint(x: 33, y: 30), time: 100.2, releasedIcon: icon)?.pid == 7,
           "small movement below drag threshold is harmless")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: 7, action: .collapse(7)))
    expect(session.endPress(location: CGPoint(x: 92, y: 30), time: 100.2, releasedIcon: other) == nil,
           "release on a different icon is never a click")
    var fresh = DockClickSession()
    expect(fresh.endPress(location: CGPoint(x: 30, y: 30), time: 100, releasedIcon: icon) == nil,
           "mouseUp without a press passes through")
    session.beginPress(DockClickSession.Press(location: CGPoint(x: 30, y: 30), time: 100, icon: icon, pid: nil, action: .pass))
    let anonymous = session.endPress(location: CGPoint(x: 30, y: 30), time: 100.2, releasedIcon: icon)
    expect(anonymous != nil && anonymous?.pid == nil, "unresolved identity never yields a target pid")
}

do {
    expect(DockClickPolicy.dragThreshold == 5 && DockClickPolicy.maxPressDuration == 0.6,
           "click thresholds match drag and hold limits")
    expect(DockClickPolicy.decide(targetPID: nil, frontmostPID: 100, ledgerCount: 2, busy: false) == .pass,
           "unknown target passes through")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: 100, ledgerCount: 0, busy: false) == .collapse(100),
           "frontmost app collapses its windows")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: 100, ledgerCount: 3, busy: false) == .collapse(100),
           "frontmost app prefers collapse even with a ledger")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: 200, ledgerCount: 1, busy: false) == .restore(100),
           "background app with ledger restores")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: 200, ledgerCount: 0, busy: false) == .pass,
           "background app without ledger uses system activation")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: 100, ledgerCount: 1, busy: true) == .pass,
           "busy state passes every click through")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: nil, ledgerCount: 1, busy: false) == .restore(100),
           "unknown frontmost falls back to ledger decision")
    expect(DockClickPolicy.decide(targetPID: 100, frontmostPID: nil, ledgerCount: 0, busy: false) == .pass,
           "unknown frontmost without ledger passes through")
    // 接管判据：只有会真正执行收起/恢复的点击才吞掉按下，否则 Dock 收不到抬起会弹长按菜单。
    expect(DockClickPolicy.intercepts(DockClickPolicy.decide(targetPID: 100, frontmostPID: 100, ledgerCount: 0, busy: false)),
           "collapse decision intercepts the press")
    expect(DockClickPolicy.intercepts(DockClickPolicy.decide(targetPID: 100, frontmostPID: 200, ledgerCount: 1, busy: false)),
           "restore decision intercepts the press")
    expect(!DockClickPolicy.intercepts(DockClickPolicy.decide(targetPID: 100, frontmostPID: 200, ledgerCount: 0, busy: false)),
           "system activation is never intercepted")
    expect(!DockClickPolicy.intercepts(DockClickPolicy.decide(targetPID: nil, frontmostPID: 100, ledgerCount: 2, busy: false)),
           "unknown identity is never intercepted")
    expect(!DockClickPolicy.intercepts(DockClickPolicy.decide(targetPID: 100, frontmostPID: 100, ledgerCount: 1, busy: true)),
           "busy state is never intercepted")
}

do {
    var ledger = DockLedger<FakeWindow>()
    expect(ledger.isEmpty, "dock ledger starts empty")
    let access = FakeAccess(), first = FakeWindow(), second = FakeWindow()
    access.applications[100] = [first, second]
    let (_, saved) = engine(access).minimize([target(100)], cancelled: { false })
    ledger.replace(with: saved)
    expect(ledger.entries.count == 2 && !ledger.isEmpty, "dock ledger records minimized windows")
    ledger.replace(with: Array(saved.prefix(1)))
    expect(ledger.entries.count == 1 && ledger.entries[0].element === first, "new collapse replaces old dock record")
    ledger.consumeRestore(pending: [])
    expect(ledger.isEmpty, "successful restore clears dock ledger")
    ledger.replace(with: saved)
    ledger.consumeRestore(pending: Array(saved.prefix(1)))
    expect(ledger.entries.count == 1 && ledger.entries[0].element === first, "partial restore keeps unresolved windows")
}

do {
    let applications: [(pid: pid_t, name: String?)] = [(1, "A"), (2, "B"), (3, "B"), (4, nil)]
    expect(DockIdentity.pid(title: "A", applications: applications) == 1, "unique app name resolves to pid")
    expect(DockIdentity.pid(title: "B", applications: applications) == nil, "duplicate names are unresolved")
    expect(DockIdentity.pid(title: nil, applications: applications) == nil, "missing title is unresolved")
    expect(DockIdentity.pid(title: "C", applications: applications) == nil, "not running is unresolved")
    expect(DockIdentity.pid(title: "", applications: applications) == nil, "empty title is unresolved")
}

do {
    var cache = DockLayoutCache()
    expect(cache.ttl == 1.5, "layout cache default time to live")
    expect(!cache.valid(now: 100), "empty cache is invalid")
    cache.store(DockLayout(bounds: .zero, icons: [], stampedAt: 100))
    expect(cache.valid(now: 100) && cache.valid(now: 101.5), "fresh cache is reused within ttl")
    expect(!cache.valid(now: 101.6), "cache expires after ttl")
    expect(!cache.valid(now: 99.9), "future timestamp is never treated as valid")
    cache.invalidate()
    expect(!cache.valid(now: 101) && cache.layout == nil, "invalidate discards cached layout")
}

do {
    let layout = DockLayout(bounds: .zero, icons: [], stampedAt: 100)
    let primary = StubDockLocator(), fallback = StubDockLocator(layout)
    var clock = 100.0
    let controller = DockClickController(onCollapseApp: { _ in }, onRestoreApp: { _ in },
        hasDockLedger: { _ in false }, frontmostPID: { nil }, isBusy: { false }, isEnabled: { true },
        primary: primary, fallback: fallback, now: { clock })
    expect(controller.resolvedLayout()?.stampedAt == 100, "approximate layout serves as fallback")
    expect(primary.calls == 1 && fallback.calls == 1, "AX locator is tried before estimate")
    expect(controller.resolvedLayout()?.stampedAt == 100 && primary.calls == 1, "cached layout avoids repeat reads")
    clock += 2
    _ = controller.resolvedLayout()
    expect(primary.calls == 2, "expired cache triggers a fresh lookup")
    controller.invalidateCache()
    _ = controller.resolvedLayout()
    expect(primary.calls == 3, "invalidate forces a fresh lookup")
}

do {
    let layout = DockLayout(bounds: .zero, icons: [], stampedAt: 100)
    let primary = StubDockLocator(layout), fallback = StubDockLocator()
    let controller = DockClickController(onCollapseApp: { _ in }, onRestoreApp: { _ in },
        hasDockLedger: { _ in false }, frontmostPID: { nil }, isBusy: { false }, isEnabled: { true },
        primary: primary, fallback: fallback, now: { 100 })
    expect(controller.resolvedLayout()?.stampedAt == 100 && fallback.calls == 0, "AX layout never downgrades to estimate")
}

do {
    let access = FakeAccess(), globalWindow = FakeWindow(), dockWindow = FakeWindow(), untouched = FakeWindow()
    access.applications[100] = [globalWindow]
    access.applications[101] = [dockWindow]
    access.applications[102] = [untouched]
    let (_, globalSaved) = engine(access).minimize([target(100)], cancelled: { false })
    let baseline = inspector(access).capture(saved: globalSaved, targets: [target(100)])
    let (_, dockSaved) = engine(access).minimize([target(101)], cancelled: { false })
    expect(dockSaved.count == 1 && dockWindow.minimized, "dock collapse minimizes only the target app")
    expect(!untouched.minimized && untouched.writes.isEmpty, "other running apps are untouched")
    expect(globalSaved.allSatisfy { $0.pid == 100 }, "global batch never absorbs a dock collapse")

    var ledger = DockLedger<FakeWindow>()
    ledger.replace(with: dockSaved)
    expect(ledger.entries.count == 1, "dock ledger is independent from the global batch")
    var accepted: [EngineSaved<FakeWindow>] = []
    let (count, pending, _) = engine(access).restore(ledger.entries, cancelled: { false },
                                                     onRestoreAccepted: { accepted.append($0) })
    ledger.consumeRestore(pending: pending)
    expect(count == 1 && pending.isEmpty && !dockWindow.minimized, "dock restore expands only its own ledger")
    expect(accepted.count == 1 && accepted[0].restoreRequested, "accepted dock restore carries provenance")

    let merged = baseline.mergingDockRestores(accepted, pid: 101)
    expect(merged.ownRestores.count == 1 && merged.knownPIDs.contains(101), "dock restore merged into recovery baseline")
    expect(merged.saved.count == baseline.saved.count && merged.saved[0].pid == 100,
           "dock merge never clears or changes the global batch")
    let scanTargets = [target(100), target(101)]
    let unmarked = inspector(access).inspect(baseline, targets: scanTargets)
    expect(unmarked.reset, "without provenance a dock restore looks like manual expansion")
    let afterMerge = inspector(access).inspect(merged, targets: scanTargets)
    expect(!afterMerge.reset, "merged provenance prevents global poll from mistaking dock restore")
    expect(afterMerge.saved.count == 1 && afterMerge.saved[0].pid == 100, "global batch survives dock restore polling")
    expect(afterMerge.baseline.ownRestores.isEmpty, "restore provenance is consumed after visible readback")
    expect(!inspector(access).inspect(afterMerge.baseline, targets: scanTargets).reset,
           "next poll keeps the restored window as a neutral baseline")
    globalWindow.minimized = false
    expect(inspector(access).inspect(afterMerge.baseline, targets: scanTargets).reset,
           "genuine manual expansion still invalidates the global batch")
}

do {
    let suiteName = "local.jingzhuo.tests.dockclick.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        fputs("FAIL: cannot create isolated preference suite\n", stderr); exit(1)
    }
    defaults.removePersistentDomain(forName: suiteName)
    expect(DockClickPreference.key == "dockClickEnabled.v1", "dock click preference key")
    expect(DockClickPreference.load(from: defaults), "missing preference defaults to enabled")
    expect(defaults.object(forKey: DockClickPreference.key) == nil, "default read does not write anything")
    DockClickPreference.save(false, to: defaults)
    expect(!DockClickPreference.load(from: defaults), "disabled preference persists")
    DockClickPreference.save(true, to: defaults)
    expect(DockClickPreference.load(from: defaults), "enabled preference persists")
    expect(!defaults.dictionaryRepresentation().keys.contains("showAppDock.v1"), "legacy dock icon key is never written")
    defaults.removePersistentDomain(forName: suiteName)
}

// 回归：恢复失败项在再次收起时不得被 replace 全量覆盖丢失。
do {
    let access = FakeAccess(), failed = FakeWindow(), fresh = FakeWindow()
    failed.minimized = true
    failed.applyWrite = false
    failed.writeError = .cannotComplete
    access.applications[100] = [failed, fresh]

    let (_, firstSaved) = engine(access).minimize([target(100)], cancelled: { false })
    var ledger = DockLedger<FakeWindow>()
    ledger.mergeCollapse(with: firstSaved, same: access.same)
    expect(ledger.entries.count == 1 && ledger.entries[0].element === fresh, "first collapse records only visible window")

    let failedSnapshot = EngineSaved(pid: 100, application: "测试应用 100", element: failed, confirmedMinimized: true)
    let (_, pending, _) = engine(access).restore(ledger.entries + [failedSnapshot], cancelled: { false })
    ledger.consumeRestore(pending: pending)
    expect(pending.count == 1 && pending[0].element === failed, "failed restore stays minimized and pending")
    expect(ledger.entries.count == 1 && ledger.entries[0].element === failed, "partial restore keeps the failed window in dock ledger")

    fresh.minimized = false
    let (_, secondSaved) = engine(access).minimize([target(100)], cancelled: { false })
    expect(secondSaved.count == 1 && secondSaved[0].element === fresh, "already minimized failure is not saved again")
    ledger.mergeCollapse(with: secondSaved, same: access.same)
    expect(ledger.entries.count == 2, "second collapse merges instead of replacing the ledger")
    expect(ledger.entries.filter { $0.element === failed }.count == 1, "failed restore item is retained exactly once")
    expect(ledger.entries.filter { $0.element === fresh }.count == 1, "newly collapsed item is recorded exactly once")

    // 同一窗口再次出现在 saved 中时覆盖旧快照，不堆积重复条目。
    ledger.mergeCollapse(with: secondSaved, same: access.same)
    expect(ledger.entries.count == 2, "repeated merge of the same window does not pile up entries")

    failed.applyWrite = true; failed.writeError = .success
    let (restored, cleared, _) = engine(access).restore(ledger.entries, cancelled: { false })
    ledger.consumeRestore(pending: cleared)
    expect(restored == 2 && cleared.isEmpty && ledger.isEmpty, "successful restore empties the merged ledger")

    let (_, thirdSaved) = engine(access).minimize([target(100)], cancelled: { false })
    ledger.mergeCollapse(with: thirdSaved, same: access.same)
    expect(thirdSaved.count == 2 && ledger.entries.count == 2, "fresh batch after full restore has exactly two unique items")
}

// 回归：估算布局只给几何、不给身份，任何情况下都放行。
do {
    let slot = CGRect(x: 0, y: 0, width: 60, height: 60)
    let estimated = DockLayout(bounds: slot, icons: [DockIcon(frame: slot, title: nil, subrole: nil)],
                               stampedAt: 0, estimated: true)
    let hit = DockGeometry.hitIcon(at: CGPoint(x: 30, y: 30), in: estimated)
    expect(hit != nil && hit?.title == nil, "estimated slot hit carries no identity")
    let guessedPID = hit.flatMap { DockIdentity.pid(title: $0.title, applications: [(100, "测试应用")]) }
    expect(guessedPID == nil, "estimated slot never resolves a pid")
    expect(DockClickPolicy.decide(targetPID: guessedPID, frontmostPID: 100, ledgerCount: 1, busy: false) == .pass,
           "estimated layout click always passes through")
}

// 小工具核心逻辑：UUID、时间戳、随机字符串、JSON。
do {
    // UUID：数量与格式。
    let hyphenated = ToolsCore.uuids(count: 5, hyphenated: true)
    expect(hyphenated?.components(separatedBy: "\n").count == 5, "uuid count matches requested amount")
    expect((hyphenated?.components(separatedBy: "\n").allSatisfy { $0.count == 36 && $0.filter { $0 == "-" }.count == 4 }) == true,
           "hyphenated uuid line is 36 chars with 4 dashes")
    let plain = ToolsCore.uuids(count: 3, hyphenated: false)
    expect((plain?.components(separatedBy: "\n").allSatisfy { $0.count == 32 && !$0.contains("-") }) == true,
           "plain uuid line is 32 chars without dashes")
    expect(ToolsCore.uuids(count: 0, hyphenated: true) == nil, "uuid count 0 is rejected")
    expect(ToolsCore.uuids(count: -3, hyphenated: true) == nil, "negative uuid count is rejected")
    expect(ToolsCore.uuids(count: 1001, hyphenated: true) == nil, "oversized uuid count is rejected")

    // 时间戳：秒与毫秒一致，格式行齐全。
    let reference = Date(timeIntervalSince1970: 1765000000)
    let text = ToolsCore.timestampText(at: reference)
    expect(text.contains("Unix 秒级：1765000000"), "timestamp seconds match reference date")
    expect(text.contains("Unix 毫秒级：1765000000000"), "timestamp milliseconds match reference date")
    expect(text.contains("本地时间："), "timestamp text contains local time label")

    // 随机字符串：长度、字符集、唯一性、参数校验。
    let digits = ToolsCore.randomStrings(length: 20, count: 50, charset: .digits)
    expect(digits?.components(separatedBy: "\n").count == 50, "random string count matches request")
    expect((digits?.components(separatedBy: "\n").allSatisfy { $0.count == 20 && $0.allSatisfy { $0.isNumber } }) == true,
           "digit-only strings stay within charset")
    let symbols = ToolsCore.randomStrings(length: 64, count: 10, charset: .lettersDigitsSymbols)
    expect(symbols?.components(separatedBy: "\n").contains { $0.contains(where: { "!\"#$%&'()*+,-./:;<=>?@[]^_`{|}~".contains($0) }) } ?? false,
           "symbol charset can produce symbol characters")
    let unique = Set(ToolsCore.randomStrings(length: 32, count: 200, charset: .lettersDigits)?.components(separatedBy: "\n") ?? [])
    expect(unique.count == 200, "long random strings are practically unique")
    expect(ToolsCore.RandomCharset.digits.characters.allSatisfy { $0.isNumber }, "digits charset has only digits")
    expect(ToolsCore.RandomCharset.letters.characters.allSatisfy { $0.isLetter }, "letters charset has only letters")
    expect(ToolsCore.randomStrings(length: 0, count: 1, charset: .digits) == nil, "zero length is rejected")
    expect(ToolsCore.randomStrings(length: 8, count: 0, charset: .digits) == nil, "zero count is rejected")
    expect(ToolsCore.randomStrings(length: 2000, count: 1, charset: .digits) == nil, "oversized length is rejected")

    // JSON：格式化、压缩、中文保持、错误输入、顶层片段。
    if case .formatted(let pretty) = ToolsCore.processJSON(#"{"name":"净桌","items":[1,2,3]}"#, pretty: true) {
        expect(pretty.contains("\n  ") && pretty.contains("\"name\": \"净桌\""), "pretty json keeps 2-space indent and Chinese text")
    } else { expect(false, "valid json pretty formatting succeeds") }
    if case .compacted(let compact) = ToolsCore.processJSON(#"{"name": "净桌", "items": [1, 2, 3]}"#, pretty: false) {
        expect(compact == #"{"name":"净桌","items":[1,2,3]}"#, "compacted json removes spaces exactly")
    } else { expect(false, "valid json compaction succeeds") }
    if case .invalid(let message) = ToolsCore.processJSON("{not json}", pretty: true) {
        expect(!message.isEmpty, "invalid json reports an error message")
    } else { expect(false, "invalid json is rejected") }
    if case .invalid(let message) = ToolsCore.processJSON("   ", pretty: true) {
        expect(!message.isEmpty, "empty json input is rejected")
    } else { expect(false, "empty json input is rejected") }
    if case .formatted(let fragment) = ToolsCore.processJSON("42", pretty: true) {
        expect(fragment == "42", "top-level number fragment round-trips")
    } else { expect(false, "top-level number fragment succeeds") }
    if case .formatted(let fragment) = ToolsCore.processJSON(#""净桌""#, pretty: true) {
        expect(fragment == #""净桌""#, "top-level string fragment round-trips with Chinese")
    } else { expect(false, "top-level string fragment succeeds") }
    if case .compacted(let fragment) = ToolsCore.processJSON("true", pretty: false) {
        expect(fragment == "true", "top-level boolean fragment round-trips")
    } else { expect(false, "top-level boolean fragment succeeds") }
}

// 打开落地页策略：单击程序坞图标 / 从程序坞、Finder 启动都落在「小工具」页；
// 登录项与 --background 不弹窗，保持隐藏。两条入口（启动与 reopen）共用同一策略。
do {
    expect(OpenReason.resolve(backgroundFlag: false, launchedAsLoginItem: false) == .userOpen,
           "plain launch counts as a user open")
    expect(OpenReason.resolve(backgroundFlag: true, launchedAsLoginItem: false) == .background,
           "background flag wins over user open")
    expect(OpenReason.resolve(backgroundFlag: true, launchedAsLoginItem: true) == .background,
           "background flag wins over login item")
    expect(OpenReason.resolve(backgroundFlag: false, launchedAsLoginItem: true) == .loginItem,
           "login item launch is recognised")

    expect(OpenPolicy.landing(reason: .userOpen) == .tools,
           "user open lands on the toolbox page")
    expect(OpenPolicy.landing(reason: .loginItem) == .hidden,
           "login item launch stays hidden")
    expect(OpenPolicy.landing(reason: .background) == .hidden,
           "background launch stays hidden")
    // 设置页只从菜单项与 ⌘, 进入，任何自动打开都不落在它上面。
    expect(OpenPolicy.landing(reason: .userOpen) != .desk,
           "no automatic path lands on the settings page")

    expect(OpenPolicy.reopenLanding(windowShowing: false) == .tools,
           "dock icon click without a showing window opens the toolbox")
    expect(OpenPolicy.reopenLanding(windowShowing: true) == .keepCurrent,
           "dock icon click with a showing window keeps the current tab")

    // 最小化的窗口系统仍报 hasVisibleWindows=true，但用户看到的是收进程序坞的窗口，
    // 所以判定必须用窗口自身的 visible 与 miniaturized，而不是那个 flag。
    expect(!WindowPresence.isShowing(visible: true, miniaturized: true),
           "minimized window does not count as showing")
    expect(WindowPresence.isShowing(visible: true, miniaturized: false),
           "on-screen window counts as showing")
    expect(!WindowPresence.isShowing(visible: false, miniaturized: false),
           "closed window does not count as showing")
    expect(!WindowPresence.isShowing(visible: false, miniaturized: true),
           "hidden and minimized window does not count as showing")
    expect(OpenPolicy.reopenLanding(windowShowing: WindowPresence.isShowing(visible: true, miniaturized: true)) == .tools,
           "dock icon click on a minimized window opens the toolbox")
}

print("PASS: \(checks) assertions; partial-batch recovery, uncertainty isolation, state reset, dock click policy, open landing policy, toolbox core and preserved features.")
