import AppKit
import SwiftUI

private final class DownloadConfirmationPanel: NSPanel {
    var onUserClose: (() -> Void)?
    override func close() {
        if let onUserClose { onUserClose() } else { super.close() }
    }
}

/// 新建任务确认框（参考迅雷）：浏览器、复制即弹、粘贴、拖入进来的链接都先到这里，
/// 看清名字、大小、存哪、剩余空间，种子可以勾选文件，再开始下载。
/// 「以后不再询问」后直接下载，偏好设置里可改回。
@MainActor
final class NewTaskPanels {
    static let shared = NewTaskPanels()
    static let askKey = "confirmNewTask"
    static var ask: Bool {
        get { UserDefaults.standard.object(forKey: askKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: askKey) }
    }

    private var panels: [NSPanel] = []
    /// 每个框是为哪些链接开的：同一批链接再来时只把已有的框提到前面
    /// （11-06 浏览器里别的扩展反复重试同一个下载，一次弹出几十个框）
    private var panelLinks: [ObjectIdentifier: [String]] = [:]

    private var cancelledLinks: [String: Date] = [:]

    func resetHandoffCancellation(for link: String) {
        cancelledLinks.removeValue(forKey: DownloadStore.linkKey(link))
    }

    func handoffState(for link: String) -> String? {
        let key = DownloadStore.linkKey(link)
        if panels.contains(where: { panel in
            panelLinks[ObjectIdentifier(panel)]?.contains(where: { DownloadStore.linkKey($0) == key }) == true
        }) { return "pending" }
        if let cancelled = cancelledLinks[key], Date().timeIntervalSince(cancelled) < 600 {
            return "cancelled"
        }
        return nil
    }

    private func bringForward(_ panel: NSPanel) {
        // 只把确认窗带到当前桌面，不改变主窗口或整个 App 的空间行为。
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        if !panel.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// 收掉所有确认框：重复链接时要把用户带回列表看那条任务，框还浮在上面就挡住了
    func dismissAll() {
        for p in panels { p.orderOut(nil) }
        panels.removeAll()
        panelLinks.removeAll()
    }

    /// 打开设置窗口时降低确认框层级，避免浮动窗口遮挡设置页
    func lowerPanelsForSettings() {
        for p in panels { p.level = .normal }
    }

    func present(links: [String], headers: [String: String], name: String?, store: DownloadStore, forceVideo: Bool = false, knownSize: Int64? = nil, restoreID: String? = nil, forceNew: Bool = false) {
        if let open = panels.first(where: { panelLinks[ObjectIdentifier($0)] == links }) {
            bringForward(open)
            return
        }
        let model = NewTaskModel(links: links, headers: headers, name: name, store: store, forceVideo: forceVideo, knownSize: knownSize, forceNew: forceNew)
        model.restoreID = restoreID
        let panel = DownloadConfirmationPanel(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panelLinks[ObjectIdentifier(panel)] = links
        cancelledLinks = cancelledLinks.filter { Date().timeIntervalSince($0.value) < 600 }
        for link in links { cancelledLinks.removeValue(forKey: DownloadStore.linkKey(link)) }
        model.close = { [weak self, weak panel] in
            panel?.orderOut(nil)
            self?.panels.removeAll { $0 === panel }
            if let panel { self?.panelLinks[ObjectIdentifier(panel)] = nil }
        }
        model.cancel = { [weak self, weak model] in
            for link in links { self?.cancelledLinks[DownloadStore.linkKey(link)] = Date() }
            model?.close()
        }
        panel.onUserClose = { [weak model] in model?.cancel() }
        let host = NSHostingView(rootView: NewTaskView(model: model))
        panel.contentView = host
        panel.title = L("新建下载任务")
        panel.titleVisibility = .hidden  // 标题画在内容里居中，和迅雷一致
        panel.titlebarAppearsTransparent = true
        panel.collectionBehavior.insert(.moveToActiveSpace)
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false  // 切回浏览器时框别消失，否则以为没反应
        panel.setContentSize(host.fittingSize)
        panel.center()
        // 连续来了几个，错开一点，别叠在一起看不出来
        if let last = panels.last { panel.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24)) }
        panels.append(panel)
        bringForward(panel)
    }
}

@MainActor
final class NewTaskModel: ObservableObject {
    enum SubtitleAvailability { case checking, available, unavailable, unknown }

    let links: [String]
    let headers: [String: String]
    let kind: LinkKind?
    let forceVideo: Bool
    let forceNew: Bool
    weak var store: DownloadStore?
    var restoreID: String?
    var close: () -> Void = {}
    var cancel: () -> Void = {}

    @Published var title: String {
        didSet { needsYouTubeTitle = false }
    }
    private var needsYouTubeTitle = false
    @Published var size: Int64 = 0
    @Published var files: [EngineTask.Meta.File] = []
    @Published var selected = Set<Int>()
    @Published var resolving = false
    @Published var resolveFailed = false
    @Published var dir: URL
    @Published var dontAsk = false
    @Published var video = VideoOptions.current
    @Published var subtitleChoice: VideoOptions.SubtitleChoice = .none
    @Published private(set) var subtitleAvailability = SubtitleAvailability.checking
    @Published var subtitleConfig = SubtitlePolishConfig.current
    var chosenSubtitleService: SubtitlePolishConfig?

    private let nameFromBrowser: String?
    private let defaultDir: URL

    init(links: [String], headers: [String: String], name: String?, store: DownloadStore, forceVideo: Bool = false, knownSize: Int64? = nil, forceNew: Bool = false) {
        self.links = links
        self.headers = headers
        self.forceVideo = forceVideo
        self.forceNew = forceNew
        self.store = store
        nameFromBrowser = name
        kind = forceVideo ? .videoSite : LinkKind.of(links[0])
        defaultDir = kind.map(Folders.directory(for:)) ?? Folders.downloads
        // 记住上次的保存位置（11-15 用户定）：直接从上次存的地方开始，不用每次点一遍
        dir = Prefs.lastDir(kind) ?? defaultDir
        // 片名整理只给磁力/种子；普通文件用原文件名——这里的名字会直接当文件名交给内核，整理过会丢掉后缀
        let raw = DownloadStore.displayName(links[0])
        if links.count == 1, kind == .videoSite, VideoSiteRunner.siteName(links[0]) == "Facebook" {
            title = VideoSmartNamer.facebookTitle(raw: name ?? "", url: links[0])
        } else if links.count == 1 && kind == .videoSite && VideoSiteRunner.youtubeVideoID(links[0]) != nil {
            let knownTitle = VideoSiteRunner.meaningfulYouTubeTitle(name)
            title = knownTitle ?? L("YouTube 视频")
            needsYouTubeTitle = knownTitle == nil
        } else {
            title = links.count > 1 ? "" : (name ?? (kind == .magnet || kind == .torrentFile ? PrettyTitle.clean(raw) : raw))
        }
        if let knownSize, knownSize > 0 { size = knownSize }
        if links.count == 1, kind == .videoSite, !VideoSiteRunner.mayHaveDownloadableSubtitles(links[0]) {
            subtitleAvailability = .unavailable
        }
        if links.count == 1, kind != .videoSite { Task { await resolve() } }
    }

    var single: Bool { links.count == 1 }
    var offersSubtitleChoices: Bool { single && kind == .videoSite && VideoSiteRunner.isSingleVideoSubtitleTarget(links[0]) }
    var canRequestOriginalSubtitle: Bool { offersSubtitleChoices && subtitleAvailability != .unavailable }
    var effectiveSubtitleChoice: VideoOptions.SubtitleChoice {
        subtitleChoice == .original && !canRequestOriginalSubtitle ? .none : subtitleChoice
    }
    var downloadButtonTitle: String {
        switch effectiveSubtitleChoice {
        case .none: L("立即下载")
        case .original: L("下载含原字幕")
        case .bilingual: L("下载并生成字幕")
        }
    }
    var isTorrent: Bool { kind == .magnet || kind == .torrentFile }
    var isXinpianchangDirect: Bool {
        guard single, kind == .http else { return false }
        let linkHost = URL(string: links[0])?.host?.lowercased() ?? ""
        let refHost = headers.first(where: { $0.key.lowercased() == "referer" }).flatMap { URL(string: $0.value)?.host?.lowercased() } ?? ""
        return linkHost.hasSuffix("xpccdn.com") || linkHost.hasSuffix("xinpianchang.com") || refHost.hasSuffix("xinpianchang.com")
    }
    var selectedSize: Int64 {
        files.isEmpty ? size : selected.reduce(Int64(0)) { $0 + ($1 < files.count ? files[$1].size : 0) }
    }
    var free: Int64? {
        (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    var notEnoughSpace: Bool { if let free, selectedSize > 0 { return selectedSize > free }; return false }

    /// 下拉里的位置：默认位置 + 最近用过的（最多 5 个）
    var dirChoices: [URL] {
        var list = [defaultDir]
        for p in UserDefaults.standard.stringArray(forKey: "recentDirs") ?? [] {
            let u = URL(fileURLWithPath: p)
            if !list.contains(u), FileManager.default.fileExists(atPath: p) { list.append(u) }
        }
        if !list.contains(dir) { list.append(dir) }
        return list
    }

    private func resolve() async {
        guard let store else { return }
        resolving = true
        defer { resolving = false }
        guard let r = await store.resolveForPanel(links[0], headers: headers) else { resolveFailed = true; return }
        if isTorrent {
            files = r.files
            selected = Set(FileSelection.pick(r.files) ?? Array(r.files.indices))
            if !r.name.isEmpty { title = PrettyTitle.clean(r.name) }
        } else {
            let resolvedSize = r.files.reduce(0) { $0 + $1.size }
            if resolvedSize > 0 { size = resolvedSize }
            if nameFromBrowser == nil, let n = r.files.first?.name, !n.isEmpty { title = n }
        }
    }

    func checkVideoTitle() async {
        guard single, kind == .videoSite, let id = VideoSiteRunner.youtubeVideoID(links[0]),
              needsYouTubeTitle else { return }
        let fetched = await VideoSiteRunner.youtubeTitle(videoID: id)
        if !Task.isCancelled, needsYouTubeTitle, let fetched { title = fetched }
    }

    func checkSubtitleAvailability() async {
        guard offersSubtitleChoices else { return }
        if !VideoSiteRunner.mayHaveDownloadableSubtitles(links[0]) {
            subtitleAvailability = .unavailable
            return
        }
        subtitleAvailability = .checking
        let result = await VideoSiteRunner().checkSubtitles(for: links[0], headers: headers, acceptAdditionalLanguages: true)
        guard !Task.isCancelled else { return }
        switch result {
        case true?: subtitleAvailability = .available
        case false?:
            subtitleAvailability = .unavailable
            if subtitleChoice == .original { subtitleChoice = .none }
        case nil: subtitleAvailability = .unknown
        }
    }

    /// 位置菜单：在鼠标处弹出系统菜单
    func showDirMenu() {
        let menu = NSMenu()
        for d in dirChoices {
            let item = NSMenuItem(title: Folders.displayName(d), action: nil, keyEquivalent: "")
            item.state = d == dir ? .on : .off
            item.toolTip = d.path
            menu.addItem(ClosureMenuItem.make(item) { [weak self] in self?.dir = d })
        }
        menu.addItem(.separator())
        // 第一次用就在这儿把「记住」定下来，不用专门跑去设置里找（11-15 用户反馈每次都要点）
        let remember = NSMenuItem(title: L("记住这个位置，以后默认用它"), action: nil, keyEquivalent: "")
        remember.state = Prefs.rememberDir ? .on : .off
        menu.addItem(ClosureMenuItem.make(remember) { [weak self] in
            let on = !Prefs.rememberDir
            UserDefaults.standard.set(on, forKey: Prefs.rememberDirKey)
            if on, let self { Prefs.setLastDir(self.dir, kind: self.kind) }
        })
        menu.addItem(ClosureMenuItem.make(NSMenuItem(title: L("选择其他文件夹…"), action: nil, keyEquivalent: "")) { [weak self] in self?.chooseFolder() })
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.directoryURL = dir; p.prompt = L("选择")
        if p.runModal() == .OK, let u = p.url { dir = u }
    }

    func download() {
        guard let store else { return }
        let live = SubtitlePolishConfig.current
        if effectiveSubtitleChoice == .bilingual {
            let originallySelected = chosenSubtitleService ?? subtitleConfig
            if !originallySelected.matchesMenuService(live) {
                let alert = NSAlert()
                alert.messageText = L("字幕服务已切换") + " · " + live.menuServiceLabel
                alert.informativeText = live.isConfiguredForAI ? live.usageNotice : L("当前服务未配置，下载后将保留已有原字幕。")
                alert.addButton(withTitle: L("取消"))
                alert.addButton(withTitle: live.isConfiguredForAI ? L("使用当前服务") : L("继续下载"))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            subtitleConfig = offersSubtitleChoices ? SubtitleKeyPrompt.forUserAction(live) : live
        } else {
            subtitleConfig = live
        }
        // 记下这次用的位置，下次新建任务直接从这里开始（11-15 用户定）
        Prefs.setLastDir(dir, kind: kind)
        if dir != defaultDir {
            var recent = UserDefaults.standard.stringArray(forKey: "recentDirs") ?? []
            recent.removeAll { $0 == dir.path }; recent.insert(dir.path, at: 0)
            UserDefaults.standard.set(Array(recent.prefix(5)), forKey: "recentDirs")
        }
        if dontAsk { NewTaskPanels.ask = false }
        var videoOptions: VideoOptions?
        if kind == .videoSite {
            VideoOptions.current = video
            videoOptions = video.forSingleVideoSubtitles(effectiveSubtitleChoice, allowed: offersSubtitleChoices,
                                                          downloadable: canRequestOriginalSubtitle)
        }
        let rename = single && !isTorrent && title != (nameFromBrowser ?? "") && !title.isEmpty ? title : nameFromBrowser
        let batch = links.count > 1 ? UUID() : nil
        for l in links {
            store.start(link: l, headers: headers, name: single ? rename : nil, dir: dir, forceVideo: forceVideo,
                        selectFiles: single && isTorrent && !files.isEmpty ? selected.sorted() : nil, videoOptions: videoOptions,
                        subtitleConfig: subtitleConfig, forceNew: forceNew, restoreID: single ? restoreID : nil, batch: batch)
        }
        close()
    }
}

enum FileGroup: CaseIterable {
    case video, subtitle, other
    static func of(_ name: String) -> FileGroup {
        let e = (name as NSString).pathExtension.lowercased()
        if FileSelection.videoExt.contains(e) { return .video }
        if FileSelection.subtitleExt.contains(e) { return .subtitle }
        return .other
    }
    var label: String { switch self { case .video: L("视频"); case .subtitle: L("字幕"); case .other: L("其他") } }
    var symbol: String { switch self { case .video: "play.rectangle.fill"; case .subtitle: "captions.bubble.fill"; case .other: "doc.fill" } }
}

/// 版式参照迅雷「新建 BT 任务」：标题居中、文件表带类型和大小、按类型快速勾选、底部只有一个醒目的「立即下载」
struct NewTaskView: View {
    @ObservedObject var model: NewTaskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(.system(size: 17, weight: .semibold)).frame(maxWidth: .infinity)
            header
            if model.single, model.isTorrent, !model.files.isEmpty { fileTable }
            if model.kind == .videoSite { videoOptions }
            else if model.isXinpianchangDirect { xinpianchangQualityHint }
            if !model.single { linkList }
            if model.offersSubtitleChoices { subtitleOptions }
            location
            footer
        }
        .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 20)
        .frame(width: 560)
        .background(Theme.window)
        .tint(Theme.tint)
        .task { await model.checkSubtitleAvailability() }
        .task { await model.checkVideoTitle() }
        .onReceive(NotificationCenter.default.publisher(for: SubtitlePolishConfig.didChangeNotification)) { _ in
            model.subtitleConfig = SubtitlePolishConfig.current
        }
    }

    private var heading: String {
        if !model.single { return String(localized: "批量下载（\(model.links.count) 个）") }
        switch model.kind {
        case .magnet, .torrentFile: return L("新建 BT 任务")
        case .videoSite: return L("新建视频任务")
        default: return L("新建下载任务")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: model.isTorrent ? "folder.fill" : model.kind == .videoSite ? "play.rectangle.fill" : "doc.fill")
                .font(.system(size: 26)).foregroundStyle(Theme.tint).frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.tint.opacity(0.14)))
            VStack(alignment: .leading, spacing: 4) {
                if model.single && !model.isTorrent && model.kind != .videoSite {
                    TextField(L("文件名"), text: $model.title).textFieldStyle(.roundedBorder).font(.system(size: 14))
                } else {
                    Text(model.single ? model.title : String(localized: "\(model.links.count) 个下载链接"))
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 8) {
                    if let k = model.kind { Text(k.label) }
                    if model.resolving {
                        ProgressView().controlSize(.mini)
                        Text(model.kind == .magnet ? L("正在获取文件列表，磁力可能需要一会儿，也可以直接下载") : L("正在读取文件信息"))
                    } else if model.resolveFailed && model.selectedSize == 0 {
                        Text("暂时读不到文件信息，可以直接下载")
                    }
                    Spacer(minLength: 8)
                    if model.selectedSize > 0 {
                        Text(model.selectedSize.bytesText)
                            .monospacedDigit()
                            .foregroundStyle(Theme.text.opacity(0.75))
                    }
                }
                .font(.system(size: 12.5)).foregroundStyle(Theme.sub).lineLimit(1)
            }
        }
    }

    /// 种子里的文件：按「只下正片」预先勾好；大的在上
    private var fileTable: some View {
        let order = model.files.indices.sorted { model.files[$0].size > model.files[$1].size }
        return VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                HStack {
                    Text("文件名称").frame(maxWidth: .infinity, alignment: .leading)
                    Text("类型").frame(width: 56, alignment: .leading)
                    Text("大小").frame(width: 80, alignment: .trailing)
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.sub)
                .padding(.horizontal, 12).frame(height: 28)
                Divider()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(order, id: \.self) { i in row(i) }
                    }
                }
                .frame(height: min(CGFloat(model.files.count) * 28 + 4, 196))
            }
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))
            HStack(spacing: 14) {
                Toggle("全选", isOn: groupBinding(nil))
                ForEach(FileGroup.allCases, id: \.self) { g in
                    if model.files.contains(where: { FileGroup.of($0.name) == g }) { Toggle(g.label, isOn: groupBinding(g)) }
                }
                Button("只选正片") { model.selected = Set(FileSelection.pick(model.files) ?? Array(model.files.indices)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.tint)
                Spacer()
                Text("已选 \(model.selected.count) 个，共 \(model.selectedSize.bytesText)").foregroundStyle(Theme.sub)
            }
            .toggleStyle(.checkbox).font(.system(size: 12.5))
        }
    }

    private func row(_ i: Int) -> some View {
        let f = model.files[i]
        let g = FileGroup.of(f.name)
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { model.selected.contains(i) },
                                     set: { if $0 { model.selected.insert(i) } else { model.selected.remove(i) } }))
                .toggleStyle(.checkbox).labelsHidden()
            Image(systemName: g.symbol).font(.system(size: 12)).foregroundStyle(g == .video ? Theme.tint : Theme.sub).frame(width: 16)
            Text(f.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text((f.name as NSString).pathExtension.lowercased()).foregroundStyle(Theme.sub).frame(width: 56, alignment: .leading)
            Text(f.size.bytesText).foregroundStyle(Theme.sub).monospacedDigit().frame(width: 80, alignment: .trailing)
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 12).frame(height: 28)
        .contentShape(Rectangle())
        .onTapGesture { if model.selected.contains(i) { model.selected.remove(i) } else { model.selected.insert(i) } }
    }

    /// 全选 / 某一类全选；勾上是加进来，取消是去掉
    private func groupBinding(_ g: FileGroup?) -> Binding<Bool> {
        let members = Set(model.files.indices.filter { g == nil || FileGroup.of(model.files[$0].name) == g })
        return Binding(get: { !members.isEmpty && members.isSubset(of: model.selected) },
                       set: { if $0 { model.selected.formUnion(members) } else { model.selected.subtract(members) } })
    }

    private var xinpianchangQualityHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.sub)
            Text(L("按网页当前清晰度下载；如需更高画质，请先在播放器切换后再点下载。"))
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.sub)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var videoOptions: some View {
        HStack(spacing: 16) {
            if !model.video.audioOnly {
                Text("画质").font(.system(size: 13, weight: .semibold))
                HStack(spacing: 2) {
                    qualitySegment("最高", height: 0)
                    qualitySegment("1080P", height: 1080)
                    qualitySegment("720P", height: 720)
                }
                .padding(2)
                .frame(width: 200)
                .background(Theme.text.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("画质"))
            }
            Toggle("仅音频", isOn: $model.video.audioOnly).toggleStyle(.checkbox)
        }
        .font(.system(size: 13))
    }

    private func qualitySegment(_ name: String, height: Int) -> some View {
        let selected = model.video.maxHeight == height
        return Button { model.video.maxHeight = height } label: {
            Text(L(name))
                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.white : Theme.text)
                .frame(maxWidth: .infinity)
                .frame(height: 25)
                .background(selected ? Theme.tint : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var subtitleOptions: some View {
        let config = model.subtitleConfig
        return VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(Theme.line)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("字幕").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                HStack(spacing: 6) {
                    ForEach(VideoOptions.SubtitleChoice.allCases) { choice in
                        let selected = choice == model.effectiveSubtitleChoice
                        let available = choice != .original || model.canRequestOriginalSubtitle
                        Button {
                            model.subtitleChoice = choice
                            model.chosenSubtitleService = choice == .bilingual ? model.subtitleConfig : nil
                        } label: {
                            Text(choice.title)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(available ? Theme.text : Theme.sub)
                                .padding(.horizontal, 10)
                                .frame(height: 25)
                                .background(selected ? Theme.tint.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Theme.tint.opacity(0.26) : Theme.line))
                        }
                        .buttonStyle(.plain)
                        .disabled(!available)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            Text(subtitleHint).font(.system(size: 12)).foregroundStyle(Theme.sub)
                .fixedSize(horizontal: false, vertical: true)
            if model.effectiveSubtitleChoice == .bilingual {
                if config.isConfiguredForAI {
                    Text(String(format: L("翻译使用 %@"), config.newTaskServiceLabel))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                    Text(config.usageNotice).font(.system(size: 11.5)).foregroundStyle(Theme.sub)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !config.isConfiguredForAI || (model.subtitleAvailability == .unavailable && SubtitleTranscriber.configuredTools == nil) {
                    Button("前往视频字幕设置") {
                        NewTaskPanels.shared.lowerPanelsForSettings()
                        SettingsNavigation.shared.open(.subtitles)
                    }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.tint)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var subtitleHint: String {
        let choice = model.effectiveSubtitleChoice
        if choice == .bilingual && !model.subtitleConfig.isConfiguredForAI {
            if model.subtitleConfig.canRequestKey {
                return String(format: L("暂未启用 %@ 的密钥。可跳过在线翻译，视频和原字幕照常下载。"), model.subtitleConfig.serviceName)
            }
            return L("AI 字幕服务未配置；仍可下载媒体，不会调用 AI。")
        }
        switch model.subtitleAvailability {
        case .checking: return L("正在检查原字幕，可直接开始下载。")
        case .available:
            return choice == .bilingual ? L("优先使用原字幕，缺少时尝试从原声转写。")
                : L("已找到可下载的原字幕。")
        case .unavailable:
            if choice == .bilingual {
                return SubtitleTranscriber.configuredTools == nil
                    ? L("平台没有可下载的原字幕，本机转写尚未配置。媒体仍可下载。")
                    : L("没有可下载的原字幕，将先转写原声，再翻译。")
            }
            return L("平台没有可下载的原字幕。")
        case .unknown:
            return L("暂未查到字幕信息，不代表没有原字幕。下载时会再尝试。")
        }
    }

    private var linkList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(model.links, id: \.self) { l in
                    Text(DownloadStore.displayName(l)).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .frame(height: min(CGFloat(model.links.count) * 20 + 20, 140))
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))
    }

    /// 保存位置：整行就是一个按钮，点哪儿都弹出位置菜单（最近用过的 + 选择其他文件夹）；剩余空间放在行尾
    private var location: some View {
        Button { model.showDirMenu() } label: {
            HStack(spacing: 10) {
                Image(systemName: model.dir.path.hasPrefix("/Volumes/") ? "externaldrive.fill" : "folder.fill")
                    .font(.system(size: 16)).foregroundStyle(Theme.tint).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("保存到 \(Folders.displayName(model.dir))").font(.system(size: 13.5, weight: .medium))
                    Text((model.dir.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 11.5)).foregroundStyle(Theme.sub).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Group {
                    if let free = model.free {
                        Text(model.notEnoughSpace ? String(localized: "空间不足，需 \(model.selectedSize.bytesText)") : String(localized: "剩余 \(free.bytesText)"))
                            .foregroundStyle(model.notEnoughSpace ? Theme.failed : Theme.text)
                    } else {
                        Text("硬盘未连接").foregroundStyle(Theme.failed)
                    }
                }
                .font(.system(size: 13, weight: .medium)).monospacedDigit()
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.sub)
            }
            .padding(.horizontal, 12).frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(model.notEnoughSpace || model.free == nil ? Theme.failed.opacity(0.6) : Theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点击更改保存位置")
        .accessibilityLabel("保存位置")
    }

    private var footer: some View {
        HStack {
            Toggle("以后不再询问，直接下载", isOn: $model.dontAsk).toggleStyle(.checkbox).font(.system(size: 12.5))
            Spacer()
            // 取消用左上角关闭或 Esc；底部只留一个主按钮，和迅雷一样不让人犹豫点哪个
            Button("取消") { model.cancel() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0)
            Button { model.download() } label: {
                Text(model.downloadButtonTitle).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 140, height: 40)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(disabled ? AnyShapeStyle(Theme.sub.opacity(0.5)) : AnyShapeStyle(Theme.tint)))
                    .shadow(color: disabled ? .clear : Theme.tint.opacity(0.35), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("立即下载")
            .keyboardShortcut(.defaultAction)
            .disabled(disabled)
        }
    }

    private var disabled: Bool { model.single && model.isTorrent && !model.files.isEmpty && model.selected.isEmpty }
}

/// NSMenuItem 用闭包回调（SwiftUI 里弹系统菜单用）
final class ClosureMenuItem: NSObject {
    private let action: () -> Void
    private init(_ action: @escaping () -> Void) { self.action = action }
    @objc private func run() { action() }
    @MainActor private static var keep: [ClosureMenuItem] = []

    @MainActor static func make(_ item: NSMenuItem, _ action: @escaping () -> Void) -> NSMenuItem {
        let target = ClosureMenuItem(action)
        keep.append(target)
        if keep.count > 50 { keep.removeFirst(keep.count - 50) }
        item.target = target
        item.action = #selector(run)
        return item
    }
}
