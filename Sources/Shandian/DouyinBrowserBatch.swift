import AppKit
import SwiftUI

/// 批次的身份与限制不依赖界面或浏览器；保留第一次复制时的顺序和原始链接。
struct DouyinBrowserBatch {
    static let limit = 5

    struct Entry: Identifiable {
        let id: String
        let url: URL
        let ordinal: Int
    }

    private(set) var remaining: [Entry] = []
    private(set) var selected: Set<String> = []
    private var seen: Set<String> = []
    private var total = 0

    init(_ links: [String] = []) { append(links) }

    mutating func append(_ links: [String]) {
        for link in links {
            guard let url = LinkKind.douyinBrowserURL(link) else { continue }
            let id = Self.identity(url)
            guard seen.insert(id).inserted else { continue }
            total += 1
            remaining.append(Entry(id: id, url: url, ordinal: total))
        }
    }

    var selectedEntries: [Entry] { remaining.filter { selected.contains($0.id) } }

    func canSelect(_ entry: Entry) -> Bool {
        selected.contains(entry.id) || selected.count < Self.limit
    }

    mutating func setSelected(_ entry: Entry, _ enabled: Bool) {
        guard remaining.contains(where: { $0.id == entry.id }) else { return }
        if !enabled { selected.remove(entry.id) }
        else if canSelect(entry) { selected.insert(entry.id) }
    }

    mutating func selectFirstBatch() {
        selected = Set(remaining.prefix(Self.limit).map(\.id))
    }

    mutating func recordOpened(_ ids: Set<String>) {
        remaining.removeAll { ids.contains($0.id) }
        selected.subtract(ids)
    }

    private static func identity(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        let segments = url.path.split(separator: "/")
        if host == "v.douyin.com", let token = segments.first { return "share:\(token)" }
        // Matches the post chosen by the extension: path takes precedence over modal/vid.
        if let id = segments.last, ["video", "note"].contains(String(segments.dropLast().last ?? "")) {
            return "post:\(id)"
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        for name in ["modal_id", "vid"] {
            if let id = items.first(where: { $0.name == name && $0.value?.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil })?.value {
                return "post:\(id)"
            }
        }
        return url.absoluteString
    }
}

@MainActor
final class DouyinBrowserBatchPanel: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = DouyinBrowserBatchPanel()

    private var window: NSPanel?
    @Published private(set) var state = DouyinBrowserBatch()
    @Published private(set) var showsChecklist = false
    @Published private(set) var status = ""

    func present(_ links: [String]) {
        if let window {
            state.append(links)
            showsChecklist = showsChecklist || state.remaining.count > DouyinBrowserBatch.limit
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        state = DouyinBrowserBatch(links)
        guard let first = state.remaining.first else { return }
        if state.remaining.count == 1, NSWorkspace.shared.open(first.url) { return }
        status = state.remaining.count == 1 ? L("未能打开链接，请重试。") : ""
        showsChecklist = state.remaining.count > DouyinBrowserBatch.limit
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 296),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = L("打开抖音视频链接")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: DouyinBrowserBatchView(model: self))
        panel.center()
        window = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        state = DouyinBrowserBatch()
    }

    func setSelected(_ item: DouyinBrowserBatch.Entry, _ selected: Bool) {
        state.setSelected(item, selected)
    }

    func selectFirstBatch() { state.selectFirstBatch() }
    func close() { window?.close() }

    func openCurrentBatch() {
        let entries = showsChecklist ? state.selectedEntries : state.remaining
        guard !entries.isEmpty, entries.count <= DouyinBrowserBatch.limit else { return }
        let opened = Set(entries.filter { NSWorkspace.shared.open($0.url) }.map(\.id))
        state.recordOpened(opened)
        if state.remaining.isEmpty { close(); return }
        status = opened.count < entries.count
            ? L("有链接未能打开，仍保留在列表中，可以重试。")
            : String(format: L("本批已交给浏览器 %d 条，还剩 %d 条。"), opened.count, state.remaining.count)
    }
}

private struct DouyinBrowserBatchView: View {
    @ObservedObject var model: DouyinBrowserBatchPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: L("还剩 %d 条抖音视频链接"), model.state.remaining.count))
                .font(.headline)
            Text(DownloadStore.douyinBrowserHelp).font(.callout).foregroundStyle(.secondary)
            if model.showsChecklist {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.state.remaining) { entry in
                            Toggle(isOn: Binding(get: { model.state.selected.contains(entry.id) },
                                                 set: { model.setSelected(entry, $0) })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(String(format: L("抖音视频 %d"), entry.ordinal))
                                    Text(entry.url.absoluteString)
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            .disabled(!model.state.canSelect(entry))
                            .help(entry.url.absoluteString)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }.frame(minHeight: 96, idealHeight: 132, maxHeight: 160)
                HStack {
                    Text(String(format: L("已选 %d 条，每次最多打开 5 条"), model.state.selected.count))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("选取列表前 5 条")) { model.selectFirstBatch() }
                }.font(.callout)
            }
            if !model.status.isEmpty { Text(model.status).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(L("关闭")) { model.close() }.keyboardShortcut(.cancelAction)
                Button(model.showsChecklist ? L("打开所选链接") :
                           model.state.remaining.count > 1 ? L("全部打开") : L("在浏览器打开")) {
                    model.openCurrentBatch()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.showsChecklist && model.state.selected.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 450)
    }
}
