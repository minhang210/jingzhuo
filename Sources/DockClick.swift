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
        // 按下时定下的动作；抬起阶段直接执行它，不再重新判断。
        let action: DockClickAction

        init(location: CGPoint, time: TimeInterval, icon: DockIcon, pid: pid_t?, action: DockClickAction) {
            self.location = location
            self.time = time
            self.icon = icon
            self.pid = pid
            self.action = action
        }
    }

    private(set) var current: Press?

    mutating func beginPress(_ press: Press) {
        current = press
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

    // 是否需要吞掉这次按下。只有确定要收起或恢复时才接管整次点击；
    // 放行的点击必须把按下也交还 Dock，否则它收不到抬起，会当成按住不放而弹出长按菜单。
    static func intercepts(_ action: DockClickAction) -> Bool {
        switch action {
        case .collapse, .restore: return true
        case .pass: return false
        }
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
    private var holdReplay: DispatchWorkItem?
    private static let reenableWindow: TimeInterval = 60
    private static let reenableLimit = 5
    // 回放事件的自定义标记，用于在事件回调里识别并放行自己补发的那次按下。
    private static let replayMarker: Int64 = 0x4A5A_4443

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
        resetSession()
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
        // 自己回放出去的按下事件带标记，直接交还系统，避免被再次接管形成循环。
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker {
            return Unmanaged.passUnretained(event)
        }
        // 按住 Control 的左键等同于右键，交给系统处理。
        if event.flags.contains(.maskControl) {
            resetSession()
            return Unmanaged.passUnretained(event)
        }
        switch type {
        case .leftMouseDown:
            // 只有确定会执行收起/恢复时才吞掉按下。若只吞抬起而放行按下，
            // Dock 会认为按键一直没松开，随后弹出本该只属于长按/右键的菜单。
            if let press = beginIntercept(event) {
                session.beginPress(press)
                scheduleHoldReplay()
                return nil
            }
            resetSession()
        case .leftMouseDragged:
            guard let press = session.current else { break }
            // 拖拽重排一律放行，同时使进行中的单击会话失效。
            session.noteMovement(location: event.location)
            if session.current == nil {
                // 已判定为拖拽：把这次按下补回系统，后续拖拽与抬起按原生行为处理。
                cancelHoldReplay()
                replayPress(at: press.location)
            }
        case .leftMouseUp:
            cancelHoldReplay()
            // 用按下时定下的动作，避免抬起瞬间状态变化导致「已吞掉却什么都不做」。
            if let press = takeClick(event) {
                perform(press)
                return nil // 整次点击已被接管，抬起同样不交给 Dock
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    // 按下时判断是否接管：禁用、非应用图标、身份不明、策略放行都交还系统。
    // 命中即固定动作，抬起阶段不再重新决策。
    private func beginIntercept(_ event: CGEvent) -> DockClickSession.Press? {
        guard isEnabled() else { return nil }
        let point = event.location
        guard let layout = currentLayout(), let icon = DockGeometry.hitIcon(at: point, in: layout),
              icon.subrole == "AXApplicationDockItem", icon.title != nil else { return nil }
        guard let pid = DockIdentity.pid(title: icon.title, applications: DockIdentity.applications()) else { return nil }
        let action = DockClickPolicy.decide(targetPID: pid, frontmostPID: frontmostPID(),
                                            ledgerCount: hasDockLedger(pid) ? 1 : 0,
                                            busy: isBusy())
        guard DockClickPolicy.intercepts(action) else { return nil }
        return DockClickSession.Press(location: point, time: Self.seconds(of: event), icon: icon, pid: pid, action: action)
    }

    private func takeClick(_ event: CGEvent) -> DockClickSession.Press? {
        guard isEnabled() else { resetSession(); return nil }
        let point = event.location
        let releasedIcon = currentLayout().flatMap { DockGeometry.hitIcon(at: point, in: $0) }
        guard let press = session.endPress(location: point, time: Self.seconds(of: event), releasedIcon: releasedIcon),
              press.icon.subrole == "AXApplicationDockItem" else { return nil }
        return press
    }

    private func perform(_ press: DockClickSession.Press) {
        switch press.action {
        case .collapse(let target): onCollapseApp(target)
        case .restore(let target): onRestoreApp(target)
        case .pass: break
        }
    }

    // 按住超过单击时限说明用户要的是长按菜单，把这次按下补回给 Dock，
    // 让它按原生节奏弹出菜单，而不是被我们吞掉后彻底没有反应。
    private func scheduleHoldReplay() {
        cancelHoldReplay()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let press = self.session.current else { return }
            self.session = DockClickSession()
            self.replayPress(at: press.location)
        }
        holdReplay = item
        DispatchQueue.main.asyncAfter(deadline: .now() + DockClickPolicy.maxPressDuration, execute: item)
    }

    private func cancelHoldReplay() {
        holdReplay?.cancel()
        holdReplay = nil
    }

    private func resetSession() {
        cancelHoldReplay()
        session = DockClickSession()
    }

    // 向系统补发一次带标记的按下，使 Dock 拿到完整的按下→拖拽/抬起序列。
    private func replayPress(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left) else { return }
        down.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.post(tap: .cghidEventTap)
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
