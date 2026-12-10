import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var model: AppModel!
    var window: NSWindow!
    var statusItem: NSStatusItem!
    var minimizeItem: NSMenuItem!
    var restoreItem: NSMenuItem!
    var barsItem: NSMenuItem!
    var router = TabRouter()
    private var tabCancellable: AnyCancellable?
    private var foldCancellables: [AnyCancellable] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A stable bundle identity prevents multiple copies registering conflicting hotkeys.
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.jingzhuo.CleanDesk")
            .filter { $0.processIdentifier != getpid() }
        if let other = duplicates.first {
            other.activate(options: [.activateIgnoringOtherApps]); NSApp.terminate(nil); return
        }
        model = AppModel()
        if let path = Bundle.main.url(forResource: "AppIcon-v3", withExtension: "icns"),
           let icon = NSImage(contentsOf: path) { NSApp.applicationIconImage = icon }
        let menu = NSMenu()
        let root = NSMenuItem(); root.submenu = NSMenu(title: "净桌"); menu.addItem(root)
        root.submenu?.addItem(withTitle: "关于净桌", action: #selector(about), keyEquivalent: "")
        root.submenu?.addItem(NSMenuItem.separator())
        root.submenu?.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        root.submenu?.addItem(withTitle: "恢复默认快捷键", action: #selector(resetShortcut), keyEquivalent: "")
        root.submenu?.addItem(withTitle: "隐藏/展开菜单栏和程序坞", action: #selector(toggleBars), keyEquivalent: "")
        root.submenu?.addItem(withTitle: "小工具…", action: #selector(showTools), keyEquivalent: "")
        root.submenu?.addItem(NSMenuItem.separator())
        root.submenu?.addItem(withTitle: "隐藏净桌", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        root.submenu?.addItem(withTitle: "退出净桌", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        // 标准「编辑」菜单：⌘C/⌘V/⌘A/⌘X/⌘Z 这些快捷键并不是系统自动提供的，
        // 而是靠菜单项把 copy:/paste:/selectAll:/cut:/undo:/redo: 这些 responder chain
        // action 派发出去。缺少该菜单时文本框虽然能选中文字，但按 ⌘C 没有任何目标可派发，
        // 表现为「能选中却复制不了」。
        let editMenu = NSMenu(title: "编辑")
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: ""); editItem.submenu = editMenu; menu.addItem(editItem)
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "窗口")
        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: ""); windowItem.submenu = windowMenu; menu.addItem(windowItem)
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.mainMenu = menu; NSApp.windowsMenu = windowMenu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        // 标题跟默认页（小工具）保持一致，避免首帧出现「净桌」标题配小工具内容。
        window.title = router.tab == .tools ? "小工具" : "净桌"; window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 460, height: 560))
        window.contentMinSize = NSSize(width: 460, height: 470)
        window.delegate = self
        window.contentView = NSHostingView(rootView: MainTabsView(model: model, toolsModel: ToolsModel(), router: router))
        window.center()

        // 切页签时同步窗口标题；两页同宽（460），高度统一按内容实际高度收紧，避免底部留白。
        // receive(on:) 把窗口调整推迟到下一个主循环，先让 SwiftUI 提交页签内容切换，
        // 避免在 willSet 阶段同步改窗口尺寸导致内容视图更新事务被丢弃（页签点一次不切换）。
        // 缩放不再使用动画：动画期间的内容更新同样可能丢失。
        tabCancellable = router.$tab.receive(on: DispatchQueue.main).sink { [weak self] tab in
            guard let self, let window = self.window else { return }
            window.title = tab == .tools ? "小工具" : "净桌"
            self.fitContentHeight(after: 0.4)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.fitContentHeight(after: 0) }
        // 折叠区展开/收起改变净桌页内容高度时，同步收紧窗口。
        foldCancellables = [model.$windowExpanded, model.$barsExpanded].map { publisher in
            publisher.dropFirst().debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.fitContentHeight(after: 0.05) }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let image = NSImage(systemSymbolName: "rectangle.compress.vertical", accessibilityDescription: "净桌") { image.isTemplate = true; statusItem.button?.image = image }
        statusItem.button?.toolTip = "净桌 · 收起 / 恢复上次窗口"
        let statusMenu = NSMenu()
        statusMenu.addItem(withTitle: "打开净桌设置…", action: #selector(showSettings), keyEquivalent: "")
        statusMenu.addItem(withTitle: "小工具…", action: #selector(showTools), keyEquivalent: "")
        statusMenu.addItem(.separator())
        minimizeItem = statusMenu.addItem(withTitle: "全部最小化", action: #selector(minimizeAll), keyEquivalent: "")
        restoreItem = statusMenu.addItem(withTitle: "恢复上次窗口", action: #selector(restore), keyEquivalent: "")
        barsItem = statusMenu.addItem(withTitle: "隐藏/展开系统栏", action: #selector(toggleBars), keyEquivalent: "")
        statusMenu.addItem(.separator())
        statusMenu.addItem(withTitle: "停止当前操作", action: #selector(cancelOperation), keyEquivalent: "")
        statusMenu.addItem(withTitle: "退出净桌", action: #selector(quit), keyEquivalent: "")
        for item in statusMenu.items where item.action != nil { item.target = self }
        statusMenu.autoenablesItems = false
        statusItem.menu = statusMenu
        model.onStateChanged = { [weak self] in self?.refreshMenu() }
        refreshMenu()
        // 激活策略已在 main.swift 启动时按偏好设定（默认 .regular，有程序坞图标）；
        // 此处不再强制改回 .accessory，否则偏好会被启动流程覆盖。
        // 启动落地页交给 OpenPolicy：用户主动打开（单击程序坞图标、Finder 双击）落在「小工具」页，
        // 登录项与 --background 保持隐藏。净桌日常最常用的是工具页，设置是低频入口，
        // 留在菜单项与 ⌘, 里进入即可。
        switch OpenPolicy.landing(reason: .resolve(backgroundFlag: CommandLine.arguments.contains("--background"),
                                                   launchedAsLoginItem: SMLoginItemStarted())) {
        case .tools: showTools()
        case .desk: showSettings()
        case .hidden: break
        }
    }

    private func SMLoginItemStarted() -> Bool {
        NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func refreshMenu() {
        guard model != nil, minimizeItem != nil else { return }
        statusItem.button?.toolTip = "净桌 · " + model.message
        minimizeItem.title = "\(model.nextAction == .restore ? "恢复上次窗口" : "收起所有窗口")    \(model.shortcut.display)"
        minimizeItem.isEnabled = !model.busy && !model.isRecording
        restoreItem.isEnabled = !model.busy && !model.isRecording && model.recoverableCount > 0
        barsItem.title = "隐藏/展开菜单栏和程序坞    \(model.barsShortcut.display)"
        barsItem.isEnabled = !model.barsBusy && !model.isRecording && !model.barTargets.isEmpty
    }
    // 按当前页实际内容高度收紧窗口（顶部位置不动），内容过短时保底 420；两页统一 460 宽。
    private func fitContentHeight(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let window = self.window else { return }
            guard let hosting = window.contentView as? NSHostingView<MainTabsView> else { return }
            let fit = hosting.fittingSize
            guard fit.height > 200 else { return }
            let height = max(420, fit.height)
            guard abs(window.frame.height - height) > 1 else { return }
            var frame = window.frame
            if abs(frame.width - 460) > 1 { frame.size.width = 460 }
            frame.origin.y += frame.height - height
            frame.size.height = height
            window.setFrame(frame, display: true, animate: false)
        }
    }

    // 窗口若恢复到了所有屏幕之外（例如上次退出时被系统移到屏幕外），拉回屏幕中央。
    private func ensureOnscreen() {
        guard let window = window else { return }
        let frame = window.frame
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            window.center()
        }
    }

    @objc func showSettings() {
        guard window != nil else { return }
        router.tab = .desk
        if window.isMiniaturized { window.deminiaturize(nil) }
        ensureOnscreen()
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        model.updateLoginStatus()
    }
    @objc func showTools() {
        guard window != nil else { return }
        router.tab = .tools
        if window.isMiniaturized { window.deminiaturize(nil) }
        ensureOnscreen()
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        // 与 showSettings 保持一致：登录项状态可能在应用运行期间被用户改动，
        // 打开窗口时重新读一次，切到设置页看到的勾选状态才是最新的。
        model.updateLoginStatus()
    }
    // 只回到前台，不改页签（窗口可见时单击程序坞图标走这里）。
    private func showCurrent() {
        guard window != nil else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        ensureOnscreen()
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc func minimizeAll() { model.toggleWindows() }
    @objc func restore() { model.restoreWindows() }
    @objc func toggleBars() { model.toggleSystemBars() }
    @objc func cancelOperation() { model.cancelOperation() }
    @objc func resetShortcut() { _ = model.saveShortcut(.standard) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func about() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "净桌", .applicationVersion: "0.8.8", .version: "25", .credits: NSAttributedString(string: "独立快捷键控制窗口与系统栏。\n手动打开窗口后，开始新一轮收起。")])
    }
    // 单击程序坞图标：窗口已关闭、已最小化或应用被隐藏时打开「小工具」页；
    // 窗口本来就摆在屏幕上时只回到前台，保留用户正在看的页签，不把他从设置页硬拽走。
    // 判据用窗口自身状态而不是 hasVisibleWindows —— 最小化时系统仍报 true，
    // 但用户看到的窗口已经收进程序坞，那属于「重新打开」。
    // 落地页与启动流程共用 OpenPolicy，两条入口不会各说各话。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let showing = window != nil && WindowPresence.isShowing(visible: window.isVisible, miniaturized: window.isMiniaturized)
        switch OpenPolicy.reopenLanding(windowShowing: showing) {
        case .tools: showTools()
        case .keepCurrent: showCurrent()
        }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model?.barsBusy == true {
            model.setMessage("正在修改系统显示设置，请完成后再退出。", error: true)
            return .terminateCancel
        }
        guard model != nil, model.busy || model.recoverableCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "退出净桌？"
        alert.informativeText = model.busy ? "操作会停止。已经最小化的窗口会留在程序坞中。" : "上次收起的窗口会留在程序坞中。退出后，可从程序坞手动恢复窗口。"
        alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "退出")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) { model?.stop() }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
// 启动策略跟随偏好：默认 .accessory（仅菜单栏）；用户在设置里打开程序坞图标后为 .regular。
// 必须在 run() 之前设定，否则窗口已按无 Dock 图标的方式完成首帧布局。
application.setActivationPolicy(AppDockPreference.load() ? .regular : .accessory)
application.run()
