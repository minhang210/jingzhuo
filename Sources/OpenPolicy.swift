// 打开窗口时的落地页策略（无 UI 依赖，供启动流程与测试共用）。
//
// 净桌有两种被系统「叫起来」的时机：
// 1. 启动：用户双击程序坞图标 / Finder 打开，或登录时自动启动、带 --background 启动。
// 2. reopen：应用已在运行，用户单击程序坞图标。
//
// 用户主动打开时要的是干活，日常最常用的是小工具页，所以落在「小工具」；
// 登录项与 --background 没有用户在场，不应弹窗抢焦点。

enum OpenReason: Equatable {
    // 用户主动打开：从程序坞 / Finder 启动。
    case userOpen
    // 登录项自动启动。
    case loginItem
    // 显式要求后台启动。
    case background

    // 从启动参数推出打开原因。--background 优先，其次登录项，其余都算用户主动打开。
    static func resolve(backgroundFlag: Bool, launchedAsLoginItem: Bool) -> OpenReason {
        if backgroundFlag { return .background }
        if launchedAsLoginItem { return .loginItem }
        return .userOpen
    }
}

// 启动落地页：显示哪一页，或者干脆不显示。
enum OpenLanding: Equatable {
    case desk
    case tools
    case hidden
}

// 单击程序坞图标时的落地页。
enum ReopenLanding: Equatable {
    case tools
    // 窗口本来就摆在屏幕上，只回到前台，页签保持不变。
    case keepCurrent
}

// 窗口是否真的摆在屏幕上、正被使用。
// 注意不能直接用 applicationShouldHandleReopen 的 hasVisibleWindows：
// 窗口被最小化时系统仍报 true，但用户看到的窗口已经收进程序坞，
// 此时单击图标属于「重新打开」，应当给默认页。
enum WindowPresence {
    static func isShowing(visible: Bool, miniaturized: Bool) -> Bool {
        visible && !miniaturized
    }
}

enum OpenPolicy {
    static func landing(reason: OpenReason) -> OpenLanding {
        switch reason {
        case .userOpen: return .tools
        case .loginItem, .background: return .hidden
        }
    }

    // 窗口已关闭、被最小化或应用被隐藏时，单击程序坞图标才是真正的「打开」，给默认页；
    // 窗口本来就摆在屏幕上时，单击只是把应用切到前台，保留正在看的那一页。
    static func reopenLanding(windowShowing: Bool) -> ReopenLanding {
        windowShowing ? .keepCurrent : .tools
    }
}
