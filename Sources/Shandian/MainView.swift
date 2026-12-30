import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @ObservedObject var store: DownloadStore
    @State private var isFullScreen = false
    @FocusState private var navigationFocus: MainNavigationFocus?
    @State private var trashSelection = TrashSelection()
    @State private var trashRemovalIDs: [String] = []
    @State private var taskNavigationArmed = false
    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @AppStorage("showSidebarTabHint") private var showSidebarTabHint = true
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // 系统原生分栏：侧栏玻璃、红绿灯位置、工具栏都由系统排，和访达一致
        NavigationSplitView(columnVisibility: $splitVisibility) {
            Sidebar(store: store)
                .focused($navigationFocus, equals: .sidebar)
                .simultaneousGesture(TapGesture().onEnded { taskNavigationArmed = false })
                .onKeyPress(keys: [.rightArrow]) { press in
                    guard press.modifiers.isEmpty, navigationFocus == .sidebar else { return .ignored }
                    navigationFocus = .tasks
                    taskNavigationArmed = true
                    if store.section == .trash {
                        if !store.removedRecords.contains(where: { $0.id == trashSelection.cursor }) {
                            trashSelection.pickOnly(store.removedRecords.first?.id)
                        }
                    } else {
                        store.focusFirstVisibleTaskIfNeeded()
                    }
                    return .handled
                }
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 260)
        } detail: {
            DetailPane(store: store, trashSelection: $trashSelection, trashRemovalIDs: $trashRemovalIDs)
                .focusable()
                .focused($navigationFocus, equals: .tasks)
                .focusEffectDisabled()
                .overlay {
                    if navigationFocus == .tasks {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Theme.tint.opacity(0.34), lineWidth: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .environment(\.focusTaskList, {
                    taskNavigationArmed = true
                    navigationFocus = .tasks
                })
                .background {
                    TaskListKeyCapture { command, repeated in
                        guard navigationFocus == .tasks || taskNavigationArmed else { return false }
                        switch command {
                        case .previous, .next: return moveTaskSelection(forward: command == .next)
                        case .remove: return repeated || requestKeyboardRemoval()
                        default: return false
                        }
                    }
                    .frame(width: 0, height: 0)
                }
                .onKeyPress(keys: MainTaskKey.keys, phases: [.down, .repeat]) { press in
                    handleTaskKey(press)
                }
                .background {
                    // 左上角一点琥珀暖光（v3 定稿的辨识点，换成原生分栏后补回）
                    ZStack {
                        Theme.window
                        RadialGradient(colors: [Theme.glow, .clear], center: .topLeading, startRadius: 0, endRadius: 620)
                    }
                    .ignoresSafeArea()
                }
                .navigationTitle(L(store.section.title))
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        let label = SidebarToolbarHint.title(isCollapsed: splitVisibility == .detailOnly)
                        Button(action: toggleSidebar) {
                            Label(label, systemImage: "sidebar.left")
                                .labelStyle(.iconOnly)
                        }
                        .accessibilityLabel(Text(label))
                        .help(Text(SidebarToolbarHint.text(isCollapsed: splitVisibility == .detailOnly, showsShortcut: showSidebarTabHint)))
                    }
                    ToolbarItems(store: store, isFullScreen: isFullScreen)
                }
                .searchable(text: $store.search, placement: .toolbar, prompt: L("搜索"))
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .bottomLeading) {
            if splitVisibility == .detailOnly {
                UpdateCenter(checker: store.updates).padding(16)
            }
        }
        .tint(Theme.tint)
        .onChange(of: store.section) { taskNavigationArmed = false }
        .onReceive(NotificationCenter.default.publisher(for: .shandianToggleSidebar)) { _ in toggleSidebar() }
        .onAppear {
            SettingsNavigation.shared.opener = { openSettings() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            if (notification.object as? NSWindow)?.identifier?.rawValue == "main" { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if (notification.object as? NSWindow)?.identifier?.rawValue == "main" { isFullScreen = false }
        }
        .onDrop(of: [.fileURL, .url, .text], isTargeted: nil) { providers in
            for p in providers {
                if p.canLoadObject(ofClass: URL.self) {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        let s = url.isFileURL ? url.path : url.absoluteString
                        Task { @MainActor in store.add(link: s) }
                    }
                } else {
                    _ = p.loadObject(ofClass: String.self) { text, _ in  // 拖进来一段文字，里面可能有多个链接
                        guard let text else { return }
                        Task { @MainActor in store.add(text: text) }
                    }
                }
            }
            return true
        }
        .sheet(isPresented: $store.showNewSheet) { NewDownloadSheet(store: store) }
        .sheet(item: $store.folderDrawerTarget) { target in
            if let folder = target.location {
                FolderDrawerSheet(store: store, title: target.title, folder: folder)
            }
        }
        .sheet(item: $store.subtitleDiscoveryTarget) { target in
            SubtitleDiscoverySheet(release: target.release)
        }
        // 移除一律先确认：一个「移除」按钮 + 「同时将文件移到废纸篓」勾选框（同迅雷、qBittorrent），记住上次的选择
        .onChange(of: store.removalTarget?.id) {
            guard let item = store.removalTarget else { return }
            RemovalConfirm.present(item, store: store)
        }
    }
    private func handleTaskKey(_ press: KeyPress) -> KeyPress.Result {
        guard navigationFocus == .tasks,
              let window = NSApp.keyWindow, window.identifier?.rawValue == "main",
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              AppDelegate.permitsSidebarTab(for: window.firstResponder),
              let command = MainTaskKey.resolve(press.key, modifiers: press.modifiers)
        else { return .ignored }
        if press.phase == .repeat, command != .previous, command != .next { return .handled }
        if command == .sidebar {
            taskNavigationArmed = false
            if splitVisibility == .detailOnly {
                toggleSidebar()
                Task { @MainActor in
                    await Task.yield()
                    if splitVisibility != .detailOnly { navigationFocus = .sidebar }
                }
            } else { navigationFocus = .sidebar }
            return .handled
        }
        if store.section == .trash {
            if command == .cancel { trashSelection.pickOnly(nil); return .handled }
            return .ignored
        }
        switch command {
        case .cancel: store.clearSelection()
        case .selectAll:
            guard !store.visibleItems.isEmpty else { return .ignored }
            store.selectAll(in: store.visibleItems)
        case .remove: return .ignored // AppKit captures Command-Delete before SwiftUI menu dispatch.
        case .activate: return store.handleKey(press.key) ? .handled : .ignored
        case .sidebar, .previous, .next: break
        }
        return .handled
    }

    private func requestKeyboardRemoval() -> Bool {
        if store.section == .trash {
            let ids = trashSelection.removableIDs(in: store.removedRecords)
            guard !ids.isEmpty else { return false }
            trashRemovalIDs = ids
            return true
        }
        let selected = store.visibleItems.filter { store.isSelected($0.id) }
        guard !selected.isEmpty else { return false }
        RemovalConfirm.presentBatch(selected, store: store, preserveFilesByDefault: true)
        return true
    }

    private func moveTaskSelection(forward: Bool) -> Bool {
        if store.section == .trash {
            guard let next = MainTaskKey.adjacent(in: store.removedRecords.map(\.id),
                                                  selected: trashSelection.cursor, forward: forward) else { return false }
            trashSelection.pickOnly(next)
            return true
        }
        return store.handleKey(forward ? .downArrow : .upArrow)
    }

    private func toggleSidebar() {
        // Keep the native split view but don't animate its detail/titlebar re-layout.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            splitVisibility = splitVisibility == .detailOnly ? .all : .detailOnly
            if splitVisibility == .detailOnly && navigationFocus == .sidebar { navigationFocus = .tasks }
        }
    }

}

private enum MainNavigationFocus: Hashable { case sidebar, tasks }

enum MainTaskKey: Equatable {
    case sidebar, previous, next, activate, remove, selectAll, cancel

    static let keys: Set<KeyEquivalent> = [.leftArrow, .space, .return, .escape, "a"]

    static func resolve(_ key: KeyEquivalent, modifiers: EventModifiers) -> Self? {
        if modifiers == .command {
            if key == .delete { return .remove }
            if key == "a" { return .selectAll }
            return nil
        }
        guard modifiers.isEmpty else { return nil }
        switch key {
        case .leftArrow: return .sidebar
        case .upArrow: return .previous
        case .downArrow: return .next
        case .space, .return: return .activate
        case .escape: return .cancel
        default: return nil
        }
    }

    static func nativeCommand(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Self? {
        let meaningful = flags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if keyCode == 51, meaningful == .command { return .remove }
        return verticalArrow(keyCode: keyCode, flags: flags).map { $0 ? .next : .previous }
    }

    static func verticalArrow(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool? {
        let meaningful = flags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        guard meaningful.isEmpty else { return nil }
        switch keyCode {
        case 125: return true
        case 126: return false
        default: return nil
        }
    }

    static func adjacent<ID: Equatable>(in ids: [ID], selected: ID?, forward: Bool) -> ID? {
        guard !ids.isEmpty else { return nil }
        let index = selected.flatMap { ids.firstIndex(of: $0) }
        if forward { return ids[min((index ?? -1) + 1, ids.count - 1)] }
        return ids[max((index ?? ids.count) - 1, 0)]
    }
}

/// 原生 ScrollView 或表格会先消费键盘的上下键。只在自己的窗口里、
/// 且上一次焦点操作明确进入任务列表时接住它，不打断搜索、编辑、箭头组合键或弹窗。
private struct TaskListKeyCapture: NSViewRepresentable {
    let act: (MainTaskKey, Bool) -> Bool

    func makeNSView(context: Context) -> CaptureView { CaptureView() }
    func updateNSView(_ view: CaptureView, context: Context) { view.act = act }
    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.stop() }

    final class CaptureView: NSView {
        var act: ((MainTaskKey, Bool) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isKeyWindow,
                          (event.window ?? NSApp.keyWindow) === window,
                          window.attachedSheet == nil, NSApp.modalWindow == nil,
                          AppDelegate.permitsSidebarTab(for: window.firstResponder),
                          !(window.firstResponder is NSControl),
                          let command = MainTaskKey.nativeCommand(keyCode: event.keyCode, flags: event.modifierFlags),
                          self.act?(command, event.isARepeat) == true
                    else { return false }
                    return true
                }
                return handled ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

struct TrashSelection: Equatable {
    private(set) var ids: Set<String> = []
    private(set) var cursor: String?
    private var anchor: String?

    mutating func pickOnly(_ id: String?) {
        ids = id.map { [$0] } ?? []
        cursor = id
        anchor = id
    }

    mutating func click(_ id: String, ordered: [String], shift: Bool, command: Bool) {
        guard let end = ordered.firstIndex(of: id) else { return }
        if shift, let anchor, let start = ordered.firstIndex(of: anchor) {
            let range = Set(ordered[min(start, end)...max(start, end)])
            if command { ids.formUnion(range) } else { ids = range }
            cursor = id
        } else if command {
            if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
            if ids.contains(id) { cursor = id; anchor = id }
            else { cursor = ordered.first(where: ids.contains); anchor = cursor }
        } else {
            pickOnly(id)
        }
    }

    func removableIDs(in records: [DownloadStore.RemovedRecord]) -> [String] {
        records.filter { ids.contains($0.id) && $0.moveResult != .pending }.map(\.id)
    }

    mutating func retain(in ordered: [String]) {
        ids.formIntersection(ordered)
        if let cursor, !ids.contains(cursor) { self.cursor = ordered.first(where: ids.contains) }
        if let anchor, !ids.contains(anchor) { self.anchor = cursor }
    }
}

private extension EnvironmentValues {
    @Entry var focusTaskList: () -> Void = {}
}

// Use the system tooltip style on the button we own, rather than layering a
// custom hover window over SwiftUI's automatically generated sidebar button.
enum SidebarToolbarHint {
    static func title(isCollapsed: Bool) -> String {
        isCollapsed ? L("显示边栏") : L("隐藏边栏")
    }

    static func text(isCollapsed: Bool, showsShortcut: Bool) -> String {
        guard showsShortcut else { return title(isCollapsed: isCollapsed) }
        return isCollapsed ? L("显示边栏（Tab）") : L("隐藏边栏（Tab）")
    }
}

@MainActor
enum RemovalConfirm {
    private static let key = "removeAlsoTrashesFiles"

    static func present(_ item: Item, store: DownloadStore, preserveFilesByDefault: Bool = false) {
        let hasFiles: Bool = {
            if case .pending = item.source { return false }
            guard let f = DownloadStore.removalTarget(for: item) else { return false }
            return FileManager.default.fileExists(atPath: f.path)
        }()
        let alert = NSAlert()
        alert.messageText = String(localized: "移除「\(item.title)」？")
        alert.informativeText = item.isActive ? L("下载将停止。") : hasFiles
            ? (store.linkForRemovedItem(item).isEmpty ? L("任务将移到回收站。") : L("任务移到回收站，可以重新下载。"))
            : L("文件已不在原位置，只移除任务。")
        alert.addButton(withTitle: L("移除"))
        alert.addButton(withTitle: L("取消"))
        if hasFiles {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = item.isActive ? L("同时将已下载的部分移到废纸篓") : L("同时将文件移到废纸篓")
            alert.suppressionButton?.state = (!preserveFilesByDefault && UserDefaults.standard.bool(forKey: key)) ? .on : .off
        }
        let finish: (NSApplication.ModalResponse) -> Void = { r in
            store.removalTarget = nil
            guard r == .alertFirstButtonReturn else { return }
            let trash = hasFiles && alert.suppressionButton?.state == .on
            if hasFiles && !preserveFilesByDefault { UserDefaults.standard.set(trash, forKey: key) }
            store.remove(item, moveFiles: trash)
        }
        if let w = NSApp.keyWindow ?? NSApp.mainWindow { alert.beginSheetModal(for: w, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }

    static func presentBatch(_ items: [Item], store: DownloadStore, preserveFilesByDefault: Bool = false) {
        guard !items.isEmpty else { return }
        if items.count == 1 { present(items[0], store: store, preserveFilesByDefault: preserveFilesByDefault); return }
        let anyActive = items.contains(where: \.isActive)
        let hasFiles = items.contains { item in
            if case .pending = item.source { return false }
            guard let f = DownloadStore.removalTarget(for: item) else { return false }
            return FileManager.default.fileExists(atPath: f.path)
        }
        let alert = NSAlert()
        alert.messageText = String(format: L("移除所选 %d 个任务？"), items.count)
        alert.informativeText = anyActive
            ? L("进行中的下载将停止。")
            : hasFiles ? L("任务将移到回收站。") : L("只从列表中移除这些任务。")
        alert.addButton(withTitle: L("移除"))
        alert.addButton(withTitle: L("取消"))
        if hasFiles {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = anyActive ? L("同时将已下载的部分移到废纸篓") : L("同时将文件移到废纸篓")
            alert.suppressionButton?.state = (!preserveFilesByDefault && UserDefaults.standard.bool(forKey: key)) ? .on : .off
        }
        let finish: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .alertFirstButtonReturn else { return }
            let trash = hasFiles && alert.suppressionButton?.state == .on
            if hasFiles && !preserveFilesByDefault { UserDefaults.standard.set(trash, forKey: key) }
            for item in items {
                let present = DownloadStore.removalTarget(for: item).flatMap(DownloadStore.FileIdentity.at) != nil
                store.remove(item, moveFiles: trash && present)
            }
            store.clearSelection()
        }
        if let w = NSApp.keyWindow ?? NSApp.mainWindow { alert.beginSheetModal(for: w, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }
}

// MARK: - 侧栏

private struct Sidebar: View {
    @ObservedObject var store: DownloadStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        List(selection: $store.section) {
            row(.active, Image(systemName: "arrow.down.circle"))  // 闪电箭头只用在品牌位（App 图标、侧栏顶部、菜单栏），这里和其它行一样用线条图标
            row(.done, Image(systemName: "checkmark.circle"))
            row(.trash, Image(systemName: "trash"))
            Section("资料库") {
                ForEach(Category.allCases) { c in row(.category(c), Image(systemName: c.symbol)) }
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, .large)
        .safeAreaInset(edge: .top, spacing: 0) { brand }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                diskStatus
                UpdateCenter(checker: store.updates).padding(.horizontal, 16)
                versionRow
            }
            .padding(.bottom, 12)
        }

    }

    /// 整块都能点：纯文字按钮只有笔画算点中，图标和文字之间、上下边缘都点不到（11-05 用户：要多点一下）
    private func sidebarLabel(_ title: String, systemImage: String) -> some View {
        Label(L(title), systemImage: systemImage).fixedSize()
            .padding(.vertical, 5).padding(.horizontal, 4)
            .contentShape(Rectangle())
    }

    /// 侧栏顶部：App 图标 + 名字，只做标识（「关于」入口在底部，不重复）
    private var brand: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28)
            Text("闪电全能下载").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
            Spacer()
        }
        .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 6)
    }

    /// 侧栏底部一行：设置、关于；有更新或正在更新时显示状态
    private var versionRow: some View {
        VStack(spacing: 8) {
            Rectangle()
                .fill(Theme.line)
                .frame(height: 1)
                .padding(.horizontal, 14)

            HStack(spacing: 6) {
                SettingsLink {
                    SidebarFooterItem(title: L("设置"), systemImage: "gearshape")
                }
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate(ignoringOtherApps: true) })
                .help("设置（⌘,）")
                Button { AppInfo.showAbout(.intro, openWindow) } label: {
                    SidebarFooterItem(title: L("关于"), systemImage: "info.circle")
                }
                .help("关于闪电全能下载")
                Spacer(minLength: 0)
            }
            .buttonStyle(.plain)
            .firstClickActivates()
            .onReceive(NotificationCenter.default.publisher(for: PikPak.relinkRequested)) { _ in
                openWindow(id: "pikpak-login")
                NSApp.activate(ignoringOtherApps: true)
            }
            .padding(.horizontal, 12)
        }
    }

    private func row(_ p: Pane, _ icon: Image) -> some View {
        let n = store.count(p)
        // 图标颜色交给系统：未选中用 App 强调色（Assets 里的 AccentColor），选中时变白
        return Label { Text(L(p.title)) } icon: { icon }
            .badge(n > 0 ? Text("\(n)").monospacedDigit() : nil)
            .tag(p)
    }

    @ViewBuilder private var diskStatus: some View {
        switch store.engineState {
        case .failed(let m):
            Label("内核未启动：\(m)", systemImage: "exclamationmark.triangle")
                .font(.system(size: 12.5)).foregroundStyle(Theme.sub)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
        default:
            EmptyView()
        }
    }
}

// MARK: - 右侧内容

private struct SidebarFooterItem: View {
    let title: String
    let systemImage: String
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
            Text(title)
                .font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(hovered ? Theme.text : Theme.text.opacity(0.76))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered ? Theme.faint : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onHover { hovered = $0 }
    }
}

private struct HomeHintPill: View {
    let title: String
    let systemImage: String
    var prominent: Bool = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: prominent ? 12 : 11.5, weight: prominent ? .semibold : .medium))
                .foregroundStyle(prominent ? Theme.tint : (hovered ? Theme.tint : Theme.sub))
            Text(title)
                .font(.system(size: prominent ? 12.5 : 12, weight: prominent ? .semibold : .medium))
                .foregroundStyle(prominent ? Theme.tint : (hovered ? Theme.text : Theme.text.opacity(0.66)))
        }
        .padding(.horizontal, prominent ? 13 : 11)
        .padding(.vertical, prominent ? 6.5 : 5)
        .background(
            Capsule().fill(
                prominent
                    ? Theme.tint.opacity(hovered ? 0.17 : 0.11)
                    : (hovered ? Theme.faint : Theme.faint.opacity(0.50))
            )
        )
        .overlay(
            Capsule().strokeBorder(
                prominent
                    ? Theme.tint.opacity(hovered ? 0.45 : 0.28)
                    : (hovered ? Theme.line : Theme.line.opacity(0.70)),
                lineWidth: 1
            )
        )
        .contentShape(Capsule())
        .onHover { hovered = $0 }
    }
}

private struct DetailPane: View {
    @ObservedObject var store: DownloadStore
    @Binding var trashSelection: TrashSelection
    @Binding var trashRemovalIDs: [String]
    @AppStorage("completedRowLayout") private var completedRowLayout = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.section != .active || !store.activeItems.isEmpty {
                InstalledHint(checker: store.updates)
            }
            switch store.section {
            case .active: ActivePage(store: store)
            case .done: DonePage(store: store, items: store.doneItems, rowLayout: completedRowLayout).padding(.top, 8)
            case .trash: TrashPage(store: store, selection: $trashSelection, pendingRemoval: $trashRemovalIDs)
            case .category(let c): CategoryPage(store: store, category: c)
            }
        }
        .padding(.horizontal, 24).padding(.top, 8)
        // 提示条浮在内容上，不占位：占位的话出现和消失都会把下面整块顶上顶下（11-05 用户反馈）
        .overlay(alignment: .bottom) { Banners(store: store).padding(.horizontal, 24).padding(.bottom, 16) }   // 放底部：不挡速度区和工具栏（11-05 用户）
        .onChange(of: store.section) {
            trashSelection.pickOnly(nil)
            // 切页时清掉选中；但重复添加会主动切页并定位那条，别把这时的选中也清掉
            if store.scrollTarget == nil {
                store.clearSelection()
            } else if let id = store.selectedID, !store.visibleItems.contains(where: { $0.id == id }) {
                store.clearSelection()
            }
        }
    }
}

private extension View {
    /// 窗口不在前台时，第一下点击也算数，不只是把窗口叫到前台（macOS 15 起才有这个接口）
    @ViewBuilder func firstClickActivates() -> some View {
        if #available(macOS 15.0, *) { allowsWindowActivationEvents() } else { self }
    }
}

struct UpdateCenter: View {
    @ObservedObject var checker: UpdateChecker

    var body: some View {
        if let release = checker.available {
            HStack(spacing: 6) {
                switch checker.phase {
                case .waitingForTasks:
                    Text(L("任务完成后更新"))
                    Button { checker.cancelDownload() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 20, height: 24)
                    }.help(L("取消更新")).accessibilityLabel(L("取消更新"))
                case .downloading(let fraction):
                    ProgressView(value: fraction).frame(width: 48)
                    Text("\(Int(fraction * 100))%").monospacedDigit()
                    Button { checker.cancelDownload() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 20, height: 24)
                    }.help(L("取消下载")).accessibilityLabel(L("取消下载"))
                case .installing:
                    ProgressView().controlSize(.mini)
                    Text(L("正在安装"))
                case .idle, .checking:
                    Button { checker.startUpdate(confirmedVersion: release.version) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.circle.fill")
                            Text(L("立即更新"))
                            Text("v" + release.version).font(.caption).foregroundStyle(Theme.sub)
                        }
                        .frame(height: 32).contentShape(Rectangle())
                    }
                    .disabled(checker.phase != .idle)
                    .help(L("等待视频、字幕等任务完成后再更新，普通下载保留原任务。"))
                }
            }
            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .foregroundStyle(Theme.tint).padding(.horizontal, 10).frame(height: 32)
            .background(Theme.tint.opacity(0.11), in: Capsule())
            .background(Theme.raised, in: Capsule())
            .onAppear { checker.dismissNewVersionNotice() }
        }
    }
}

struct InstalledHint: View {
    @ObservedObject var checker: UpdateChecker
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var active
    @State private var hovering = false
    @State private var appeared = false

    var body: some View {
        if let item = checker.postUpdate {
            VStack(spacing: 7) {
                UpdateSummaryPill(version: item.version, open: {
                    checker.dismissPostUpdate()
                    AppInfo.showAbout(.changelog, openWindow)
                }, close: {
                    withAnimation(.easeOut(duration: 0.2)) { checker.dismissPostUpdate() }
                })
                if let summary = item.notes.first, !summary.isEmpty {
                    Text(summary).font(.system(size: 12.5)).foregroundStyle(Theme.sub)
                        .multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 470)
                        .help(summary)
                }
            }
            .onHover { hovering = $0 }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 12)
            .opacity(appeared ? 1 : 0).offset(y: appeared ? 0 : -7)
            .onAppear {
                checker.markPostUpdateShown()
                withAnimation(.easeOut(duration: 0.26)) { appeared = true }
            }
            .task(id: hovering || active == .inactive) {
                guard !hovering, active != .inactive else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                withAnimation(.easeOut(duration: 0.25)) { checker.dismissPostUpdate() }
            }
            .transition(.opacity)
        }
    }
}

struct UpdateSummaryPill: View {
    let version: String
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.tint)
            Text(L("已更新至") + " v" + version).foregroundStyle(Theme.text)
            Divider().frame(height: 13)
            Button(action: open) {
                HStack(spacing: 3) {
                    Text(L("查看更新记录"))
                    Image(systemName: "chevron.right").font(.caption2)
                }.foregroundStyle(Theme.text.opacity(0.78))
            }
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.sub).frame(width: 22, height: 26).contentShape(Rectangle())
            }.help(L("关闭提示")).accessibilityLabel(L("关闭提示"))
        }
        .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
        .padding(.leading, 14).padding(.trailing, 7).frame(height: 36)
        .background(Theme.tint.opacity(0.09), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.tint.opacity(0.22)))
    }
}

struct UpdateActionButton: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let symbol: String
    var emphasized = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text.opacity(isEnabled ? 1 : 0.48))
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(emphasized ? Theme.tint : Theme.text.opacity(0.24), lineWidth: 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
    }
}

struct UpdateCheckDetails: View {
    @ObservedObject var checker: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            switch checker.phase {
            case .idle:
                if checker.lastCheckFailed {
                    Text(L("暂时无法检查更新")).foregroundStyle(Theme.sub)
                } else if checker.available == nil, checker.lastSuccessfulCheck != nil {
                    Text(L("当前没有可用更新")).foregroundStyle(Theme.sub)
                }
            case .checking:
                ProgressView(L("正在检查")).controlSize(.small)
            case .waitingForTasks:
                Text(L("等待当前任务完成，不会中断下载或字幕处理。")).foregroundStyle(Theme.sub)
            case .downloading(let fraction):
                ProgressView(value: fraction) { Text(L("正在下载新版本")) }
            case .installing:
                ProgressView(L("正在安装")).controlSize(.small)
            }
            if let last = checker.lastSuccessfulCheck {
                Text(String(format: L("上次成功检查：%@"), last.formatted(date: .abbreviated, time: .shortened)))
                    .foregroundStyle(Theme.sub)
            } else {
                Text(L("尚未成功检查")).foregroundStyle(Theme.sub)
            }
        }
        .font(.caption)
    }
}

private struct ToolbarItems: ToolbarContent {
    @ObservedObject var store: DownloadStore
    let isFullScreen: Bool
    @AppStorage("completedRowLayout") private var completedRowLayout = true
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if isFullScreen {
                Button {
                    AppDelegate.exitMainFullScreen(NSApp.keyWindow)
                } label: {
                    Label(L("退出全屏"), systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .help(L("退出全屏（Esc）"))
            }
            if store.section != .active {
                Button { completedRowLayout.toggle() } label: {
                    Label(completedRowLayout ? L("切换为卡片排列") : L("切换为逐行排列"),
                          systemImage: completedRowLayout ? "square.grid.2x2" : "list.bullet")
                }
                .help(completedRowLayout ? L("切换为卡片排列") : L("切换为逐行排列"))
            }
            if store.section == .active || !store.items.filter(\.isActive).isEmpty {
                Button { store.toggleAll() } label: {
                    // 带文字：只有图标时看不出是总开关（11-05 用户反馈）
                    Label(store.allPaused ? L("全部继续") : L("全部暂停"), systemImage: store.allPaused ? "play.fill" : "pause.fill")
                        .labelStyle(.titleAndIcon).font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .help(store.allPaused ? L("全部继续（包括迅雷里的任务）") : L("全部暂停（包括迅雷里的任务）"))
                .disabled(store.items.filter(\.isActive).isEmpty)
            }
            Button { store.showNewSheet = true } label: {
                Label("新建下载", systemImage: "plus").labelStyle(.titleAndIcon).font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .help("新建下载（⌘N）")
        }
    }
}

/// 剪贴板发现链接、重复提醒、失败原因：一行，可关闭。
/// 提示要「看得见」：字号、行高、底色都比正文重一点，带图标和按钮（11-01 用户反馈太小、一闪就没看到）
private struct Banners: View {
    @ObservedObject var store: DownloadStore
    var body: some View {
        VStack(spacing: 8) {
            if store.banner == nil, let copied = store.clipboardLinks, let copiedFirst = copied.first {
                let douyin = copied.filter { LinkKind.douyinBrowserURL($0) != nil }
                let links = copied.filter { LinkKind.douyinBrowserURL($0) == nil }
                let first = links.first ?? copiedFirst
                let douyinOnly = links.isEmpty && !douyin.isEmpty
                let hasBaiduShare = links.contains { LinkKind.baiduShareURL($0) != nil }
                let hasQuarkShare = links.contains { LinkKind.quarkShareURL($0) != nil }
                let hasAlipanShare = links.contains { LinkKind.alipanShareURL($0) != nil }
                let hasXunleiShare = links.contains { LinkKind.xunleiShareURL($0) != nil }
                let isWeChatShare = LinkKind.isWeChatChannelShare(first)
                let text = douyinOnly ? DownloadStore.douyinBrowserHelp :
                    !douyin.isEmpty ? String(localized: "检测到 \(links.count) 条下载链接、\(douyin.count) 条抖音分享链接") :
                    links.count > 1 ? String(localized: "剪贴板中有 \(links.count) 个链接") :
                    hasBaiduShare ? L("检测到百度网盘分享链接") :
                    hasQuarkShare ? L("检测到夸克网盘分享链接") :
                    hasAlipanShare ? L("检测到阿里云盘分享链接") :
                    hasXunleiShare ? L("检测到迅雷云盘分享链接") :
                    isWeChatShare ? L("检测到视频号分享链接") : L("剪贴板中有链接：") + DownloadStore.displayName(first)
                let action = douyinOnly ? L("在浏览器打开") : !douyin.isEmpty ? L("下载其他链接") :
                    hasBaiduShare ? L("闪电下载") :
                    (hasQuarkShare || hasAlipanShare) ? L("查看文件") :
                    hasXunleiShare ? (ThunderBridge.installed ? L("闪电下载") : L("打开迅雷云盘")) :
                    links.count == 1 && isWeChatShare ? L("下载视频号") : L("下载")
                noticeCapsule(icon: "doc.on.clipboard", text: text, tint: Theme.tint) {
                    Button(action) {
                        if douyinOnly {
                            store.clipboardLinks = nil
                            DownloadStore.openDouyinLinks(douyin)
                        } else {
                            store.clipboardLinks = links
                            store.acceptClipboard()
                            if !douyin.isEmpty { store.clipboardLinks = douyin }
                        }
                    }.buttonStyle(.borderedProminent).tint(Theme.tint).controlSize(.regular)
                    if !douyin.isEmpty && !douyinOnly {
                        Button(L("打开抖音链接")) { DownloadStore.openDouyinLinks(douyin) }
                            .controlSize(.regular)
                    } else if hasBaiduShare {
                        Button(L("百度网盘打开")) {
                            for link in links {
                                if let url = URL(string: link) { NSWorkspace.shared.open(url) }
                            }
                            store.clipboardLinks = nil
                        }
                        .controlSize(.regular)
                    }
                    NoticeCloseButton {
                        store.clipboardLinks = nil
                    }
                }
            }
            if let banner = store.banner {
                let appearance = switch banner.kind {
                case .success: ("checkmark.circle.fill", Theme.success)
                case .warning: ("exclamationmark.triangle.fill", Theme.failed)
                case .progress: ("", Theme.tint)
                case .info: ("info.circle.fill", Theme.sub)
                }
                let action = store.noticeAction.flatMap { $0.forText == banner.text ? $0 : nil }
                noticeCapsule(icon: appearance.0, text: banner.text, tint: appearance.1,
                    inProgress: banner.kind == .progress, help: action?.help) {
                    if banner.transferComplete {
                        ProgressView(value: 1).tint(Theme.success).frame(width: 54).accessibilityHidden(true)
                    }
                    if let action {
                        Button(L(action.title)) { action.run() }
                            .buttonStyle(.borderedProminent).tint(Theme.tint).controlSize(.regular)
                            .help(action.help ?? L(action.title))
                    }
                    NoticeCloseButton {
                        store.notice = nil
                        store.noticeAction = nil
                    }
                }
            }
        }
    }
}

private struct NoticeCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Circle().fill(Theme.faint))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.text)
        .accessibilityLabel(L("关闭提示"))
        .help(L("关闭提示"))
    }
}

@MainActor
func noticeCapsule<A: View>(icon: String, text: String, tint: Color, inProgress: Bool = false, help: String? = nil, compact: Bool = false,
                          @ViewBuilder actions: () -> A) -> some View {
    HStack(spacing: 10) {
        Group {
            if inProgress {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
        Text(L(text).replacingOccurrences(of: "\n", with: " ")).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
            .lineLimit(1).truncationMode(.middle).help(help ?? L(text))
        if !compact { Spacer(minLength: 0) }
        HStack(spacing: 8) { actions() }.fixedSize()
    }
    .padding(.horizontal, 14).padding(.vertical, 7).frame(maxWidth: compact ? nil : 616, minHeight: 44)
    .background(Theme.raised, in: Capsule())
    .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    .transition(.move(edge: .bottom).combined(with: .opacity))
}

// MARK: - 正在下载

private struct ActivePage: View {
    @ObservedObject var store: DownloadStore

    var body: some View {
        let items = store.activeItems
        let selectedItems = items.filter { store.isSelected($0.id) }
        VStack(alignment: .leading, spacing: 0) {
            // 没有任务时不显示速度区，只留空状态
            if items.isEmpty {
                EmptyState(checker: store.updates)
            } else {
                SpeedHero(store: store).frame(height: 156).padding(.top, 8).padding(.bottom, 20)
                HStack(spacing: 10) {
                    Text(items.allSatisfy(\.isFailed) ? L("未完成") : L("进行中"))
                        .font(.system(size: 15, weight: .semibold))
                    if items.count > 1 {
                        Text("\(items.count)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer()
                    if selectedItems.count >= 2 {
                        Text(String(format: L("已选 %d 项"), selectedItems.count))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .monospacedDigit()
                        if selectedItems.contains(where: { $0.canPause && $0.status != .paused && !$0.isFailed }) {
                            BatchActionButton(title: L("暂停"), symbol: "pause.fill") {
                                for item in selectedItems where item.canPause && item.status != .paused && !item.isFailed {
                                    store.togglePause(item)
                                }
                            }
                        }
                        if selectedItems.contains(where: { $0.status == .paused || $0.isFailed }) {
                            BatchActionButton(title: L("继续"), symbol: "play.fill") {
                                for item in selectedItems where item.status == .paused || item.isFailed {
                                    store.togglePause(item)
                                }
                            }
                        }
                        BatchActionButton(title: L("移除"), symbol: "trash", emphasized: true) {
                            RemovalConfirm.presentBatch(selectedItems, store: store)
                        }
                        BatchCloseButton { store.clearSelection() }
                    }
                }
                .padding(.bottom, 8)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(items) { item in
                                TaskRow(store: store, item: item, siblings: items).id(item.id)
                            }
                        }
                        .padding(.bottom, (store.clipboardLinks != nil || store.notice != nil) ? 68 : 8)
                    }
                    .scrollIndicators(.automatic)
                    .modifier(ScrollToTask(store: store, ids: items.map(\.id), proxy: proxy))
                }
            }
        }
    }
}

/// 中性胶囊批量操作按钮：白底细边 + 深灰文字图标（与顶部「全部暂停」同款克制质感，不抢主按钮风头、不扎眼）。
private struct BatchActionButton: View {
    let title: String
    let symbol: String
    var emphasized = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(emphasized ? Color.white : Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(emphasized ? Theme.tint : (hovered ? Color.primary.opacity(0.07) : Color(nsColor: .controlBackgroundColor)))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(hovered ? 0.18 : 0.12), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// 与 BatchActionButton 同系列的白底细边圆形关闭按钮（取消多选），视觉统一、不显灰暗发虚。
private struct BatchCloseButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? Theme.text : Theme.sub)
                .frame(width: 28, height: 28)
                .background(
                    Circle()
                        .fill(hovered ? Color.primary.opacity(0.07) : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(hovered ? 0.18 : 0.12), lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(L("取消选择（Esc）"))
    }
}

/// 列表滚到指定任务：重复添加链接时把已有那条送到眼前，而不是只弹一条看不着的提示
private struct ScrollToTask: ViewModifier {
    @ObservedObject var store: DownloadStore
    let ids: [String]
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        content
            .onChange(of: store.scrollTarget) { scroll() }
            .onChange(of: store.keyboardScrollTarget) {
                if let id = store.keyboardScrollTarget, ids.contains(id) { proxy.scrollTo(id) }
                store.keyboardScrollTarget = nil
            }
            .onChange(of: store.section) { scroll() }
            .task {
                // 刚切页时列表还没排好，等一下再滚
                try? await Task.sleep(nanoseconds: 80_000_000)
                scroll()
            }
    }

    private func scroll() {
        guard let id = store.scrollTarget, ids.contains(id) else { return }
        withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(id, anchor: .center) }
        // 滚到位就清掉目标：不然列表每次重画都可能再被拉回这一行，用户手动滚走也拉回来
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if store.scrollTarget == id { store.scrollTarget = nil }
        }
    }
}

/// 速度横幅：速度曲线铺满整幅当背景，大号速度压在上面；全部任务都在本地后处理（转写/翻译/合并）时切换为处理状态，不再显示 0 B/s 或残留网速
private struct SpeedHero: View {
    @ObservedObject var store: DownloadStore
    var body: some View {
        let speed = store.totalSpeed
        let downloading = store.activeItems.contains {
            ($0.status == .running || $0.status == .waiting || $0.isResolving)
                && $0.videoStage?.isPostProcessing != true
                && $0.archiveProgress?.packing != true
        }
        let postStage = store.activeItems.first { $0.status == .running && $0.videoStage?.isPostProcessing == true }?.videoStage
        let onlyPostProcessing = !downloading && postStage != nil
        let moving = downloading || onlyPostProcessing
        let postHeadline: String = switch postStage {
        case .transcribing: L("正在转写语音")
        case .translating: L("正在翻译字幕")
        case .merging: L("正在合并音视频")
        case .converting: L("正在导出视频")
        default: L("正在处理")
        }
        let parts = downloading ? speed.speedText.split(separator: " ").map { String($0) }
            : onlyPostProcessing ? [postHeadline]
            : [L("已暂停")]
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack(alignment: .topLeading) {
            shape.fill(LinearGradient(colors: [Theme.tint.opacity(0.10), Theme.tint.opacity(0.03)], startPoint: .topLeading, endPoint: .bottomTrailing))
            SpeedChart(values: store.speedHistory)
                .padding(.top, 34)
                .opacity(!onlyPostProcessing && store.speedHistory.contains { $0 > 0 } ? 1 : 0.0)
                .clipShape(shape)
            VStack(alignment: .leading, spacing: 0) {
                Text(onlyPostProcessing ? L("本地处理中") : L("本机下载速度")).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.sub)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(parts.first ?? "0").font(.system(size: onlyPostProcessing ? 36 : 52, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText())
                    if !onlyPostProcessing {
                        Text(parts.dropFirst().joined(separator: " ")).font(.system(size: 19, weight: .semibold, design: .rounded)).foregroundStyle(Theme.sub)
                    }
                }
                .frame(minHeight: 62, alignment: .bottomLeading)
                HStack(spacing: 14) {
                    let failed = store.activeItems.filter(\.isFailed).count
                    let n = store.activeItems.count - failed
                    if n > 0 { Text("\(n) 项进行中") }
                    if failed > 0 { Text("\(failed) 项失败") }
                    if onlyPostProcessing { Text(L("视频已下载完成")) }
                    let reclaiming = store.activeItems.filter { $0.checking && $0.fromThunder }.count
                    let checking = store.activeItems.filter(\.checking).count - reclaiming
                    if reclaiming > 0 { Text("\(reclaiming) 项正在取回迅雷素材") }
                    if checking > 0 { Text("\(checking) 项正在校验已下载的部分") }
                    let eta = remainingText(store.etaAll).replacingOccurrences(of: "剩余 ", with: "").replacingOccurrences(of: " left", with: "")
                    if moving, !onlyPostProcessing, !eta.isEmpty { Text("预计 \(eta)后全部完成") }
                }
                .font(.system(size: 13)).foregroundStyle(Theme.sub).padding(.top, 4)
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
        }
        .overlay(shape.strokeBorder(Theme.tint.opacity(0.18), lineWidth: 1))
    }
}

/// 最近 60 秒的速度曲线，越往右越新；左侧淡出
private struct SpeedChart: View {
    let values: [Double]
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let maxV = max(values.max() ?? 0, 1_048_576) * 1.25
            let pts: [CGPoint] = values.enumerated().map { i, v in
                CGPoint(x: w * CGFloat(i) / CGFloat(max(values.count - 1, 1)), y: h - 4 - CGFloat(v / maxV) * (h - 10))
            }
            let line = Path { p in
                guard let first = pts.first else { return }
                p.move(to: first)
                for i in 1..<pts.count {
                    let a = pts[i - 1], b = pts[i], mx = (a.x + b.x) / 2
                    p.addCurve(to: b, control1: CGPoint(x: mx, y: a.y), control2: CGPoint(x: mx, y: b.y))
                }
            }
            ZStack {
                Path { p in p.addPath(line); p.addLine(to: CGPoint(x: w, y: h)); p.addLine(to: CGPoint(x: 0, y: h)); p.closeSubpath() }
                    .fill(LinearGradient(colors: [Theme.tint.opacity(0.28), Theme.tint.opacity(0)], startPoint: .top, endPoint: .bottom))
                line.stroke(Theme.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .shadow(color: Theme.tint.opacity(0.5), radius: 6)
                if let last = pts.last { Circle().fill(Theme.tint).frame(width: 8, height: 8).position(x: last.x - 3, y: last.y) }
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0.15), .init(color: .black, location: 0.55)], startPoint: .leading, endPoint: .trailing))
            .animation(.easeOut(duration: 0.8), value: values)
        }
    }
}

/// 无进行中任务时介绍浏览器扩展和常用下载来源。
struct EmptyState: View {
    @ObservedObject var checker: UpdateChecker
    @ObservedObject private var hotKey = GlobalHotKeyManager.shared
    @State private var hasExtension = BrowserExtension.hasConnectedExtension
    @AppStorage("homeSubtitleHintDismissed") private var subtitleHintDismissed = false
    @AppStorage("homeMCPHintDismissed") private var mcpHintDismissed = false
    @AppStorage("homeHotKeyHintDismissed") private var hotKeyHintDismissed = false
    @State private var subtitleConfigured = SubtitlePolishConfig.current.isConfiguredForAI
    private struct Capability: Identifiable {
        let id: String
        let icon: String
        let title: String
        let lines: [String]
    }

    private let capabilities = [
        Capability(id: "video", icon: "play.rectangle", title: "视频网站",
                   lines: ["B 站 · 抖音 · 小红书", "微信视频号 · 新片场 · 微博", "YouTube · X · Vimeo", "Instagram · Facebook"]),
        Capability(id: "cloud", icon: "cloud", title: "网盘直接下载",
                   lines: ["百度网盘 · 阿里云盘", "夸克网盘 · PikPak 云盘"]),
        Capability(id: "links", icon: "link", title: "种子与直链",
                   lines: ["磁力链接 · BT 种子", "ed2k · HTTP 直链", "GitHub · Hugging Face"]),
        Capability(id: "docs", icon: "doc", title: "文档与网页",
                   lines: ["飞书 · 轻雀文档", "网页音视频嗅探", "多链接批量下载"]),
    ]

    var body: some View {
        GeometryReader { geometry in
            let available = max(0, geometry.size.width - 40)
            let mode: Int = available >= 640 ? 4 : (available >= 380 ? 2 : 1)
            // 按列数收紧容器宽度，避免 2 列或 1 列时右侧留出大片空洞、整体偏左
            let contentWidth: CGFloat = mode == 4
                ? min(760, available)
                : mode == 2
                ? min(440, available)
                : min(260, available)

            ScrollView {
                VStack(spacing: 38) {
                    VStack(spacing: 6) {
                        InstalledHint(checker: checker)
                        introduction
                    }
                    sources(mode: mode)
                        .frame(width: contentWidth)
                }
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var introduction: some View {
        VStack(spacing: 9) {
            Image(nsImage: BrandGlyph.image(height: 40))
                .foregroundStyle(Theme.tint)
                .accessibilityHidden(true)
                .padding(.bottom, 6)

            Text(L("全渠道高速下载"))
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)

            Text(L("复制链接按 ⌘V、拖入种子，或通过浏览器扩展一键发送"))
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.text.opacity(0.68))
                .padding(.horizontal, 16)

            let showSubtitleHint = !subtitleHintDismissed && !subtitleConfigured
            let showMCPHint = !mcpHintDismissed
            let showHotKeyHint = !hotKeyHintDismissed && hotKey.combo == nil
            if !hasExtension || showSubtitleHint || showMCPHint || showHotKeyHint {
                VStack(spacing: 8) {
                    if !hasExtension {
                        SettingsLink {
                            HomeHintPill(title: L("安装浏览器扩展 · 网页视频与网盘一键下载"), systemImage: "puzzlepiece.extension", prominent: true)
                        }
                        .help("在 B 站、YouTube、百度网盘等网页直接点击下载，无需手动复制链接")
                        .simultaneousGesture(TapGesture().onEnded {
                            SettingsNavigation.shared.requestedTab = .browser
                            NSApp.activate(ignoringOtherApps: true)
                        })
                        .buttonStyle(.plain)
                    }
                    if showSubtitleHint || showMCPHint || showHotKeyHint {
                        HStack(spacing: 8) {
                            if showSubtitleHint {
                                SettingsLink {
                                    HomeHintPill(title: L("视频字幕翻译（可选）"), systemImage: "captions.bubble")
                                }
                                .help("下载外语视频时可自动翻译双语字幕，也支持下载后单独翻译（按需开启）")
                                .simultaneousGesture(TapGesture().onEnded {
                                    subtitleHintDismissed = true
                                    SettingsNavigation.shared.requestedTab = .subtitles
                                    NSApp.activate(ignoringOtherApps: true)
                                })
                                .buttonStyle(.plain)
                            }
                            if showMCPHint {
                                SettingsLink {
                                    HomeHintPill(title: L("Agent 助手（可选）"), systemImage: "sparkles")
                                }
                                .help("接入 Claude、Cursor 等 AI 工具，通过对话提交和查看下载任务（按需配置）")
                                .simultaneousGesture(TapGesture().onEnded {
                                    mcpHintDismissed = true
                                    SettingsNavigation.shared.requestedTab = .ai
                                    NSApp.activate(ignoringOtherApps: true)
                                })
                                .buttonStyle(.plain)
                            }
                            if showHotKeyHint {
                                SettingsLink {
                                    HomeHintPill(title: L("全局快捷键（可选）"), systemImage: "command")
                                }
                                .help("设置一键呼出主窗口的全局快捷键，并查看应用内常用按键（按需配置）")
                                .simultaneousGesture(TapGesture().onEnded {
                                    hotKeyHintDismissed = true
                                    SettingsNavigation.shared.requestedTab = .general
                                    NSApp.activate(ignoringOtherApps: true)
                                })
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            hasExtension = BrowserExtension.hasConnectedExtension
            subtitleConfigured = SubtitlePolishConfig.current.isConfiguredForAI
        }
        .onReceive(NotificationCenter.default.publisher(for: BrowserExtension.statusChanged)) { _ in
            hasExtension = BrowserExtension.hasConnectedExtension
        }
        .onReceive(NotificationCenter.default.publisher(for: SubtitlePolishConfig.didChangeNotification)) { _ in
            subtitleConfigured = SubtitlePolishConfig.current.isConfiguredForAI
        }
    }

    @ViewBuilder
    private func sources(mode: Int) -> some View {
        VStack(spacing: 22) {
            HStack(spacing: 14) {
                Rectangle().fill(Theme.line).frame(height: 1)
                Text(L("支持来源"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.sub)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Rectangle().fill(Theme.line).frame(height: 1)
            }

            if mode == 4 {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(capabilities.enumerated()), id: \.element.id) { index, capability in
                        capabilityBlock(capability, preventWrap: true)
                        if index < capabilities.count - 1 {
                            Spacer(minLength: 16)
                        }
                    }
                }
            } else if mode == 2 {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 0) {
                        capabilityBlock(capabilities[0], preventWrap: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer(minLength: 28)
                        capabilityBlock(capabilities[1], preventWrap: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(alignment: .top, spacing: 0) {
                        capabilityBlock(capabilities[2], preventWrap: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer(minLength: 28)
                        capabilityBlock(capabilities[3], preventWrap: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(capabilities) { capability in
                        capabilityBlock(capability, preventWrap: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func capabilityBlock(_ capability: Capability, preventWrap: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label {
                Text(L(capability.title))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
            } icon: {
                Image(systemName: capability.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.tint)
                    .accessibilityHidden(true)
            }
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(capability.lines, id: \.self) { line in
                    Text(L(line))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.text.opacity(0.68))
                        .fixedSize(horizontal: preventWrap, vertical: false)
                }
            }
        }
    }
}

// MARK: - 任务行

/// 缩略图统一成三种样子：电影海报（模糊铺底 + 整张海报居中）、截帧或站点封面（铺满）、都没有时的清透柔彩卡片
private struct Thumb: View {
    @ObservedObject var thumbs: Thumbnails
    @Environment(\.colorScheme) private var colorScheme
    let item: Item
    var width: CGFloat = 112

    private struct VisualStyle {
        let topColor: Color
        let bottomColor: Color
        let glowColor: Color
        let symbol: String
        let label: String
    }

    private var fileCountLabel: String? {
        let source = item.title + " " + item.rawTitle
        guard let range = source.range(of: #"\d+\s*个文件"#, options: .regularExpression) else { return nil }
        return String(source[range]).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private var isFolder: Bool {
        if let target = item.file ?? (item.status == .done ? item.location : nil) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
        }
        return fileCountLabel != nil
    }

    private var fileExtension: String {
        let ext = (item.file?.pathExtension ?? "").lowercased()
        if !ext.isEmpty { return ext }
        let raw = item.rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return "" }
        let candidate = (raw as NSString).pathExtension.lowercased()
        if item.category == .video && !FileSelection.videoExt.contains(candidate) { return "" }
        return candidate
    }

    private var localImage: NSImage? {
        guard !item.fileGone, let f = item.file,
              ["jpg", "jpeg", "png", "webp", "heic", "gif", "bmp", "tiff"].contains(fileExtension) else { return nil }
        return NSImage(contentsOf: f)
    }

    private static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "flac", "aac", "ogg", "opus", "aiff"]

    private var isAudioItem: Bool {
        item.isAudioOnly || Self.audioExtensions.contains(fileExtension)
    }

    private var visualStyle: VisualStyle {
        let ext = fileExtension
        let shortExt = (!ext.isEmpty && ext.count <= 4) ? ext.uppercased() : ""
        let origin = item.origin

        // 0. 纯音频任务或音频文件优先显示音频波形卡片
        if isAudioItem {
            return VisualStyle(
                topColor: Color(red: 0.75, green: 0.09, blue: 0.36),
                bottomColor: Color(red: 0.35, green: 0.11, blue: 0.53),
                glowColor: Color(red: 0.96, green: 0.45, blue: 0.71),
                symbol: "waveform",
                label: shortExt.isEmpty ? L("音频") : shortExt
            )
        }

        // 1. 明确的文件后缀优先（安装包、压缩包、音视频、文档、图片）
        if ["dmg", "pkg", "iso", "app", "msi", "exe"].contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.23, green: 0.36, blue: 0.86),
                bottomColor: Color(red: 0.11, green: 0.16, blue: 0.36),
                glowColor: Color(red: 0.58, green: 0.70, blue: 1.0),
                symbol: ext == "dmg" || ext == "iso" ? "opticaldiscdrive.fill" : "shippingbox.fill",
                label: shortExt
            )
        }
        if ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz"].contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.05, green: 0.58, blue: 0.53),
                bottomColor: Color(red: 0.07, green: 0.29, blue: 0.28),
                glowColor: Color(red: 0.37, green: 0.92, blue: 0.83),
                symbol: "doc.zipper",
                label: shortExt
            )
        }
        if ["mp3", "wav", "m4a", "flac", "aac", "ogg", "opus", "aiff"].contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.75, green: 0.09, blue: 0.36),
                bottomColor: Color(red: 0.35, green: 0.11, blue: 0.53),
                glowColor: Color(red: 0.96, green: 0.45, blue: 0.71),
                symbol: "waveform",
                label: shortExt
            )
        }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "md", "txt", "epub", "pages", "key", "numbers"].contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.86, green: 0.15, blue: 0.15),
                bottomColor: Color(red: 0.45, green: 0.09, blue: 0.09),
                glowColor: Color(red: 0.99, green: 0.65, blue: 0.65),
                symbol: "doc.text.fill",
                label: shortExt
            )
        }
        if ["jpg", "jpeg", "png", "webp", "heic", "gif", "bmp", "svg"].contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.02, green: 0.59, blue: 0.41),
                bottomColor: Color(red: 0.02, green: 0.31, blue: 0.23),
                glowColor: Color(red: 0.43, green: 0.91, blue: 0.72),
                symbol: "photo.fill",
                label: shortExt
            )
        }
        if FileSelection.videoExt.contains(ext) {
            return VisualStyle(
                topColor: Color(red: 0.85, green: 0.47, blue: 0.02),
                bottomColor: Color(red: 0.49, green: 0.18, blue: 0.07),
                glowColor: Color(red: 0.99, green: 0.73, blue: 0.45),
                symbol: "play.rectangle.fill",
                label: shortExt
            )
        }

        // 2. 网盘 / 云盘来源
        if origin.contains("百度网盘") {
            return VisualStyle(
                topColor: Color(red: 0.12, green: 0.37, blue: 0.84),
                bottomColor: Color(red: 0.06, green: 0.20, blue: 0.47),
                glowColor: Color(red: 0.49, green: 0.73, blue: 1.0),
                symbol: isFolder ? "folder.fill" : "icloud.fill",
                label: fileCountLabel ?? (isFolder ? L("文件夹") : L("云盘"))
            )
        }
        if origin.contains("阿里云盘") {
            return VisualStyle(
                topColor: Color(red: 0.31, green: 0.27, blue: 0.90),
                bottomColor: Color(red: 0.15, green: 0.12, blue: 0.48),
                glowColor: Color(red: 0.65, green: 0.63, blue: 1.0),
                symbol: isFolder ? "folder.fill" : "icloud.fill",
                label: fileCountLabel ?? (isFolder ? L("文件夹") : L("云盘"))
            )
        }
        if origin.contains("夸克") {
            return VisualStyle(
                topColor: Color(red: 0.01, green: 0.52, blue: 0.78),
                bottomColor: Color(red: 0.05, green: 0.29, blue: 0.43),
                glowColor: Color(red: 0.49, green: 0.83, blue: 0.99),
                symbol: isFolder ? "folder.fill" : "icloud.fill",
                label: fileCountLabel ?? (isFolder ? L("文件夹") : L("云盘"))
            )
        }
        if origin.contains("PikPak") || origin.contains("云盘") || origin.contains("网盘") {
            return VisualStyle(
                topColor: Color(red: 0.26, green: 0.22, blue: 0.79),
                bottomColor: Color(red: 0.13, green: 0.11, blue: 0.42),
                glowColor: Color(red: 0.65, green: 0.71, blue: 0.99),
                symbol: isFolder ? "folder.fill" : "icloud.fill",
                label: fileCountLabel ?? (origin.contains("PikPak") ? "PikPak" : L("云盘"))
            )
        }

        // 3. 文件夹 / 视频 / BT / 暖琥珀深调兜底
        if isFolder {
            return VisualStyle(
                topColor: Color(red: 0.12, green: 0.37, blue: 0.84),
                bottomColor: Color(red: 0.06, green: 0.20, blue: 0.47),
                glowColor: Color(red: 0.49, green: 0.73, blue: 1.0),
                symbol: "folder.fill",
                label: fileCountLabel ?? L("文件夹")
            )
        }
        if item.category == .movie || item.category == .video {
            return VisualStyle(
                topColor: Color(red: 0.85, green: 0.47, blue: 0.02),
                bottomColor: Color(red: 0.49, green: 0.18, blue: 0.07),
                glowColor: Color(red: 0.99, green: 0.73, blue: 0.45),
                symbol: "play.rectangle.fill",
                label: shortExt.isEmpty ? L("视频") : shortExt
            )
        }
        if ext == "torrent" || origin == "磁力" || origin == "种子文件" {
            return VisualStyle(
                topColor: Color(red: 0.23, green: 0.36, blue: 0.86),
                bottomColor: Color(red: 0.11, green: 0.16, blue: 0.36),
                glowColor: Color(red: 0.58, green: 0.70, blue: 1.0),
                symbol: "arrow.down.circle.fill",
                label: shortExt.isEmpty ? "BT" : shortExt
            )
        }
        return VisualStyle(
            topColor: Color(red: 0.71, green: 0.33, blue: 0.04),
            bottomColor: Color(red: 0.42, green: 0.18, blue: 0.05),
            glowColor: Color(red: 0.99, green: 0.73, blue: 0.45),
            symbol: "doc.fill",
            label: shortExt
        )
    }

    var body: some View {
        let h = width * 9 / 16
        let radius: CGFloat = width > 150 ? 10 : 8
        let hasArtwork = !isAudioItem && (thumbs.poster(for: item.id) != nil || (thumbs.image(for: item.id) ?? (item.isActive ? nil : localImage)) != nil)
        ZStack {
            if !isAudioItem, let poster = thumbs.poster(for: item.id) {
                Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill).blur(radius: width / 10).opacity(0.85)
                Color.black.opacity(0.12)
                Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.35), radius: 4)
                    .padding(.vertical, h * 0.06)
            } else if !isAudioItem, let img = thumbs.image(for: item.id) ?? (item.isActive ? nil : localImage) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                let style = visualStyle
                // 方案 A：电影封面感深柔彩渐变 + 左上柔光
                LinearGradient(
                    colors: [style.topColor, style.bottomColor],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [style.glowColor.opacity(0.34), .clear],
                    center: UnitPoint(x: 0.12, y: 0.10),
                    startRadius: 0,
                    endRadius: width * 0.68
                )

                // 右下大号裁切水印图标，营造封面景深
                Image(systemName: style.symbol)
                    .font(.system(size: max(30, width * 0.44), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.16))
                    .rotationEffect(.degrees(-8))
                    .offset(x: width * 0.28, y: h * 0.24)

                // 左上清晰图标 + 左下精致短标签
                VStack(alignment: .leading, spacing: 0) {
                    Image(systemName: style.symbol)
                        .font(.system(size: max(13, width * 0.145), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                    Spacer(minLength: 0)
                    if !style.label.isEmpty {
                        Text(style.label)
                            .font(.system(size: max(9.5, width * 0.098), weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.20), radius: 1.5, y: 1)
                    }
                }
                .padding(max(8, width * 0.085))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(width: width, height: h)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    hasArtwork
                        ? (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
                        : Color.white.opacity(0.14),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(hasArtwork ? 0.10 : 0.08), radius: hasArtwork ? 6 : 4, y: hasArtwork ? 3 : 2)
    }
}

enum FailurePillRole { case primary, tinted, subtle }

struct FailurePillButton: View {
    let title: String
    let role: FailurePillRole
    var helpText: String? = nil
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(L(title))
                .font(.system(size: 12, weight: role == .primary ? .semibold : .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(background)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { inside in
            hovered = inside
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onDisappear { if hovered { hovered = false; NSCursor.pop() } }
        .help(helpText.map(L) ?? L(title))
    }

    private var foreground: Color {
        switch role {
        case .primary: Color.white
        case .tinted: Theme.tint
        case .subtle: Theme.text.opacity(hovered ? 0.96 : 0.82)
        }
    }

    @ViewBuilder
    private var background: some View {
        switch role {
        case .primary:
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Theme.tint.opacity(hovered ? 0.88 : 1.0))
        case .tinted:
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Theme.tint.opacity(hovered ? 0.14 : 0.08))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.tint.opacity(hovered ? 0.45 : 0.30), lineWidth: 1))
        case .subtle:
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.06) : Theme.raised)
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(hovered ? 0.28 : 0.18), lineWidth: 1))
        }
    }
}

/// 不让用户到设置里逐项判断缺什么。重试走既有自动补齐流程，网站验证不显示修复。
struct VideoFailureAction: View {
    let message: String
    var browserURL: URL? = nil
    var siteName: String? = nil
    let retry: () -> Void
    let export: () -> Void

    private var needsBrowserLogin: Bool {
        let lower = message.lowercased()
        return message.contains("登录") || message.contains("浏览器")
            || lower.contains("sign in") || lower.contains("login") || lower.contains("browser")
    }

    private var openTitle: String {
        if let siteName, !siteName.isEmpty, !siteName.contains(".") {
            return String(format: L("在 %@ 打开"), siteName)
        }
        return L("在浏览器打开")
    }

    var body: some View {
        let repair = Diagnostics.canRepair(message)
        HStack(spacing: 8) {
            if let browserURL, needsBrowserLogin {
                FailurePillButton(title: openTitle, role: .primary, helpText: "在默认浏览器打开原视频页，登录后可通过扩展自动同步并下载。") {
                    NSWorkspace.shared.open(browserURL)
                }
            } else if repair {
                FailurePillButton(title: "补齐组件并重试", role: .primary, action: retry)
            }
            FailurePillButton(title: "导出脱敏诊断…", role: .subtle, action: export)
        }
    }
}

/// 只展示经过核验的官方单视频链接。点击后由系统默认浏览器打开，不读取登录态、不自动重试。
struct YouTubeFailureHelp: View {
    let restriction: VideoRestriction
    let video: YouTubeVideoLink
    let export: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(restriction.message)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(red: 0.72, green: 0.34, blue: 0.22))
            if restriction == .bot || restriction == .verification {
                Text(Prefs.youtubeLoginAssist
                     ? L("已借用浏览器登录态重试仍被拒绝。可切换代理节点后再试。")
                     : L("多为当前网络出口被 YouTube 临时拦截。可切换代理节点，或开启登录态重试。"))
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            HStack(spacing: 8) {
                if (restriction == .bot || restriction == .verification) && !Prefs.youtubeLoginAssist {
                    FailurePillButton(title: "开启登录态重试", role: .primary, helpText: "在设置里开启「遇到人机验证时，借用浏览器登录态重试」") {
                        SettingsNavigation.shared.open(.download)
                    }
                }
                FailurePillButton(title: "在 YouTube 打开", role: .tinted, helpText: "用默认浏览器查看原视频，不会读取登录信息或自动重试。") {
                    NSWorkspace.shared.open(video.officialURL)
                }
                FailurePillButton(title: "导出脱敏诊断…", role: .subtle, action: export)
            }
            .padding(.top, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct TaskRow: View {
    @Environment(\.focusTaskList) private var focusTaskList
    @ObservedObject var store: DownloadStore
    let item: Item
    var siblings: [Item] = []
    @StateObject private var hover = HoverBox()

    var body: some View {
        HStack(spacing: 16) {
            Thumb(thumbs: store.thumbs, item: item)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.middle).help(item.rawTitle)
                HStack(spacing: 10) {
                    if case .thunder = item.source {
                        ThunderTag(active: item.isActive, downloaded: item.downloaded,
                                   createdAt: item.createdAt, located: item.thunderLocated,
                                   gone: item.thunderGone)
                    } else { Text(L(item.originLabel ?? item.origin)) }
                    Text(sizeText)
                    if let archive = item.archiveProgress {
                        Text("已下载 \(archive.saved)/\(archive.total) 个文件")
                    }
                    if item.videoStage == .transcribing {
                        Text(L("视频已下载 · 正在转写语音")).foregroundStyle(Theme.tint)
                    } else if item.videoStage == .translating {
                        Text(L("视频已下载 · 正在翻译双语字幕")).foregroundStyle(Theme.tint)
                    }
                }
                .font(.system(size: 13)).foregroundStyle(Theme.sub).lineLimit(1)
                .frame(height: 18)
                if let message = Diagnostics.failureMessage(for: item),
                   let restriction = VideoRestriction.match(message), restriction.offersOriginal,
                   let video = store.feedbackVideoLink(for: item) {
                    YouTubeFailureHelp(restriction: restriction, video: video, export: { store.exportDiagnostics(for: item) })
                        .padding(.top, 2)
                } else if case .failed(let m) = item.status {
                    let browserURL: URL? = {
                        guard let u = URL(string: item.link),
                              let scheme = u.scheme?.lowercased(),
                              scheme == "http" || scheme == "https" else { return nil }
                        return u
                    }()
                    VStack(alignment: .leading, spacing: 5) {
                        Text(m)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(red: 0.72, green: 0.34, blue: 0.22))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(m)
                        if item.isBaidu {
                            let needsBaiduSetup = BaiduDownloads.executable == nil
                                || m.contains("未检测到有效")
                                || m.contains("授权已失效")
                                || m.contains("重新授权")
                                || m.contains("完成 bdpan")
                                || m.contains("未登录")
                            if needsBaiduSetup {
                                FailurePillButton(title: "安装与授权说明", role: .primary) {
                                    NSWorkspace.shared.open(BaiduDownloads.setupURL)
                                }
                            } else {
                                FailurePillButton(title: "打开设置", role: .tinted) {
                                    SettingsNavigation.shared.open(.acceleration)
                                }
                            }
                        } else if case .video = item.source, Diagnostics.failureMessage(for: item) != nil,
                                  LinkKind.douyinBrowserURL(item.link) == nil, !m.contains("字幕") {
                            VideoFailureAction(message: m, browserURL: browserURL, siteName: item.origin, retry: { store.retry(item) },
                                               export: { store.exportDiagnostics(for: item) })
                        } else if m.contains("设置") || m.contains("组件") || m.contains("FFmpeg") || m.contains("科学上网") || m.contains("字幕") {
                            FailurePillButton(title: "打开设置", role: .tinted) {
                                if m.contains("字幕") {
                                    SettingsNavigation.shared.open(.subtitles)
                                } else if m.contains("组件") || m.contains("FFmpeg") {
                                    SettingsNavigation.shared.open(.download)
                                } else {
                                    SettingsNavigation.shared.open(.general)
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                } else {
                    if item.facebookRowIsWorking {
                        ProgressView().controlSize(.mini).padding(.top, 7)
                            .accessibilityLabel(L("Facebook 视频仍在处理"))
                    } else {
                        ProgressBar(value: item.rowProgressFraction, dim: item.status == .paused || item.isResolving || item.checking,
                                    finishing: item.rowShowsFinishingProgress)
                            .padding(.top, 7)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                Text(L(primary)).font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(height: 20)
                if item.thunderClosed {
                    Button { store.openThunder() } label: {
                        Text("打开迅雷").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.tint)
                    }
                    .buttonStyle(.plain)
                    .frame(height: 17)
                } else if item.slow, !item.link.isEmpty {
                    // BT 里几乎没人传：先给迅雷（本机直连、不花代理流量），没装迅雷才给云盘
                    Button {
                        if ThunderBridge.installed { store.handToThunder(item) }
                        else if store.hasCloudRoute { store.sendToCloud(item) }
                        else { store.offerRescue(item) }
                    } label: {
                        Text(ThunderBridge.installed ? L("太慢？交给迅雷") : store.hasCloudRoute ? L("太慢？云盘离线") : L("下不动？换条路")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.tint)
                    }
                    .buttonStyle(.plain)
                    .help("这个资源在 BT 网络里几乎没人分享；交给 PikPak 服务器下好，再取回本机")
                    .frame(height: 17)
                } else {
                    // 第二行固定占位：文字有时为空，高度变了第一行会上下跳
                    Text(L(secondary)).font(.system(size: 13)).foregroundStyle(Theme.sub).monospacedDigit().lineLimit(1).frame(height: 17)
                }
            }
            .frame(width: 140, alignment: .trailing)
            HStack(spacing: 6) {
                if item.canStream {
                    CircleIconButton(symbol: store.buffering.contains(item.id) ? "hourglass" : "play.tv",
                                     help: store.buffering.contains(item.id) ? L("正在缓冲片头") : L("边下边播：一边下载一边观看")) { store.playWhileDownloading(item) }
                }
                if case .thunder = item.source, item.isActive {
                    // 迅雷那边的任务：边下边播直接打开迅雷已写好的部分；暂停到迅雷里操作
                    if item.file != nil { CircleIconButton(symbol: "play.tv", help: L("边下边播：一边下载一边观看")) { store.playThunderFile(item) } }
                    CircleIconButton(symbol: "arrow.uturn.backward", help: L("收回到闪电：保留迅雷已下的部分，改由闪电接着下")) { store.reclaimFromThunder(item) }
                    if ThunderBridge.installed {
                        CircleIconButton(symbol: "arrow.up.forward.app", help: L("打开迅雷查看这条任务")) { store.openThunder() }
                    }
                }
                if item.isLive && item.status == .running {
                    CircleIconButton(symbol: "stop.fill", help: L("停止录制并保存已录内容")) { store.stopLiveRecording(item) }
                } else if item.canPause {
                    CircleIconButton(symbol: item.status == .paused || item.isFailed ? "play.fill" : "pause.fill",
                                     help: item.status == .paused ? L("继续下载") : item.isFailed ? L("重新开始") : L("暂停下载")) { store.togglePause(item) }
                } else if item.isFailed {
                    CircleIconButton(symbol: "arrow.clockwise",
                                     help: LinkKind.douyinBrowserURL(item.link) != nil ? L("在浏览器打开") : item.isThunder && item.thunderGone != nil ? L("重新交给迅雷") : L("重试")) { store.retry(item) }
                }
                CircleIconButton(symbol: "xmark", help: item.isLive && item.status == .running ? L("取消录制并移除") : L("移除这条任务")) { store.removalTarget = item }
            }
            .frame(width: 164, alignment: .trailing)
            .opacity(hover.on || (selected && store.selectedIDs.count <= 1) ? 1 : 0)
        }
        .padding(.vertical, 10).padding(.horizontal, 10)
        .background(selectionShape
            .fill(store.flashID == item.id ? Theme.tint.opacity(0.22)
                  : selected ? Theme.tint.opacity(0.14)
                  : hover.on ? Color.primary.opacity(0.055)
                  : .clear))
        .overlay {
            if store.flashID == item.id {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.tint.opacity(0.9), lineWidth: 2)
            } else if !selected && hover.on {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }
        }
        .animation(.easeInOut(duration: 0.14), value: hover.on)
        .animation(.easeInOut(duration: 0.45), value: store.flashID == item.id)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(selected && prevSelected ? Theme.tint.opacity(0.26) : Theme.line)
                .frame(height: selected && prevSelected ? 0.75 : 0.5)
                .padding(.horizontal, 10)
                .opacity((selected && !prevSelected) || hover.on ? 0 : 1)
        }
        .contentShape(Rectangle())
        .onHover { hover.on = $0 }
        // 单击选中（支持 ⌘ / Shift 多选），双击暂停 / 继续
        .onTapGesture(count: 2) { store.primaryAction(item) }
        .simultaneousGesture(TapGesture().onEnded {
            let flags = NSEvent.modifierFlags
            let list = siblings.isEmpty ? store.activeItems : siblings
            focusTaskList()
            store.selectItem(item.id, in: list, command: flags.contains(.command), shift: flags.contains(.shift))
        })
        .contextMenu {
            ItemMenu(store: store, item: item)
                .onAppear {
                    if !store.isSelected(item.id) { store.clearSelection() }
                }
        }
    }

    private var selected: Bool { store.isSelected(item.id) }

    private var prevSelected: Bool {
        guard selected, let idx = siblings.firstIndex(where: { $0.id == item.id }), idx > 0 else { return false }
        return store.isSelected(siblings[idx - 1].id)
    }

    private var nextSelected: Bool {
        guard selected, let idx = siblings.firstIndex(where: { $0.id == item.id }), idx + 1 < siblings.count else { return false }
        return store.isSelected(siblings[idx + 1].id)
    }

    private var selectionShape: UnevenRoundedRectangle {
        let top: CGFloat = (selected && prevSelected) ? 0 : 12
        let bottom: CGFloat = (selected && nextSelected) ? 0 : 12
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom,
            topTrailingRadius: top,
            style: .continuous
        )
    }

    private var sizeText: String {
        if item.total == 0 || (item.isLive && item.status == .running) {
            return item.downloaded > 0 ? String(localized: "已下载 \(item.downloaded.bytesText)") : ""
        }
        if item.thunderDiskEstimate { return String(localized: "占用约 \(item.downloaded.bytesText) / \(item.total.bytesText)") }
        if item.fromThunder, item.checking { return String(localized: "已取回 \(item.downloaded.bytesText) / \(item.total.bytesText)") }
        if item.fromThunder, item.isActive { return String(localized: "已选文件 \(item.downloaded.bytesText) / \(item.total.bytesText)") }
        return item.downloaded >= item.total ? item.total.bytesText : "\(item.downloaded.bytesText) / \(item.total.bytesText)"
    }
    private var primary: String {
        switch item.status {
        case .running where item.archiveProgress?.packing == true: L("正在生成压缩包")
        case .running where item.isBaidu && item.downloaded == 0: L("正在准备下载")
        case .running where item.isBaidu && item.avgSpeed == 0: L("正在等待数据")
        case .running where item.videoStage == .preparing: L("正在解析视频…")
        case .running where item.videoStage == .merging: L("正在合并")
        case .running where item.videoStage == .converting:
            item.progress > 0.05 ? String(localized: "导出中 \(Int(item.progress * 100))%") : L("正在导出")
        case .running where item.videoStage == .transcribing:
            item.progress > 0.05 ? String(localized: "转写语音 \(Int(item.progress * 100))%") : L("正在转写语音")
        case .running where item.videoStage == .translating:
            item.progress > 0.05 ? String(localized: "翻译字幕 \(Int(item.progress * 100))%") : L("正在翻译字幕")
        case .running where item.thunderClosed: L("迅雷没打开")
        case .running where item.isThunder: item.avgSpeed > 0 ? L("迅雷下载中") : L("请查看迅雷")
        case .running where item.cloudProgress == 100: L("云端已下好")
        case .running where item.cloudStalled: item.cloudSuspiciousFake ? L("疑似假种") : L("云端无进度")
        case .running where item.cloudProgress != nil: L("云端下载中")
        case .running where item.fromThunder && item.checking: L("正在取回迅雷素材")
        case .running: item.verificationFailed ? L("检查失败") : item.checking ? L("正在检查") : item.avgSpeed.speedText
        case .paused: L("已暂停")
        case .waiting: L("排队中")
        case .resolving: L("正在解析")
        case .failed: L("失败")
        case .done: L("已完成")
        }
    }
    private var secondary: String {
        switch item.status {
        case .running where item.cloudProgress == 100: L("正在准备取回本机")
        case .running where item.cloudStalled: item.cloudSuspiciousFake ? L("伪装影视的 .exe 文件，建议取消") : L("0% 等待较久，可能无源，可取消或换迅雷")
        case .running where item.cloudProgress != nil: String(localized: "\(item.cloudProgress ?? 0)%，完成后取回本机")
        case .running where item.isThunder: item.avgSpeed > 0 ? String(localized: "写入约 \(item.avgSpeed.speedText)") : L("状态以迅雷为准")
        case .running where store.buffering.contains(item.id): L("正在打开播放器")
        case .running where item.verificationFailed: L("请重新检查已下载文件")
        case .running where item.checking: item.fromThunder ? L("取完自动继续下载") : L("正在检查已下载的文件")
        case .running where item.waitingLastPiece: L("漏了最后一小块，正在补")
        case .running where item.archiveProgress?.packing == true: ""
        case .running where item.isBaidu:
            (item.total > 0 && item.avgSpeed >= 1024 && !remainingText(Double(max(0, item.total - item.downloaded)) / Double(item.avgSpeed)).isEmpty)
                ? remainingText(Double(max(0, item.total - item.downloaded)) / Double(item.avgSpeed))
                : (item.total > 0 ? "\(Int(item.progress * 100))%" : item.downloaded > 0 ? L("正在下载") : "")
        case .running where item.archiveProgress != nil && item.total == 0 && item.avgSpeed > 0: ""
        case .running where item.videoStage == .preparing: L("获取下载地址中")
        case .running where item.videoStage == .merging: L("合并视频和音频")
        case .running where item.videoStage == .converting: item.subtitleNotice ?? L("转换为 M4A")
        case .running where item.videoStage == .transcribing: item.subtitleNotice ?? ""
        case .running where item.videoStage == .translating: item.subtitleNotice ?? L("准备中…")
        case .running where item.mediaItemIndex != nil && item.mediaItemCount != nil:
            String(format: L("第 %d / %d 段"), item.mediaItemIndex ?? 1, item.mediaItemCount ?? 1)
        case .running where item.videoStage == .audio && item.avgSpeed == 0: L("正在下载音频")
        case .running where item.isLive:
            L("正在录制直播")
        case .running:
            item.avgSpeed < 1024 ? L("正在连接")
                : item.total <= 0 ? L("正在下载")
                : { let eta = remainingText(Double(max(0, item.total - item.downloaded)) / Double(item.avgSpeed)); return eta.isEmpty ? L("速度较慢") : eta }()
        case .resolving(let since):
            Date().timeIntervalSince(since) > 180 ? L("资源较冷门，仍在尝试") : L("正在寻找资源")
        case .paused, .waiting: item.total > 0 ? "\(Int(item.progress * 100))%" : ""
        default: ""
        }
    }
}

private extension Item {
    var isResolving: Bool { if case .resolving = status { return true }; return false }
    var isFailed: Bool { if case .failed = status { return true }; return false }
    var isThunder: Bool { if case .thunder = source { return true }; return false }
    var isBaidu: Bool { if case .baidu = source { return true }; return false }
    /// 下载中的 BT 电影可以边下边播
    var canStream: Bool {
        guard case .engine = source, isActive, !isFailed, category == .movie || category == .video else { return false }
        return origin == "磁力" || origin == "种子文件"
    }
}

/// 交给迅雷的任务：标明「这条在迅雷里下」。只写一个「迅雷」看不出是在下、在等还是下完了（11-01 用户反馈）。
/// 找不到迅雷的任务文件夹时量不到进度，就照实说「已交给迅雷」，不能写成「等待迅雷开始」
/// （11-01 实测：迅雷 2 分钟下完 589 MB，这边却一直显示在等）
private struct ThunderTag: View {
    let active: Bool
    let downloaded: Int64
    let createdAt: Date
    var located = true
    /// 迅雷那条出了状况（取消了 / 被删了）：只写短词，整句说明放悬停里。
    /// 之前把「没交给迅雷：迅雷里没有这条任务」写进标签，行里又重复一遍，还被截断（11-15 用户反馈）
    var gone: ThunderGone? = nil

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
            Text(L(text)).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7).frame(height: 18)
        .background(Capsule().fill(color.opacity(0.14)))
        .overlay(Capsule().strokeBorder(color.opacity(0.30), lineWidth: 0.8))
        .help(help)
    }

    private var text: String {
        switch gone {
        case .cancelled: return L("未交给迅雷")
        case .deleted: return L("迅雷里已删")
        case nil: break
        }
        guard active else { return L("迅雷下载完成") }
        if downloaded > 0 { return L("迅雷任务") }
        return L("请在迅雷查看")
    }
    private var symbol: String {
        if gone != nil { return "exclamationmark.triangle.fill" }
        guard active else { return "checkmark.circle.fill" }
        if downloaded > 0 { return "bolt.fill" }
        return located ? "clock" : "arrow.up.right.circle"
    }
    /// 只在真的在迅雷里跑起来时用主题琥珀色，其余灰色，避免「在等」看着像「在跑」
    private var color: Color {
        if gone != nil { return Theme.failed }
        guard active, downloaded > 0 else { return Theme.sub }
        return Theme.tint
    }
    private var help: String {
        switch gone {
        case .cancelled: return L("没交给迅雷：迅雷里没有这条任务，可能在新任务窗口里点了取消。点行尾的 ↻ 可重新交给迅雷")
        case .deleted: return L("这条任务在迅雷里已被删除，不会再下载了。点行尾的 ↻ 可重新交给迅雷")
        case nil: break
        }
        guard active, downloaded == 0 else { return text }
        return L("尚未读取到可靠进度，请到迅雷中查看任务状态")
    }
}

private struct ProgressBar: View {
    let value: Double
    let dim: Bool
    var finishing = false  // 下完在合并：进度条满格、轻轻呼吸；不用来回走的亮条，那样看着像在往回倒（10-29 用户反馈）
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                if finishing {
                    TimelineView(.animation) { t in
                        let phase = (sin(t.date.timeIntervalSinceReferenceDate * 3) + 1) / 2
                        Capsule().fill(Theme.tint).opacity(0.55 + 0.45 * phase)
                    }
                } else if value > 0 {
                    Capsule()
                        .fill(dim ? AnyShapeStyle(Theme.sub) : AnyShapeStyle(LinearGradient(colors: [Theme.tint.opacity(0.65), Theme.tint], startPoint: .leading, endPoint: .trailing)))
                        .frame(width: g.size.width * min(1, value))
                        .shadow(color: dim ? .clear : Theme.tint.opacity(0.45), radius: 4)
                        .animation(.easeOut(duration: 0.6), value: value)
                }
            }
        }
        .frame(height: 5)
    }
}

@MainActor
final class SubtitleMenuSettings: ObservableObject {
    static let shared = SubtitleMenuSettings()
    @Published private(set) var config: SubtitlePolishConfig
    private let read: @MainActor () -> SubtitlePolishConfig
    private var observer: AnyCancellable?

    init(center: NotificationCenter = .default, read: @escaping @MainActor () -> SubtitlePolishConfig = { .current }) {
        self.read = read
        config = read()
        observer = center.publisher(for: SubtitlePolishConfig.didChangeNotification).sink { [weak self] _ in
            if Thread.isMainThread { MainActor.assumeIsolated { self?.refresh() } }
            else { Task { @MainActor in self?.refresh() } }
        }
    }

    /// A native menu rebuilt immediately after Settings closes reads live state even if its observer is still queued.
    var liveConfig: SubtitlePolishConfig { read() }

    func refresh() {
        let current = read()
        if current != config { config = current }
    }
}

private struct ItemMenu: View {
    @ObservedObject var store: DownloadStore
    @ObservedObject private var subtitleSettings = SubtitleMenuSettings.shared
    let item: Item
    var body: some View {
        let multiSelected = store.isSelected(item.id) ? store.items.filter { store.isSelected($0.id) } : []
        if multiSelected.count > 1 {
            if multiSelected.allSatisfy(\.isActive) {
                if multiSelected.contains(where: { $0.canPause && $0.status != .paused && !$0.isFailed }) {
                    Button(String(format: L("暂停所选 %d 项"), multiSelected.count)) {
                        for target in multiSelected where target.canPause && target.status != .paused && !target.isFailed {
                            store.togglePause(target)
                        }
                    }
                }
                if multiSelected.contains(where: { $0.status == .paused || $0.isFailed }) {
                    Button(String(format: L("继续所选 %d 项"), multiSelected.count)) {
                        for target in multiSelected where target.status == .paused || target.isFailed {
                            store.togglePause(target)
                        }
                    }
                }
            } else {
                let urls = multiSelected.compactMap { $0.location ?? $0.file }
                if !urls.isEmpty {
                    Button(String(format: L("在访达中显示所选 %d 项"), multiSelected.count)) {
                        NSWorkspace.shared.activateFileViewerSelecting(urls)
                    }
                }
            }
            Divider()
            Button(String(format: L("移除所选 %d 项…"), multiSelected.count)) {
                RemovalConfirm.presentBatch(multiSelected, store: store)
            }
        } else if item.fileGone {
            Button("从列表移除") { store.remove(item, moveFiles: false) }
        } else {
            if !item.isActive { Button("打开") { store.open(item) } }
            Button("在访达中显示") { store.reveal(item) }
            if !item.isActive, let folder = item.location, Self.isDirectory(folder) {
                Button("查看文件列表…") { store.folderDrawerTarget = item }
            }
            if !item.isActive, !item.fileGone, let file = item.file {
                let hasSub = SubtitlePolisher.findSubtitle(for: file) != nil
                let alreadyTranslated = SubtitlePolisher.hasTranslatedSubtitle(for: file)
                let isVideo = FileSelection.videoExt.contains(file.pathExtension.lowercased())
                if hasSub || isVideo {
                    Divider()
                    SubtitleActions(
                        store: store,
                        videoURL: file,
                        hasExternalSubtitle: hasSub,
                        menuConfig: subtitleSettings.liveConfig,
                        actionKind: item.subtitleResultStatus == .warning || item.subtitleNotice?.contains("未完成") == true
                            ? .retry : (alreadyTranslated ? .retranslate : .normal)
                    )
                    if isVideo, SubtitlePolisher.originalSourceName(for: file) != nil {
                        Button(L("导出原字幕…")) { store.exportOriginalEnglish(for: file) }
                    }
                    if isVideo, let source = SubtitlePolisher.editingSRTSource(for: file) {
                        Button(L("导出剪辑用 SRT…")) {
                            store.exportEditingSRT(from: source, video: file)
                        }
                    }
                    if isVideo, let release = MovieSubtitleLookup.Release(file.lastPathComponent) {
                        Button(L("查找在线字幕…")) {
                            store.subtitleDiscoveryTarget = .init(release: release)
                        }
                    }
                    if hasSub && isVideo {
                        Button("导出带字幕视频") { store.burnHardSubtitles(for: file) }
                    }
                    if SubtitlePolisher.hasBackup(for: file) {
                        Button("恢复原字幕") { store.restoreSubtitles(for: file) }
                    }
                }
            }
            if item.isFailed {
                Button(LinkKind.douyinBrowserURL(item.link) != nil ? L("在浏览器打开") : L("重试")) { store.retry(item) }
                if Diagnostics.failureMessage(for: item) != nil {
                    Button("导出脱敏诊断…") { store.exportDiagnostics(for: item) }
                }
                if let message = Diagnostics.failureMessage(for: item), let video = store.feedbackVideoLink(for: item) {
                    if VideoRestriction.match(message)?.offersOriginal == true {
                        Button("在 YouTube 打开") { NSWorkspace.shared.open(video.officialURL) }
                    }
                    Button("复制 YouTube 视频链接") {
                        let link = video.officialURL.absoluteString
                        store.markSeen([link])
                        AppInfo.copy(link)
                        store.notice = L("已复制视频链接，不含播放列表参数")
                    }
                    .help("仅复制当前视频地址，不含播放列表和跟踪参数。")
                }
            } else if item.canPause, item.isActive {
                Button(item.status == .paused ? L("继续") : L("暂停")) { store.togglePause(item) }
            }
            if item.canStream { Button("边下边播") { store.playWhileDownloading(item) } }
            if case .engine = item.source, item.isActive {
                Button("重新检查已下载文件") { store.reverify(item) }
                    .disabled(item.checking)
            }
            if item.isThunder {
                if !item.isActive, let file = item.file, ThunderBridge.installed,
                   FileSelection.videoExt.contains(file.pathExtension.lowercased()) || SubtitlePolisher.findSubtitle(for: file) != nil {
                    Divider()
                }
                if item.thunderGone != nil { Button("重新交给迅雷") { store.retry(item) } }
                if ThunderBridge.installed { Button("在迅雷中查看") { store.openThunder() } }
                if item.isActive {
                    Button("收回到闪电（保留迅雷已下的部分）") { store.reclaimFromThunder(item) }
                    if item.thunderHasOriginal { Button("不用迅雷，从闪电原来的进度接着下") { store.restoreOriginalFromThunder(item) } }
                    Button("改交云盘离线（PikPak）") { store.sendToCloud(item) }
                }
            }
            if item.isActive, !item.link.isEmpty, item.origin == "磁力" || item.origin == "种子文件" {
                Button(ThunderBridge.installed ? L("用迅雷下载") : L("用迅雷下载（需先安装迅雷）…")) { store.handToThunder(item) }
                Button("交给云盘离线（PikPak，会消耗代理流量）") { store.sendToCloud(item) }
            }
            Divider()
            Button("移除…") { store.removalTarget = item }
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }
}

// MARK: - 已完成 / 分类

private struct SubtitleActions: View {
    enum ActionKind { case normal, retry, retranslate }
    let store: DownloadStore
    let videoURL: URL
    var hasExternalSubtitle = true
    var menuConfig: SubtitlePolishConfig? = nil
    var actionKind: ActionKind = .normal
    @ObservedObject private var subtitleSettings = SubtitleMenuSettings.shared

    var body: some View {
        let shownConfig = menuConfig ?? subtitleSettings.liveConfig
        let mode = SubtitleMode.translate
        let baseLabel: String = switch actionKind {
        case .normal: mode.label
        case .retry: L("重试 AI 翻译")
        case .retranslate: L("重新 AI 翻译")
        }
        let title = (shownConfig.isConfiguredForAI || shownConfig.canRequestKey) ? baseLabel + " · " + shownConfig.newTaskServiceLabel : baseLabel
        Button(title) {
            let config = SubtitlePolishConfig.current
            guard shownConfig.matchesMenuService(config) else {
                subtitleSettings.refresh()
                store.notice = L("字幕服务已切换，请重新打开菜单再确认。")
                return
            }
            let keepPrevious = actionKind != .normal
            if keepPrevious, !config.isConfiguredForAI && !config.canRequestKey {
                store.notice = L("请先在设置中配置当前字幕服务。")
                return
            }
            if keepPrevious, config.isConfiguredForAI, !config.usesLocalEndpoint {
                let confirm = NSAlert()
                confirm.messageText = L("用当前服务重新翻译？") + " · " + config.menuServiceLabel
                confirm.informativeText = config.usageNotice
                confirm.addButton(withTitle: L("继续翻译"))
                confirm.addButton(withTitle: L("取消"))
                guard confirm.runModal() == .alertFirstButtonReturn else { return }
            }
            Task {
                if actionKind == .normal, FileSelection.videoExt.contains(videoURL.pathExtension.lowercased()) {
                    let video = videoURL
                    let track = await Task.detached(priority: .userInitiated) {
                        SubtitlePolisher.embeddedSimplifiedTrack(for: video)
                    }.value
                    if track != nil {
                        let existing = NSAlert()
                        existing.messageText = L("视频已有内嵌简体中文字幕")
                        existing.informativeText = L("只想看中文，可在播放器里选择原轨，或导出一份。需要生成双语时，选择继续翻译。")
                        existing.addButton(withTitle: L("导出原中文字幕"))
                        existing.addButton(withTitle: L("继续翻译"))
                        existing.addButton(withTitle: L("取消"))
                        switch existing.runModal() {
                        case .alertFirstButtonReturn:
                            store.exportEmbeddedChinese(for: video)
                            return
                        case .alertSecondButtonReturn:
                            break
                        default:
                            return
                        }
                    }
                }
                guard config.matchesMenuService(SubtitlePolishConfig.current) else {
                    store.notice = L("字幕服务已切换，请重新打开菜单再确认。")
                    return
                }
                let entered = SubtitleKeyPrompt.forUserAction(config, manual: true)
                if config.canRequestKey && !entered.isConfiguredForAI {
                    store.notice = SubtitlePolishConfig.permissionHint
                    return
                }
                let needsLocalWarning: Bool
                if actionKind != .retry && entered.isConfiguredForAI && entered.usesLocalEndpoint {
                    needsLocalWarning = await SubtitlePolisher.isLongLocalTranslation(for: videoURL)
                } else { needsLocalWarning = false }
                guard entered.matchesMenuService(SubtitlePolishConfig.current) else {
                    subtitleSettings.refresh()
                    store.notice = L("字幕服务已切换，请重新打开菜单再确认。")
                    return
                }
                if !needsLocalWarning {
                    store.polishSubtitles(for: videoURL, mode: mode, config: entered, preservePreviousTranslation: keepPrevious)
                    return
                }
                let alert = NSAlert()
                alert.messageText = L("本机翻译可能需要较长时间")
                alert.informativeText = L("可以继续在本机处理。使用 DeepSeek 会发送字幕文本，服务商可能按用量计费。")
                alert.addButton(withTitle: L("继续本机翻译"))
                alert.addButton(withTitle: L("字幕 API 设置"))
                alert.addButton(withTitle: L("取消"))
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    guard entered.matchesMenuService(SubtitlePolishConfig.current) else {
                        subtitleSettings.refresh()
                        store.notice = L("字幕服务已切换，请重新打开菜单再确认。")
                        return
                    }
                    store.polishSubtitles(for: videoURL, mode: mode, config: entered, preservePreviousTranslation: keepPrevious)
                case .alertSecondButtonReturn:
                    SettingsNavigation.shared.open(.subtitles)
                default: break
                }
            }
        }
        .help(shownConfig.usageNotice)
    }
}

struct DonePage: View {
    @ObservedObject var store: DownloadStore
    let items: [Item]
    var subtitle: String?       // 分类页里「已完成」小标题；页面标题在窗口工具栏
    var rowLayout = true
    @State private var hoveredID: String?
    private var selectedItems: [Item] { items.filter { store.selectedIDs.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let subtitle { Text(subtitle).font(.system(size: 15, weight: .semibold)).padding(.bottom, 10) }
            if selectedItems.count > 1 {
                HStack(spacing: 10) {
                    Text(String(format: L("已选 %d 项"), selectedItems.count))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .monospacedDigit()
                    Spacer()
                    BatchActionButton(title: L("访达显示"), symbol: "folder") {
                        let urls = selectedItems.compactMap { $0.location ?? $0.file }
                        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                    }
                    BatchActionButton(title: L("移除"), symbol: "trash", emphasized: true) {
                        RemovalConfirm.presentBatch(selectedItems, store: store)
                    }
                    BatchCloseButton { store.clearSelection() }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
                .padding(.bottom, 10)
            }
            if items.isEmpty {
                Text("暂无").font(.system(size: 14)).foregroundStyle(Theme.sub)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 80)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { store.clearSelection() }
                            if rowLayout {
                                LazyVStack(spacing: 0) {
                                    ForEach(items) { DoneRow(store: store, item: $0, siblings: items, hoveredID: $hoveredID).id($0.id) }
                                }
                                .padding(.bottom, 24)
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 196, maximum: 240), spacing: 18, alignment: .top)], spacing: 22) {
                                    ForEach(items) { DoneCard(store: store, item: $0, siblings: items).id($0.id) }
                                }
                                .padding(.bottom, 24)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 500, alignment: .topLeading)
                    }
                    .onHover { if !$0 { hoveredID = nil } }
                    .onDisappear { hoveredID = nil }
                    .modifier(ScrollToTask(store: store, ids: items.map(\.id), proxy: proxy))
                }
            }
        }
    }
}

private struct DoneRow: View {
    @Environment(\.focusTaskList) private var focusTaskList
    @ObservedObject var store: DownloadStore
    let item: Item
    let siblings: [Item]
    @Binding var hoveredID: String?
    private var hovering: Bool { hoveredID == item.id }
    private var selected: Bool { store.isSelected(item.id) }
    var body: some View {
        HStack(spacing: 14) {
            Thumb(thumbs: store.thumbs, item: item, width: 112)
                .opacity(item.fileGone ? 0.85 : 1)
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    Text(item.title).font(.system(size: 14.5, weight: .medium))
                        .lineLimit(1).truncationMode(.middle).help(item.rawTitle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if !item.fileGone {
                            CircleIconButton(symbol: "folder", help: L("在访达中显示")) { store.clearSelection(); store.reveal(item) }
                        }
                        CircleIconButton(symbol: "trash", help: L("移除")) { store.clearSelection(); store.removalTarget = item }
                    }
                    .frame(width: 66, alignment: .trailing)
                    .opacity(hovering || (selected && store.selectedIDs.count <= 1) ? 1 : 0)
                    .allowsHitTesting(hovering || (selected && store.selectedIDs.count <= 1))
                    if let proc = item.localProcessing {
                        Text("\(proc.label) \(Int(proc.progress * 100))%")
                            .font(.system(size: 12.5, weight: .medium)).monospacedDigit()
                            .foregroundStyle(Theme.tint)
                            .fixedSize()
                    } else {
                        Text(item.fileGone ? L("文件不在原位置") : L("已完成"))
                            .font(.system(size: 12.5)).foregroundStyle(Theme.sub)
                            .fixedSize()
                    }
                }
                HStack(spacing: 8) {
                    if let proc = item.localProcessing, let detail = proc.detail, !detail.isEmpty {
                        Text(detail).foregroundStyle(Theme.tint).lineLimit(1)
                    } else {
                        if let cleanupNotice = item.cleanupNotice {
                            Text(cleanupNotice).lineLimit(1).help(cleanupNotice)
                        }
                        if let subtitleNotice = item.subtitleNotice {
                            Text(subtitleNotice).lineLimit(1).help(subtitleNotice)
                        }
                    }
                    if !item.origin.isEmpty { Text(L(item.origin)) }
                    if item.total > 0 { Text(item.total.bytesText) }
                    if item.createdAt != .distantPast {
                        Text("添加于 " + item.createdAt.formatted(.dateTime.month().day().hour().minute()))
                    }
                }
                .font(.system(size: 12.5)).foregroundStyle(Theme.sub).lineLimit(1)
                if let proc = item.localProcessing {
                    ProgressBar(value: proc.progress, dim: false)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
        .background(selectionShape.fill(selected ? Theme.tint.opacity(0.13) : (hovering ? Color.primary.opacity(0.05) : .clear)))
        .overlay(alignment: .top) {
            if selected && prevSelected {
                Rectangle().fill(Theme.tint.opacity(0.26)).frame(height: 0.75).padding(.horizontal, 10)
            }
        }
        .contentShape(Rectangle())
        .onHover { isOver in
            if isOver { hoveredID = item.id }
            else if hoveredID == item.id { hoveredID = nil }
        }
        .onTapGesture(count: 2) { store.primaryAction(item) }
        .simultaneousGesture(TapGesture().onEnded {
            let flags = NSEvent.modifierFlags
            focusTaskList()
            store.selectItem(item.id, in: siblings, command: flags.contains(.command), shift: flags.contains(.shift))
        })
        .contextMenu {
            ItemMenu(store: store, item: item)
                .onAppear {
                    if !store.isSelected(item.id) { store.clearSelection() }
                }
        }
        .help(CompletedFileAction.rowTooltip(for: item))
    }

    private var prevSelected: Bool {
        guard selected, let idx = siblings.firstIndex(where: { $0.id == item.id }), idx > 0 else { return false }
        return store.isSelected(siblings[idx - 1].id)
    }

    private var nextSelected: Bool {
        guard selected, let idx = siblings.firstIndex(where: { $0.id == item.id }), idx + 1 < siblings.count else { return false }
        return store.isSelected(siblings[idx + 1].id)
    }

    private var selectionShape: UnevenRoundedRectangle {
        let top: CGFloat = (selected && prevSelected) ? 0 : 10
        let bottom: CGFloat = (selected && nextSelected) ? 0 : 10
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom,
            topTrailingRadius: top,
            style: .continuous
        )
    }

}

private struct DoneCard: View {
    @Environment(\.focusTaskList) private var focusTaskList
    @ObservedObject var store: DownloadStore
    let item: Item
    let siblings: [Item]
    private var selected: Bool { store.isSelected(item.id) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { g in Thumb(thumbs: store.thumbs, item: item, width: g.size.width) }
                .aspectRatio(16 / 9, contentMode: .fit)
                .opacity(item.fileGone ? 0.85 : 1)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Theme.tint,
                                      lineWidth: selected ? 3 : (store.flashID == item.id ? 2 : 0))
                }
                .animation(.easeInOut(duration: 0.45), value: store.flashID == item.id)
            Text(item.title).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.middle).padding(.top, 8).help(item.rawTitle)
            HStack(spacing: 10) {
                if item.fileGone {
                    Text("文件已删除")
                } else {
                    Text(item.total.bytesText)
                    Text(L(item.origin))
                    if let cleanupNotice = item.cleanupNotice {
                        Image(systemName: "icloud").help(cleanupNotice).accessibilityLabel(cleanupNotice)
                    }
                    if let subtitleNotice = item.subtitleNotice {
                        Image(systemName: "captions.bubble").help(subtitleNotice).accessibilityLabel(subtitleNotice)
                    }
                }
            }
            .font(.system(size: 12.5)).foregroundStyle(Theme.sub).padding(.top, 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { store.primaryAction(item) }
        .simultaneousGesture(TapGesture().onEnded {
            let flags = NSEvent.modifierFlags
            focusTaskList()
            store.selectItem(item.id, in: siblings, command: flags.contains(.command), shift: flags.contains(.shift))
        })
        .contextMenu {
            ItemMenu(store: store, item: item)
                .onAppear {
                    if !store.isSelected(item.id) { store.clearSelection() }
                }
        }
        .help(CompletedFileAction.rowTooltip(for: item))
    }
}

/// 文件夹 / 合集任务的文件抽屉：支持 ⌘ / Shift 多选、批量在访达中显示、复制路径和字幕润色。
private struct FolderDrawerSheet: View {
    @ObservedObject var store: DownloadStore
    let title: String
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var selected: Set<URL> = []
    @State private var lastSelected: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(folder.path).font(.system(size: 11.5)).foregroundStyle(Theme.sub).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Text(String(localized: "共 \(files.count) 个文件，已选 \(selected.count) 项"))
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                Spacer()
                Button(selected.count == files.count && !files.isEmpty ? L("取消全选") : L("全选")) {
                    if selected.count == files.count { selected.removeAll() } else { selected = Set(files) }
                }.buttonStyle(.bordered).controlSize(.small)
                Button("在访达中显示") {
                    let targets = selected.isEmpty ? [folder] : Array(selected)
                    NSWorkspace.shared.activateFileViewerSelecting(targets)
                }.buttonStyle(.bordered).controlSize(.small)
                Button("复制路径") {
                    let targets = selected.isEmpty ? [folder] : files.filter { selected.contains($0) }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(targets.map(\.path).joined(separator: "\n"), forType: .string)
                    store.notice = L("已复制路径")
                }.buttonStyle(.bordered).controlSize(.small)
            }

            List {
                ForEach(files, id: \.self) { file in
                    let isSel = selected.contains(file)
                    HStack(spacing: 10) {
                        Image(systemName: isSel ? "checkmark.circle.fill" : "doc")
                            .foregroundStyle(isSel ? Theme.tint : Theme.sub)
                        Text(file.lastPathComponent)
                            .font(.system(size: 13))
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), size > 0 {
                            Text(size.bytesText).font(.system(size: 11.5)).foregroundStyle(Theme.sub)
                        }
                        if SubtitlePolisher.findSubtitle(for: file) != nil {
                            Menu(L("字幕处理")) { SubtitleActions(store: store, videoURL: file) }
                                .menuStyle(.borderedButton).controlSize(.mini).fixedSize()
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { NSWorkspace.shared.open(file) }
                    .simultaneousGesture(TapGesture().onEnded {
                        let flags = NSEvent.modifierFlags
                        if flags.contains(.shift), let anchor = lastSelected,
                           let a = files.firstIndex(of: anchor), let b = files.firstIndex(of: file) {
                            selected.formUnion(files[min(a, b)...max(a, b)])
                        } else if flags.contains(.command) {
                            if selected.contains(file) { selected.remove(file) } else { selected.insert(file) }
                        } else {
                            selected = [file]
                        }
                        lastSelected = file
                    })
                }
            }
            .listStyle(.inset)
            .background(Color.clear.contentShape(Rectangle()).onTapGesture { selected.removeAll() })
        }
        .padding(16)
        .frame(minWidth: 540, minHeight: 380)
        .onAppear { loadFiles() }
    }

    private func loadFiles() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return }
        var list: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                list.append(url)
            }
        }
        files = list.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

/// 分类页：进行中的用任务行，下完的用画面卡片
private struct CategoryPage: View {
    @ObservedObject var store: DownloadStore
    let category: Category
    @AppStorage("completedRowLayout") private var rowLayout = true
    var body: some View {
        let all = store.items(in: category)
        let active = all.filter(\.isActive)
        VStack(alignment: .leading, spacing: 0) {
            if !active.isEmpty {
                Text("进行中").font(.system(size: 15, weight: .semibold)).padding(.bottom, 6)
                ForEach(active) { TaskRow(store: store, item: $0) }
                Spacer().frame(height: 20)
                DonePage(store: store, items: all.filter { !$0.isActive }, subtitle: L("已完成"), rowLayout: rowLayout)
            } else {
                DonePage(store: store, items: all, rowLayout: rowLayout).padding(.top, 8)
            }
        }
    }
}

// MARK: - 新建下载

private struct NewDownloadSheet: View {
    @ObservedObject var store: DownloadStore
    var body: some View {
        let links = LinkKind.pastedLinks(from: store.newLinksText)
        let hasBaiduShare = links.contains { LinkKind.baiduShareURL($0) != nil }
        let singleWeChat = links.count == 1 && links.first.map(LinkKind.isWeChatChannelShare) == true
        VStack(alignment: .leading, spacing: 14) {
            Text("新建下载").font(.system(size: 15, weight: .semibold))
            TextEditor(text: $store.newLinksText)
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 120)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.faint))
                .overlay(alignment: .topLeading) {
                    if store.newLinksText.isEmpty {
                        Text(L("粘贴磁力、网盘分享、直链或视频网页链接")).font(.system(size: 12.5)).foregroundStyle(Theme.sub)
                            .padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false)
                    }
                }
            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(links.prefix(5), id: \.self) { l in
                        let kind = LinkKind.of(l)
                        let baiduShare = LinkKind.baiduShareURL(l) != nil
                        let weChatShare = LinkKind.isWeChatChannelShare(l)
                        HStack(spacing: 8) {
                            Text(baiduShare ? L("网盘分享") : weChatShare ? L("微信视频号") : label(kind)).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.sub).frame(width: 64, alignment: .leading)
                            Text(baiduShare ? L("百度网盘分享文件") : DownloadStore.displayName(l)).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if !baiduShare {
                                Text("存到 " + folderName(weChatShare ? .videoSite : kind)).font(.system(size: 11)).foregroundStyle(Theme.sub)
                            }
                        }
                    }
                    if links.count > 5 { Text("等 \(links.count) 个链接").font(.system(size: 11)).foregroundStyle(Theme.sub) }
                }
            }
            HStack {
                Spacer()
                Button("取消") { store.showNewSheet = false }.keyboardShortcut(.cancelAction)
                // 开着确认框时下一步是确认框（选位置、种子文件、视频画质）
                Button(singleWeChat ? L("下载视频号") : NewTaskPanels.ask || hasBaiduShare ? L("下一步") : links.count > 1 ? String(localized: "下载 \(links.count) 项") : L("下载")) { store.submitNewSheet() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Theme.tint)
                    .disabled(links.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if store.newLinksText.isEmpty, let s = NSPasteboard.general.string(forType: .string), !LinkKind.pastedLinks(from: s).isEmpty {
                store.newLinksText = s
            }
        }
    }
    private func label(_ k: LinkKind?) -> String {
        switch k {
        case .magnet: L("磁力")
        case .torrentFile: L("种子文件")
        case .ed2k: "ed2k"
        case .videoSite: L("视频网站")
        case .http: L("直链")
        case nil: L("无法识别")
        }
    }
    private func folderName(_ k: LinkKind?) -> String { k.map { Folders.displayName(Folders.directory(for: $0)) } ?? "—" }
}

// MARK: - 回收站

private struct TrashPage: View {
    @ObservedObject var store: DownloadStore
    @State private var confirmClear = false
    @Binding var selection: TrashSelection
    @Binding var pendingRemoval: [String]

    private var currentSelection: [String] {
        selection.removableIDs(in: store.removedRecords)
    }

    private var selectedRecords: [DownloadStore.RemovedRecord] {
        store.removedRecords.filter { selection.ids.contains($0.id) && $0.moveResult != .pending }
    }

    private func requestBatchRemoval(_ id: String? = nil) {
        let selected = currentSelection
        guard !selected.isEmpty, id.map(selected.contains) ?? true else { return }
        pendingRemoval = selected
    }

    private func select(_ id: String) {
        let event = NSApp.currentEvent
        let flags = (event?.type == .leftMouseUp || event?.type == .leftMouseDown)
            ? (event?.modifierFlags ?? NSEvent.modifierFlags) : NSEvent.modifierFlags
        selection.click(id, ordered: store.removedRecords.map(\.id),
                        shift: flags.contains(.shift), command: flags.contains(.command))
    }
    @AppStorage("completedRowLayout") private var rowLayout = true
    var body: some View {
        let selectedCount = currentSelection.count
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("移除的任务保留在这里，可以重新下载或找到文件").font(.system(size: 14)).foregroundStyle(Theme.sub)
                Spacer()
                if selectedCount > 0 {
                    Text(String(format: L("已选 %d 项"), selectedCount))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    if selectedRecords.contains(where: \.hasDownloadLink) {
                        BatchActionButton(title: L("重新下载"), symbol: "arrow.clockwise") {
                            for record in selectedRecords where record.hasDownloadLink { store.redownload(record) }
                        }
                    }
                    if selectedRecords.contains(where: { $0.revealURL != nil }) {
                        BatchActionButton(title: L("在访达中显示"), symbol: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting(selectedRecords.compactMap(\.revealURL))
                        }
                    }
                    BatchActionButton(title: L("删除所选记录…"), symbol: "trash", emphasized: true) { requestBatchRemoval() }
                    BatchCloseButton { selection.pickOnly(nil) }
                }
                if !store.removedRecords.isEmpty {
                    // 系统按钮的浅灰底在暖色背景上看不出来（10-29 用户反馈）：同「新建下载」的橙底白字，不另起红色系
                    Button { confirmClear = true } label: {
                        Label("清空回收站", systemImage: "trash").labelStyle(.titleAndIcon).font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.vertical, 12)
            .alert(L("清空回收站？"), isPresented: $confirmClear) {
                Button("清空", role: .destructive) { store.clearRecords() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("\(store.removedRecords.count) 条记录将被删除，之后不能再从这里重新下载。已下载的文件不受影响。")
            }
            if store.removedRecords.isEmpty {
                Text("回收站是空的").font(.system(size: 14)).foregroundStyle(Theme.sub)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 80)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        if rowLayout {
                            let records = store.removedRecords
                            LazyVStack(spacing: 0) {
                                ForEach(Array(records.enumerated()), id: \.element.id) { idx, r in
                                    TrashRow(store: store, r: r, isSelected: selection.ids.contains(r.id),
                                                 selectedCount: selectedCount, select: { select(r.id) },
                                                 batchRemove: { requestBatchRemoval(r.id) }).id(r.id)
                                    if idx < records.count - 1 {
                                        Rectangle()
                                            .fill(Theme.line.opacity(0.65))
                                            .frame(height: 0.75)
                                            .padding(.leading, 58)
                                            .padding(.trailing, 10)
                                    }
                                }
                            }
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 196, maximum: 240), spacing: 18)], spacing: 18) {
                                ForEach(store.removedRecords) { r in
                                    TrashCard(store: store, r: r, isSelected: selection.ids.contains(r.id),
                                              selectedCount: selectedCount, select: { select(r.id) },
                                              batchRemove: { requestBatchRemoval(r.id) }).id(r.id)
                                }
                            }
                        }
                    }
                    .onChange(of: selection.cursor) {
                        if let cursor = selection.cursor { proxy.scrollTo(cursor) }
                    }
                }
            }
        }
        .onChange(of: store.removedRecords.map(\.id)) {
            selection.retain(in: store.removedRecords.map(\.id))
        }
        .alert(
            L("删除所选回收站记录？"),
            isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } }),
            presenting: pendingRemoval
        ) { ids in
            Button("删除记录", role: .destructive) {
                store.deleteRecords(withIDs: Set(ids))
                selection.pickOnly(nil)
            }
            Button("取消", role: .cancel) {}
        } message: { ids in
            Text("\(ids.count) 条记录将被删除，之后不能再从这里重新下载。已下载的文件不受影响。")
        }
    }
}

private struct TrashFileIcon: View {
    let title: String
    let origin: String

    @Environment(\.colorScheme) private var colorScheme

    private var appearance: (top: Color, bottom: Color, symbol: String) {
        let ext = (title as NSString).pathExtension.lowercased()
        if ["dmg", "pkg", "iso", "app", "msi", "exe"].contains(ext) {
            return (Color(red: 0.24, green: 0.58, blue: 0.98), Color(red: 0.14, green: 0.42, blue: 0.86),
                    ext == "dmg" || ext == "iso" ? "opticaldiscdrive.fill" : "shippingbox.fill")
        }
        if ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz"].contains(ext) {
            return (Color(red: 0.14, green: 0.72, blue: 0.68), Color(red: 0.06, green: 0.54, blue: 0.54), "doc.zipper")
        }
        if ["mp3", "wav", "m4a", "flac", "aac", "ogg", "opus", "aiff"].contains(ext) {
            return (Color(red: 0.92, green: 0.36, blue: 0.62), Color(red: 0.72, green: 0.22, blue: 0.50), "waveform")
        }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "md", "txt", "epub"].contains(ext) {
            return (Color(red: 0.94, green: 0.38, blue: 0.32), Color(red: 0.78, green: 0.24, blue: 0.22), "doc.text.fill")
        }
        if ["jpg", "jpeg", "png", "webp", "heic", "gif", "bmp", "svg"].contains(ext) {
            return (Color(red: 0.20, green: 0.76, blue: 0.56), Color(red: 0.10, green: 0.58, blue: 0.42), "photo.fill")
        }
        if FileSelection.videoExt.contains(ext) || ["B站", "YouTube", "抖音", "小红书", "视频号", "X"].contains(origin) {
            return (Color(red: 0.98, green: 0.64, blue: 0.16), Color(red: 0.90, green: 0.46, blue: 0.06), "film.fill")
        }
        if origin.contains("百度网盘") {
            return (Color(red: 0.16, green: 0.60, blue: 1.00), Color(red: 0.06, green: 0.42, blue: 0.90), title.contains("个文件") ? "folder.fill" : "icloud.fill")
        }
        if origin.contains("阿里云盘") {
            return (Color(red: 0.50, green: 0.42, blue: 1.00), Color(red: 0.34, green: 0.26, blue: 0.88), title.contains("个文件") ? "folder.fill" : "icloud.fill")
        }
        if origin.contains("夸克") {
            return (Color(red: 0.12, green: 0.68, blue: 0.96), Color(red: 0.04, green: 0.50, blue: 0.82), title.contains("个文件") ? "folder.fill" : "icloud.fill")
        }
        if origin.contains("网盘") || origin.contains("云盘") {
            return (Color(red: 0.42, green: 0.50, blue: 0.98), Color(red: 0.28, green: 0.36, blue: 0.84), "icloud.fill")
        }
        if origin == "磁力" || origin == "种子文件" || origin == "迅雷" {
            return (Color(red: 0.44, green: 0.52, blue: 0.96), Color(red: 0.30, green: 0.38, blue: 0.84), "arrow.down.circle.fill")
        }
        return (Color(red: 0.98, green: 0.64, blue: 0.16), Color(red: 0.90, green: 0.46, blue: 0.06), "doc.fill")
    }

    var body: some View {
        let style = appearance
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(LinearGradient(colors: [style.top, style.bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 36, height: 36)
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.36), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            )
            .overlay {
                Image(systemName: style.symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
            }
            .shadow(color: style.bottom.opacity(colorScheme == .dark ? 0.35 : 0.22), radius: 4, y: 2)
    }
}

private struct TrashRow: View {
    @Environment(\.focusTaskList) private var focusTaskList
    @ObservedObject var store: DownloadStore
    let r: DownloadStore.RemovedRecord
    let isSelected: Bool
    let selectedCount: Int
    let select: () -> Void
    let batchRemove: () -> Void
    @State private var hovering = false
    var body: some View {
        let reveal = r.revealURL
        let exists = reveal != nil
        HStack(spacing: 12) {
            TrashFileIcon(title: r.title, origin: r.origin)
            VStack(alignment: .leading, spacing: 4) {
                Text(r.title).font(.system(size: 14.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 10) {
                    Text(L(r.origin))
                    if r.size > 0 { Text(r.size.bytesText) }
                    Text(r.removedAt.formatted(date: .abbreviated, time: .shortened) + L(" 移除"))
                    Text(r.stateLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(exists ? Theme.tint : Theme.sub)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(exists ? Theme.tint.opacity(0.10) : Theme.faint))
                }
                .font(.system(size: 12.5)).foregroundStyle(Theme.sub).lineLimit(1)
            }
            Spacer()
            RemovedRecordButtons(store: store, record: r)
                .opacity(selectedCount <= 1 && (hovering || isSelected) ? 1 : 0)
                .allowsHitTesting(selectedCount <= 1 && (hovering || isSelected))
                .accessibilityHidden(!(selectedCount <= 1 && (hovering || isSelected)))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.tint.opacity(isSelected ? 0.12 : (hovering ? 0.04 : 0))))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { focusTaskList(); select() }
        .contextMenu {
            if isSelected && selectedCount > 1 && r.moveResult != .pending {
                Button("删除所选记录…", action: batchRemove)
            } else {
                RemovedRecordMenu(store: store, record: r)
            }
        }
    }
}

private struct TrashCard: View {
    @Environment(\.focusTaskList) private var focusTaskList
    @ObservedObject var store: DownloadStore
    let r: DownloadStore.RemovedRecord
    let isSelected: Bool
    let selectedCount: Int
    let select: () -> Void
    let batchRemove: () -> Void
    @State private var hovering = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "doc.fill").font(.system(size: 26)).foregroundStyle(Theme.sub)
                .frame(maxWidth: .infinity, minHeight: 88)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.faint))
            Text(r.title).font(.system(size: 14, weight: .medium)).lineLimit(2).help(r.title)
            Text(r.origin + (r.size > 0 ? " · " + r.size.bytesText : ""))
                .font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(1)
            Text(r.stateLabel)
                .font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(1)
            RemovedRecordButtons(store: store, record: r)
                .opacity(selectedCount <= 1 && (hovering || isSelected) ? 1 : 0)
                .allowsHitTesting(selectedCount <= 1 && (hovering || isSelected))
                .accessibilityHidden(!(selectedCount <= 1 && (hovering || isSelected)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.tint.opacity(isSelected ? 0.12 : (hovering ? 0.04 : 0))))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { focusTaskList(); select() }
        .contextMenu {
            if isSelected && selectedCount > 1 && r.moveResult != .pending {
                Button("删除所选记录…", action: batchRemove)
            } else {
                RemovedRecordMenu(store: store, record: r)
            }
        }
    }
}

private struct RemovedRecordButtons: View {
    let store: DownloadStore
    let record: DownloadStore.RemovedRecord

    var body: some View {
        HStack(spacing: 6) {
            if record.hasDownloadLink {
                CircleIconButton(symbol: "arrow.clockwise", help: L("重新下载")) { store.redownload(record) }
            }
            if record.revealURL != nil {
                CircleIconButton(symbol: "folder", help: L("在访达中显示")) { store.revealRemovedRecord(record) }
            }
            CircleIconButton(symbol: "trash", help: L("从回收站删除这条记录")) { store.deleteRecord(record) }
        }
    }
}

private struct RemovedRecordMenu: View {
    let store: DownloadStore
    let record: DownloadStore.RemovedRecord

    var body: some View {
        if record.hasDownloadLink { Button("重新下载") { store.redownload(record) } }
        if record.revealURL != nil { Button("在访达中显示") { store.revealRemovedRecord(record) } }
        if record.hasDownloadLink || record.revealURL != nil { Divider() }
        Button("从回收站删除") { store.deleteRecord(record) }
    }
}
