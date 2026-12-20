import AppKit
import SwiftUI
@preconcurrency import UserNotifications

@main
struct ShandianApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = DownloadStore()
    @AppStorage("showSidebarTabHint") private var showSidebarTabHint = true

    var body: some Scene {
        // 单个 Window：关掉窗口下载照常进行（菜单栏还在），点 Dock 图标或菜单栏「打开」叫回来
        Window(L("闪电全能下载"), id: "main") {
            MainView(store: store)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear { delegate.store = store }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .appInfo) {
                AboutMenuButton()
                Button("检查更新…") { store.updates.checkFromMenu() }
                Button("导出脱敏诊断…") { store.exportDiagnostics() }
            }
            CommandGroup(replacing: .newItem) {
                Button("新建下载…") { store.showNewSheet = true }.keyboardShortcut("n", modifiers: .command)
                Divider()
                Button(L("在访达中显示")) {
                    if let id = store.selectedID, let item = store.items.first(where: { $0.id == id }) {
                        store.reveal(item)
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.selectedID == nil)
            }
            CommandGroup(after: .pasteboard) {
                Button("粘贴并下载") {
                    if let s = NSPasteboard.general.string(forType: .string) { store.add(text: s) }
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                Divider()
                Button(L("搜索任务")) {
                    if let window = NSApp.keyWindow ?? NSApp.mainWindow,
                       let searchItem = window.toolbar?.items.compactMap({ $0 as? NSSearchToolbarItem }).first {
                        searchItem.beginSearchInteraction()
                        window.makeFirstResponder(searchItem.searchField)
                    }
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(replacing: .sidebar) {
                Button(L("正在下载")) { store.section = .active }.keyboardShortcut("1", modifiers: .command)
                Button(L("已完成")) { store.section = .done }.keyboardShortcut("2", modifiers: .command)
                Button(L("回收站")) { store.section = .trash }.keyboardShortcut("3", modifiers: .command)
                Divider()
                Button(L("切换侧栏（Tab）")) {
                    NotificationCenter.default.post(name: .shandianToggleSidebar, object: nil)
                }
                Toggle(L("显示侧栏快捷键提示"), isOn: $showSidebarTabHint)
            }
            CommandGroup(after: .appSettings) { BrowserMenuButton() }
            CommandGroup(replacing: .appTermination) {
                Button(L("收起到菜单栏")) {
                    QuitCoordinator.handle(.commandQ, store: store)
                }
                .keyboardShortcut("q", modifiers: .command)
                Divider()
                Button(L("退出闪电全能下载")) {
                    QuitCoordinator.handle(.menuBar, store: store)
                }
            }
        }

        Settings {
            SettingsView(store: store)
        }

        Window(L("浏览器扩展"), id: "browser") {
            ScrollView(.vertical) {
                BrowserSetupView(token: store.engineToken)
            }
            .frame(minWidth: 708, idealWidth: 724, maxWidth: 724, minHeight: 520, idealHeight: 680, maxHeight: 860)
            .background(Theme.window)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 724, height: 680)

        Window(L("登录 PikPak"), id: "pikpak-login") {
            PikPakLoginWindow()
        }
        .windowResizability(.contentSize)

        Window(L("关于闪电全能下载"), id: "about") {
            AboutView(store: store)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuBarContent(store: store)
        } label: {
            MenuBarLabel(store: store)
        }
    }
}

/// 「监听剪贴板」开关（菜单栏下拉菜单里使用，文案保持简短齐整）
struct ClipboardToggle: View {
    @AppStorage(ClipboardWatcher.enabledKey) private var on = true
    var body: some View { Toggle("监听剪贴板", isOn: $on) }
}

struct BrowserMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("浏览器扩展…") {
            DockIconVisibility.prepareForWindowPresentation()
            openWindow(id: "browser")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct AboutMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("关于闪电全能下载") {
            DockIconVisibility.prepareForWindowPresentation()
            AppInfo.showAbout(.intro, openWindow)
        }
        Button("更新记录") {
            DockIconVisibility.prepareForWindowPresentation()
            AppInfo.showAbout(.changelog, openWindow)
        }
    }
}

enum DockIconPolicy {
    static func activationPolicy(showInDock: Bool, hasVisibleAppWindow: Bool) -> NSApplication.ActivationPolicy {
        (showInDock || hasVisibleAppWindow) ? .regular : .accessory
    }
}

enum QuitPolicy: Equatable {
    enum Trigger { case commandQ, menuBar }
    enum Action: Equatable { case hideToMenuBar, confirmActive, terminate }

    static func action(for trigger: Trigger, activeCount: Int) -> Action {
        if activeCount > 0 { return .confirmActive }
        switch trigger {
        case .commandQ: return .hideToMenuBar
        case .menuBar: return .terminate
        }
    }
}

@MainActor
enum QuitCoordinator {
    static func activeTaskCount(in store: DownloadStore) -> Int {
        let downloads = store.items.filter { item in
            if case .thunder = item.source { return false }
            return item.isActive
        }.count
        let processing = store.items.filter { !$0.isActive && $0.localProcessing != nil }.count
        return downloads + processing
    }

    static func hideWindowsToMenuBar() {
        guard let app = NSApp else { return }
        for window in app.windows where DockIconVisibility.isManagedAppWindow(window) {
            if window.isVisible || window.isMiniaturized {
                window.close()
            }
        }
        DockIconVisibility.sync()
    }

    static func handle(_ trigger: QuitPolicy.Trigger, store: DownloadStore) {
        let active = activeTaskCount(in: store)
        switch QuitPolicy.action(for: trigger, activeCount: active) {
        case .hideToMenuBar:
            hideWindowsToMenuBar()
        case .terminate:
            NSApp.terminate(nil)
        case .confirmActive:
            let alert = NSAlert()
            alert.messageText = String(format: L("还有 %lld 个任务正在进行中"), Int64(active))
            alert.informativeText = L("如果只是想收起界面，可以选择「在后台继续运行」。彻底退出会中断当前下载、转写或翻译。")
            alert.addButton(withTitle: L("在后台继续运行"))
            alert.addButton(withTitle: L("仍然退出"))
            alert.addButton(withTitle: L("取消")).keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                hideWindowsToMenuBar()
            case .alertSecondButtonReturn:
                NSApp.terminate(nil)
            default:
                break
            }
        }
    }
}

@MainActor
enum DockIconVisibility {
    static func isManagedAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.level == .normal
            && (window.styleMask.contains(.titled) || window.styleMask.contains(.resizable))
    }

    static func hasVisibleAppWindow(in windows: [NSWindow], excluding excluded: NSWindow? = nil) -> Bool {
        windows.contains { window in
            window !== excluded && isManagedAppWindow(window) && (window.isVisible || window.isMiniaturized)
        }
    }

    static func prepareForWindowPresentation() {
        guard let app = NSApp else { return }
        if app.activationPolicy() != .regular {
            app.setActivationPolicy(.regular)
        }
        app.activate(ignoringOtherApps: true)
    }

    /// 从菜单栏后台（.accessory）切回 .regular 并打开主窗口时，窗口创建滞后于 activate，
    /// 需要补一次前置唤起，避免主窗口被压在浏览器后面。
    static func bringMainWindowToFront() {
        guard let app = NSApp else { return }
        if app.activationPolicy() != .regular {
            app.setActivationPolicy(.regular)
        }
        if let win = app.windows.first(where: {
            ($0.identifier?.rawValue == "main" || ($0.level == .normal && !($0 is NSPanel) && $0.frame.width >= 900))
                && ($0.isVisible || $0.isMiniaturized)
        }) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
        }
        app.activate(ignoringOtherApps: true)
    }

    static func sync(excluding closingWindow: NSWindow? = nil) {
        guard let app = NSApp else { return }
        let hasWindow = hasVisibleAppWindow(in: app.windows, excluding: closingWindow)
        let target = DockIconPolicy.activationPolicy(showInDock: Prefs.showDockIcon, hasVisibleAppWindow: hasWindow)
        if app.activationPolicy() != target {
            app.setActivationPolicy(target)
            if target == .regular, hasWindow {
                app.activate(ignoringOtherApps: true)
            }
        }
    }
}

extension Notification.Name {
    static let shandianToggleSidebar = Self("ShandianToggleSidebar")
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: DownloadStore?

    private var keyMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 明确同意退出：不写这个时，脚本发来的「退出」（osascript quit）会被 SwiftUI 回成「用户已取消」，菜单退出不受影响（10-28 查到）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateNow }

    @MainActor
    @discardableResult
    static func exitMainFullScreen(_ window: NSWindow?, isRepeat: Bool = false) -> Bool {
        guard let window, window.identifier?.rawValue == "main", window.styleMask.contains(.fullScreen),
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if !isRepeat { window.toggleFullScreen(nil) }
        return true
    }

    @MainActor
    static func shouldHandleSidebarTab(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard event.keyCode == 48, !event.isARepeat,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
              let window, window.isKeyWindow, window.identifier?.rawValue == "main",
              window.attachedSheet == nil, NSApp?.modalWindow == nil,
              NSApp?.isFullKeyboardAccessEnabled != true else { return false }
        return permitsSidebarTab(for: window.firstResponder)
    }

    @MainActor
    static func permitsSidebarTab(for responder: NSResponder?) -> Bool {
        // SwiftUI's hosting responder is not always the window or its content view.
        // Keep native traversal for text editing, menus, and keyboard accessibility.
        guard let responder else { return true }
        if responder is NSText || responder is NSTextField || responder is NSComboBox || responder is NSPathControl { return false }
        if let view = responder as? NSView {
            var ancestor: NSView? = view
            while let candidate = ancestor {
                if candidate is NSSearchField || candidate is NSTextField || candidate is NSComboBox { return false }
                ancestor = candidate.superview
            }
        }
        return true
    }

    /// 窗口里任何地方按 ⌘V 都能下载；焦点在输入框（搜索、新建下载）时照常粘贴文字
    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginLaunch.migrate()
        // 主窗口先出来，再问一次默认打开方式
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { DefaultHandler.askOnce() }
        UNUserNotificationCenter.current().delegate = self
        DownloadStore.registerNotificationActions()
        installWindowObservers()
        DispatchQueue.main.async {
            DockIconVisibility.sync()
            MenuBarSpeed.applyStatusBarToolTip(L("闪电全能下载"))
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
               MainActor.assumeIsolated({ Self.exitMainFullScreen(event.window ?? NSApp.keyWindow, isRepeat: event.isARepeat) }) {
                return nil
            }
            if MainActor.assumeIsolated({ Self.shouldHandleSidebarTab(event, in: event.window ?? NSApp.keyWindow) }) {
                NotificationCenter.default.post(name: .shandianToggleSidebar, object: nil)
                return nil
            }
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  !(event.window?.firstResponder is NSTextView),
                  event.window?.sheets.isEmpty ?? true,
                  let text = NSPasteboard.general.string(forType: .string) else { return event }
            MainActor.assumeIsolated { self?.store?.add(text: text) }
            return nil
        }
    }

    /// 完成通知：点「打开」打开文件，「在访达中显示」定位文件，点通知本身打开主窗口并跳到「已完成」
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let path = info["path"] as? String
        let itemID = info["itemID"] as? String
        let action = response.actionIdentifier
        let targetStore = store
        await MainActor.run {
            switch action {
            case "open":
                guard let path, FileManager.default.fileExists(atPath: path) else {
                    targetStore?.openCompletedFromNotification(itemID: itemID, path: path)
                    return
                }
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            case "reveal":
                guard let path, FileManager.default.fileExists(atPath: path) else {
                    targetStore?.openCompletedFromNotification(itemID: itemID, path: path)
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            default:
                targetStore?.openCompletedFromNotification(itemID: itemID, path: path)
            }
        }
    }

    /// App 在前台时也显示通知
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        MainActor.assumeIsolated { store?.shutdown() }
    }

    private func installWindowObservers() {
        let nc = NotificationCenter.default
        let showNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
        ]
        for name in showNames {
            windowObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { notification in
                let window = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    if let window, DockIconVisibility.isManagedAppWindow(window) {
                        DockIconVisibility.sync()
                    }
                }
            })
        }
        windowObservers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { notification in
            let closing = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard closing == nil || DockIconVisibility.isManagedAppWindow(closing!) else { return }
                DispatchQueue.main.async { DockIconVisibility.sync() }
            }
        })
    }

    /// 磁力链接、.torrent 文件用本 App 打开时走这里；
    /// 另有 shandian://add?url=<链接>（可多个 url，加 confirm=0 不弹确认框），给脚本、skill、书签用：`open -g "shandian://add?url=…"` 不抢焦点
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for u in urls {
                if u.scheme == "shandian" {
                    let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let links = items.filter { $0.name == "url" }.compactMap(\.value)
                    // confirm=0：脚本 / skill 批量投递，不弹确认框，按默认规则直接下
                    if items.contains(where: { $0.name == "confirm" && $0.value == "0" }) {
                        store?.startWithoutAsking(links)
                    } else {
                        store?.request(links)
                    }
                } else {
                    store?.add(link: u.isFileURL ? u.path : u.absoluteString)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }
}

@MainActor
enum MenuBarSpeed {
    private static let iconHeight: CGFloat = 18
    private static let canvasHeight: CGFloat = 18
    private static let spacing: CGFloat = 3
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

    static func format(_ bytesPerSecond: Int64) -> String {
        guard bytesPerSecond >= 1000 else { return "0 KB/s" }
        let kb = Double(bytesPerSecond) / 1000.0
        if kb < 1000 {
            return "\(Int(kb.rounded())) KB/s"
        }
        let mb = kb / 1000.0
        if mb < 100 {
            return String(format: "%.1f MB/s", mb)
        }
        if mb < 1000 {
            return "\(Int(mb.rounded())) MB/s"
        }
        let gb = mb / 1000.0
        if gb < 10 {
            return String(format: "%.2f GB/s", gb)
        }
        if gb < 100 {
            return String(format: "%.1f GB/s", gb)
        }
        return "\(Int(gb.rounded())) GB/s"
    }

    static func labelText(for items: [Item], totalSpeed: Int64) -> String? {
        let liveItems = items.filter { item in
            if case .thunder = item.source { return false }
            switch item.status {
            case .running, .resolving, .waiting:
                return true
            case .paused, .done, .failed:
                return false
            }
        }
        if totalSpeed > 0 {
            return format(totalSpeed)
        }
        if !liveItems.isEmpty {
            if liveItems.contains(where: { $0.videoStage == .merging }) {
                return L("合并中")
            }
            if liveItems.contains(where: { $0.videoStage == .converting }) {
                return L("转换中")
            }
            if liveItems.contains(where: { $0.downloaded > 0 }) {
                return format(0)
            }
            if liveItems.allSatisfy({ $0.status == .waiting }) {
                return L("等待中")
            }
            return L("解析中")
        }
        if let proc = items.compactMap(\.localProcessing).first {
            let pct = max(1, min(99, Int((proc.progress * 100).rounded(.down))))
            let prefix = proc.isTranscribing ? L("转写") : L("翻译")
            return "\(prefix) \(pct)%"
        }
        return nil
    }

    private static var cachedText: String? = "__init__"
    private static var cachedImage: NSImage?

    /// 分档固定文字宽度：紧贴实际内容不留大空白，同时避免数字/单位微变时推着整排菜单栏图标抖动。
    static func quantizedTextWidth(for speedText: String, attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        let actual = ceil((speedText as NSString).size(withAttributes: attributes).width) + 1
        let sample: String
        if speedText.hasSuffix("%") {
            sample = "\(speedText.hasPrefix(L("转写")) ? L("转写") : L("翻译")) 99%"
        } else if speedText.hasSuffix("/s") {
            sample = "999 KB/s"
        } else {
            sample = L("解析中")
        }
        let bucket = ceil((sample as NSString).size(withAttributes: attributes).width) + 1
        return max(actual, bucket)
    }

    static func statusImage(speedText: String?) -> NSImage {
        if cachedText == speedText, let cachedImage {
            return cachedImage
        }
        let icon = BrandGlyph.image(height: iconHeight)
        guard let speedText else {
            cachedText = nil
            cachedImage = icon
            return icon
        }
        let iconWidth = ceil(icon.size.width)
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
            .paragraphStyle: style,
        ]
        let textSize = (speedText as NSString).size(withAttributes: attrs)
        let textWidth = quantizedTextWidth(for: speedText, attributes: attrs)
        let totalWidth = iconWidth + spacing + textWidth
        let image = NSImage(size: NSSize(width: totalWidth, height: canvasHeight), flipped: false) { _ in
            icon.draw(in: NSRect(x: 0, y: (canvasHeight - icon.size.height) / 2,
                                 width: icon.size.width, height: icon.size.height))
            let textRect = NSRect(
                x: iconWidth + spacing,
                y: floor((canvasHeight - textSize.height) / 2),
                width: textWidth,
                height: ceil(textSize.height)
            )
            (speedText as NSString).draw(in: textRect, withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        cachedText = speedText
        cachedImage = image
        return image
    }
    static func applyStatusBarToolTip(_ text: String) {
        guard let app = NSApp else { return }
        for window in app.windows where window.level == .statusBar {
            if let contentView = window.contentView {
                contentView.toolTip = text
                for subview in contentView.subviews {
                    subview.toolTip = text
                }
            }
        }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var store: DownloadStore
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let speedText = MenuBarSpeed.labelText(for: store.items, totalSpeed: store.totalSpeed)
        Image(nsImage: MenuBarSpeed.statusImage(speedText: speedText))
            .help(L("闪电全能下载"))
            .accessibilityLabel(speedText.map { "\(L("闪电全能下载")) \($0)" } ?? L("闪电全能下载"))
            .onAppear {
                MenuBarSpeed.applyStatusBarToolTip(L("闪电全能下载"))
                store.openMainWindow = {
                    DockIconVisibility.prepareForWindowPresentation()
                    openWindow(id: "main")
                    for delay in [0.03, 0.14] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            DockIconVisibility.bringMainWindowToFront()
                        }
                    }
                }
                GlobalHotKeyManager.shared.onTrigger = {
                    let hasVisibleMain = DockIconVisibility.hasVisibleAppWindow(in: NSApp.windows)
                    if NSApp.isActive && hasVisibleMain {
                        QuitCoordinator.hideWindowsToMenuBar()
                    } else {
                        store.openMainWindow?()
                    }
                }
            }
    }
}

enum MenuBarMenu {
    static let maxTitleLength = 22

    static func taskRow(title: String, progress: Double, tag: String? = nil) -> String {
        let collapsed = title
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle: String
        if collapsed.count > maxTitleLength {
            displayTitle = String(collapsed.prefix(maxTitleLength - 1)) + "…"
        } else {
            displayTitle = collapsed
        }
        let percent = max(0, min(100, Int((progress * 100).rounded(.down))))
        if let tag, !tag.isEmpty {
            return "\(displayTitle)  \(tag) \(percent)%"
        }
        return "\(displayTitle)  \(percent)%"
    }
}

struct MenuBarContent: View {
    @ObservedObject var store: DownloadStore
    @ObservedObject private var hotKey = GlobalHotKeyManager.shared
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let active = store.items.filter(\.isActive)
        let processing = store.items.filter { !$0.isActive && $0.localProcessing != nil }
        let ongoing = active + processing
        if ongoing.isEmpty {
            Text("没有进行中的任务")
        } else {
            ForEach(ongoing.prefix(6)) { i in
                if let proc = i.localProcessing, !i.isActive {
                    Button(MenuBarMenu.taskRow(title: i.title, progress: proc.progress, tag: proc.isTranscribing ? L("转写") : L("翻译"))) {
                        store.focus(i.id)
                    }
                } else {
                    Text(MenuBarMenu.taskRow(title: i.title, progress: i.progress))
                }
            }
            if ongoing.count > 6 {
                Text(String(format: L("还有 %lld 个进行中的任务…"), Int64(ongoing.count - 6)))
            }
        }
        Divider()
        Button("打开闪电全能下载") {
            DockIconVisibility.prepareForWindowPresentation()
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .optionalHotKeyShortcut(hotKey.combo)
        Button("粘贴并下载") {
            if let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                store.add(text: s)
            } else {
                DockIconVisibility.prepareForWindowPresentation()
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                store.showNewSheet = true
            }
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        if !active.isEmpty {
            Button(store.allPaused ? L("全部继续") : L("全部暂停")) { store.toggleAll() }
        }
        Divider()
        ClipboardToggle()
        BrowserMenuButton()
        Button("设置…") {
            SettingsNavigation.shared.open(.general)
        }
        .keyboardShortcut(",")
        Divider()
        Button("退出") { QuitCoordinator.handle(.menuBar, store: store) }
    }
}
