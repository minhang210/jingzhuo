import AppKit
import ApplicationServices

// 定位器的防御上限，集中放置便于审计与调参。
private enum DockLimits {
    static let visitedCap = 300
    static let estimatedSlotCap = 80
    static let minimizedWindowMinWidth: CGFloat = 60
    static let minimizedWindowMinHeight: CGFloat = 40
}

// 程序坞图标的几何快照。frame 使用全局 top-left 坐标系，与 CGEvent.location 同系。
struct DockIcon: Equatable {
    let frame: CGRect
    // 仅当名称唯一匹配运行中 regular 应用时写入 localizedName；身份不明的图标为 nil。
    let title: String?
    // AX 图标保留真实 subrole；估算布局只提供几何，不携带任何身份标识（一律放行）。
    let subrole: String?
}

// 一次程序坞布局快照。estimated 仅用于置信带判定，默认 false 保持 AX 布局语义。
struct DockLayout {
    let bounds: CGRect
    let icons: [DockIcon]
    let stampedAt: TimeInterval
    var estimated = false
}

// 布局来源。实现体自带超时预算，无法可靠定位时返回 nil，由调用方降级。
protocol DockIconLocator {
    func locate() -> DockLayout?
}

// 短 TTL 缓存：避免每个鼠标事件都重复读取 Dock 的辅助功能树。
struct DockLayoutCache {
    var ttl: TimeInterval = 1.5
    private(set) var layout: DockLayout?

    func valid(now: TimeInterval) -> Bool {
        guard let layout else { return false }
        let age = now - layout.stampedAt
        return age >= 0 && age <= ttl
    }

    mutating func store(_ value: DockLayout) { layout = value }
    mutating func invalidate() { layout = nil }
}

enum DockGeometry {
    static let hitMargin: CGFloat = 2
    // 估算布局只认槽位中央 60%（每边内缩 20%）的置信带。
    static let confidenceFraction: CGFloat = 0.6

    // 命中判定：frame 外扩 hitMargin 后包含点；估算布局额外要求落在置信带内。
    static func hitIcon(at point: CGPoint, in layout: DockLayout) -> DockIcon? {
        for icon in layout.icons {
            let expanded = icon.frame.insetBy(dx: -hitMargin, dy: -hitMargin)
            guard expanded.contains(point) else { continue }
            if layout.estimated && !inConfidenceBand(point, slot: icon.frame) { return nil }
            return icon
        }
        return nil
    }

    static func inConfidenceBand(_ point: CGPoint, slot: CGRect) -> Bool {
        let insetX = slot.width * (1 - confidenceFraction) / 2
        let insetY = slot.height * (1 - confidenceFraction) / 2
        return slot.insetBy(dx: insetX, dy: insetY).contains(point)
    }

    // 按包围盒长宽自动识别水平/垂直程序坞后等分槽位。
    static func evenSplit(bounds: CGRect, count: Int) -> [CGRect] {
        guard count > 0, bounds.width > 0, bounds.height > 0 else { return [] }
        if bounds.width >= bounds.height {
            let width = bounds.width / CGFloat(count)
            return (0..<count).map {
                CGRect(x: bounds.minX + CGFloat($0) * width, y: bounds.minY, width: width, height: bounds.height)
            }
        }
        let height = bounds.height / CGFloat(count)
        return (0..<count).map {
            CGRect(x: bounds.minX, y: bounds.minY + CGFloat($0) * height, width: bounds.width, height: height)
        }
    }
}

enum DockIdentity {
    // 排除自身：开启程序坞图标后净桌自身也是 .regular，若不过滤，
    // 单击自己的程序坞图标会被当成「收起该应用」，把净桌自己的设置窗口收掉。
    // 过滤后自身图标解析不出 pid，走 .pass，交还系统默认的激活行为。
    static func runningRegularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != getpid() }
    }

    static func applications() -> [(pid: pid_t, name: String?)] {
        runningRegularApps().map { ($0.processIdentifier, $0.localizedName) }
    }

    // 名称必须唯一匹配运行中 regular 应用；重名、未运行、无标题均视为身份不明。
    static func pid(title: String?, applications: [(pid: pid_t, name: String?)]) -> pid_t? {
        guard let title, !title.isEmpty else { return nil }
        let matches = applications.filter { $0.name == title }
        guard matches.count == 1 else { return nil }
        return matches[0].pid
    }

    static func dockPID() -> pid_t? {
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == "com.apple.dock" && !$0.isTerminated }?.processIdentifier
    }
}

// 主定位器：读取 Dock 进程 AX 树。AXManualAccessibility 失效时限频重设（≥1s 一次）。
final class AXDockIconLocator: DockIconLocator {
    var messagingTimeout: Float = 0.1
    var totalBudget: TimeInterval = 0.15
    var maxDepth = 4
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var lastManualAccessibilityAt: TimeInterval = -1
    private static let manualAccessibilityInterval: TimeInterval = 1

    func locate() -> DockLayout? {
        guard let dockPID = DockIdentity.dockPID() else { return nil }
        let started = now()
        let deadline = started + totalBudget
        let root = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(root, messagingTimeout)
        if started - lastManualAccessibilityAt >= Self.manualAccessibilityInterval {
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            lastManualAccessibilityAt = started
        }

        var icons: [DockIcon] = []
        var visited = 0
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while let (element, depth) = stack.popLast() {
            guard now() < deadline, visited < DockLimits.visitedCap else { break }
            visited += 1
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            let role = Self.string(element, kAXRoleAttribute)
            let subrole = Self.string(element, kAXSubroleAttribute)
            let isDockItem = [role, subrole].compactMap { $0 }.contains { $0.contains("DockItem") }
            if isDockItem, let itemSubrole = subrole, let frame = Self.frame(element) {
                let title = Self.string(element, kAXTitleAttribute)
                let matched = DockIdentity.pid(title: title, applications: DockIdentity.applications())
                icons.append(DockIcon(frame: frame, title: matched == nil ? nil : title, subrole: itemSubrole))
                continue
            }
            guard depth < maxDepth else { continue }
            if let children = Self.elements(element, kAXChildrenAttribute) {
                for child in children.reversed() { stack.append((child, depth + 1)) }
            }
        }
        guard !icons.isEmpty else { return nil }
        let bounds = icons.dropFirst().reduce(icons[0].frame) { $0.union($1.frame) }
        return DockLayout(bounds: bounds, icons: icons, stampedAt: now())
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? [AXUIElement]
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = axValue(element, kAXPositionAttribute), AXValueGetValue(position, .cgPoint, &origin),
              let dimension = axValue(element, kAXSizeAttribute), AXValueGetValue(dimension, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

// 兜底定位器：Dock layer 20 主窗口包围盒 + 等分槽位，只提供几何，不提供身份。
// AX 路径失败时保守失效：所有槽位 title/subrole 均为 nil，点击一律放行，
// 绝不根据用户自定义顺序猜测 PID 而误操作错误应用。
struct ApproximateDockIconLocator: DockIconLocator {
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func locate() -> DockLayout? {
        guard let dockPID = DockIdentity.dockPID(),
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        var dockBounds: CGRect?
        var onScreenIDs: Set<Int> = []
        for row in rows {
            if let id = (row[kCGWindowNumber as String] as? NSNumber)?.intValue { onScreenIDs.insert(id) }
            guard let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == dockPID,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 20,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            dockBounds = dockBounds.map { $0.union(frame) } ?? frame
        }
        guard let bounds = dockBounds else { return nil }

        let apps = DockIdentity.runningRegularApps()
        let minimizedCount = Self.estimateMinimizedWindows(apps: apps, onScreenIDs: onScreenIDs)
        // 末位固定给废纸篓；上限防止异常窗口数量把槽位切得过细。
        let total = min(apps.count + minimizedCount + 1, DockLimits.estimatedSlotCap)
        let frames = DockGeometry.evenSplit(bounds: bounds, count: total)
        guard frames.count == total else { return nil }

        // 估算槽位不做 launchDate/名称 → PID 映射：任何顺序差异都无法被几何验证，
        // 保守策略是放弃身份，使 mouseUp 因 targetPID 为 nil 直接放行。
        let icons = frames.map { DockIcon(frame: $0, title: nil, subrole: nil) }
        return DockLayout(bounds: bounds, icons: icons, stampedAt: now(), estimated: true)
    }

    private static func estimateMinimizedWindows(apps: [NSRunningApplication], onScreenIDs: Set<Int>) -> Int {
        guard let rows = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return 0 }
        let pids = Set(apps.map(\.processIdentifier))
        var count = 0
        for row in rows {
            guard let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(owner),
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (row[kCGWindowNumber as String] as? NSNumber)?.intValue, !onScreenIDs.contains(id),
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width > DockLimits.minimizedWindowMinWidth,
                  frame.height > DockLimits.minimizedWindowMinHeight,
                  ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.01 else { continue }
            count += 1
        }
        return count
    }
}
