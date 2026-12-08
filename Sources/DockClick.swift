import AppKit
import ApplicationServices

// 偏好读写：缺省开启；仅用户手动切换时落盘，不写任何历史键。
enum DockClickPreference {
    static let key = "dockClickEnabled.v1"
    static func load(from defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: key) as? Bool) ?? true
    }
    static func save(_ value: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: key)
    }
}

// 程序坞图标偏好：缺省开启，净桌在程序坞有自己的图标，可用 ⌘Tab 切换；
// 用户可关掉它，退回只留菜单栏的形态。
// 键名与 0.6.x 的 showAppDock.v1 刻意区分：旧键已被移除，不复用其语义与存量值。
enum AppDockPreference {
    static let key = "appDockVisible.v1"
    static func load(from defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: key) as? Bool) ?? true
    }
    static func save(_ value: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: key)
    }
}

// 一次物理单击的会话状态。时间来自 CGEvent.timestamp（单调时钟，纳秒换算为秒）。
struct DockClickSession {
    struct Press {
        let location: CGPoint
        let time: TimeInterval
        let icon: DockIcon
        let pid: pid_t?
    }

    private(set) var current: Press?

    mutating func beginPress(location: CGPoint, time: TimeInterval, icon: DockIcon, pid: pid_t?) {
        current = Press(location: location, time: time, icon: icon, pid: pid)
    }

    mutating func noteMovement(location: CGPoint) {
        guard let press = current else { return }
        if displacement(location, from: press.location) >= DockClickPolicy.dragThreshold { current = nil }
    }

    // 同一图标、位移 < 5px、时长 < 0.6s 才认定为单击；其余情况一律放行。
    mutating func endPress(location: CGPoint, time: TimeInterval, releasedIcon: DockIcon?) -> Press? {
        defer { current = nil }
        guard let press = current, let releasedIcon, releasedIcon == press.icon else { return nil }
        // 1ns 容差抵消 Double 秒换算误差，保证恰好 600ms 的按住不放必定放行。
        let duration = time - press.time
        guard displacement(location, from: press.location) < DockClickPolicy.dragThreshold,
              duration >= 0, duration < DockClickPolicy.maxPressDuration - 1e-9 else { return nil }
        return press
    }

    private func displacement(_ point: CGPoint, from origin: CGPoint) -> CGFloat {
        hypot(point.x - origin.x, point.y - origin.y)
    }
}

enum DockClickAction: Equatable {
    case collapse(pid_t), restore(pid_t), pass
}

enum DockClickPolicy {
    static let dragThreshold: CGFloat = 5
    static let maxPressDuration: TimeInterval = 0.6

    static func decide(targetPID: pid_t?, frontmostPID: pid_t?, ledgerCount: Int, busy: Bool) -> DockClickAction {
        guard !busy, let targetPID else { return .pass }
        if targetPID == frontmostPID { return .collapse(targetPID) }
        return ledgerCount > 0 ? .restore(targetPID) : .pass
    }
}

final class DockClickController {
    private let onCollapseApp: (pid_t) -> Void
    private let onRestoreApp: (pid_t) -> Void
    private let hasDockLedger: (pid_t) -> Bool
    private let frontmostPID: () -> pid_t?
    private let isBusy: () -> Bool
    private let isEnabled: () -> Bool

    private let primary: DockIconLocator
    private let fallback: DockIconLocator
    private var cache = DockLayoutCache()
    private var session = DockClickSession()
    private var now: () -> TimeInterval

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var reenableTimes: [TimeInterval] = []
    private static let reenableWindow: TimeInterval = 60
    private static let reenableLimit = 5

    init(onCollapseApp: @escaping (pid_t) -> Void,
         onRestoreApp: @escaping (pid_t) -> Void,
         hasDockLedger: @escaping (pid_t) -> Bool,
         frontmostPID: @escaping () -> pid_t?,
         isBusy: @escaping () -> Bool,
         isEnabled: @escaping () -> Bool,
         primary: DockIconLocator = AXDockIconLocator(),
         fallback: DockIconLocator = ApproximateDockIconLocator(),
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.onCollapseApp = onCollapseApp
        self.onRestoreApp = onRestoreApp
        self.hasDockLedger = hasDockLedger
        self.frontmostPID = frontmostPID
        self.isBusy = isBusy
        self.isEnabled = isEnabled
        self.primary = primary
        self.fallback = fallback
        self.now = now
    }

    // 每次 start 现场检查辅助功能权限，不缓存旧的授权结果。
    func start() {
        precondition(Thread.isMainThread)
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
                 | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
                 | (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<DockClickController>.fromOpaque(context).takeUnretainedValue()
                return owner.receive(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port); return
        }
        tap = port; source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
        session = DockClickSession()
        reenableTimes.removeAll()
        cache.invalidate()
    }

    func invalidateCache() { cache.invalidate() }

    // 供纯逻辑测试验证定位器降级与缓存行为；运行路径只通过事件回调调用。
    func resolvedLayout() -> DockLayout? { currentLayout() }

    private func receive(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenableTap()
            return Unmanaged.passUnretained(event)
        }
        // 按住 Control 的左键等同于右键，交给系统处理。
        if event.flags.contains(.maskControl) {
            session = DockClickSession()
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .leftMouseDown:
            recordPress(event)
        case .leftMouseDragged:
            // 拖拽重排一律放行，同时使进行中的单击会话失效。
            session.noteMovement(location: event.location)
        case .leftMouseUp:
            if commitPress(event) { return nil } // 吞掉本次 mouseUp
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    private func recordPress(_ event: CGEvent) {
        guard isEnabled() else { session = DockClickSession(); return }
        let point = event.location
        guard let layout = currentLayout(), let icon = DockGeometry.hitIcon(at: point, in: layout) else {
            session = DockClickSession()
            return
        }
        guard icon.subrole == "AXApplicationDockItem", icon.title != nil else {
            session = DockClickSession()
            return
        }
        let pid = DockIdentity.pid(title: icon.title, applications: DockIdentity.applications())
        session.beginPress(location: point, time: Self.seconds(of: event), icon: icon, pid: pid)
    }

    private func commitPress(_ event: CGEvent) -> Bool {
        guard isEnabled() else { session = DockClickSession(); return false }
        let point = event.location
        let releasedIcon = currentLayout().flatMap { DockGeometry.hitIcon(at: point, in: $0) }
        guard let press = session.endPress(location: point, time: Self.seconds(of: event), releasedIcon: releasedIcon),
              let pid = press.pid, press.icon.subrole == "AXApplicationDockItem" else { return false }
        switch DockClickPolicy.decide(targetPID: pid, frontmostPID: frontmostPID(),
                                      ledgerCount: hasDockLedger(pid) ? 1 : 0, busy: isBusy()) {
        case .collapse(let target):
            onCollapseApp(target); return true
        case .restore(let target):
            onRestoreApp(target); return true
        case .pass:
            return false
        }
    }

    private func currentLayout() -> DockLayout? {
        let moment = now()
        if cache.valid(now: moment), let cached = cache.layout { return cached }
        let located = primary.locate() ?? fallback.locate()
        if let located { cache.store(located) } else { cache.invalidate() }
        return located
    }

    private func reenableTap() {
        guard let tap else { stop(); return }
        let moment = now()
        reenableTimes.removeAll { moment - $0 > Self.reenableWindow }
        // 60 秒内超过 5 次系统停用即放弃接管，之后所有事件放行。
        if reenableTimes.count >= Self.reenableLimit { stop(); return }
        reenableTimes.append(moment)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private static func seconds(of event: CGEvent) -> TimeInterval {
        TimeInterval(event.timestamp) / 1_000_000_000
    }
}
