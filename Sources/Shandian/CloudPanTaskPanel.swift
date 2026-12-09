import AppKit
import SwiftUI

/// 夸克网盘 / 阿里云盘分享下载确认弹窗：
/// 先列出分享内的全部文件让用户勾选，再选择保存位置与是否建同名子文件夹，确认后才换取直链开始下载。
@MainActor
final class CloudPanTaskPanels {
    static let shared = CloudPanTaskPanels()
    private var panels: [NSPanel] = []

    func present(preview: CloudPanPreviewResult, store: DownloadStore) {
        let model = CloudPanTaskModel(preview: preview, store: store)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        model.close = { [weak self, weak panel] in
            panel?.orderOut(nil)
            self?.panels.removeAll { $0 === panel }
        }
        let host = NSHostingView(rootView: CloudPanTaskView(model: model))
        panel.contentView = host
        panel.title = String(format: L("%@分享下载"), preview.provider.displayName)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let initialHeight: CGFloat = preview.items.count <= 1 ? (preview.provider == .quark ? 350 : 300) : min(580, max(400, 260 + CGFloat(preview.items.count) * 44))
        panel.setContentSize(NSSize(width: 580, height: initialHeight))
        panel.minSize = NSSize(width: 500, height: 280)
        panel.center()
        panels.append(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class CloudPanTaskModel: ObservableObject {
    let preview: CloudPanPreviewResult
    let store: DownloadStore
    @Published var selectedIDs: Set<String>
    @Published var directory: URL
    @Published var wrapInShareFolder: Bool
    @Published var autoCleanQuarkTemp: Bool
    @Published var submitting = false
    @Published var cleaningTemp = false
    @Published var errorMessage: String?
    @Published var infoMessage: String?
    var close: (() -> Void)?

    init(preview: CloudPanPreviewResult, store: DownloadStore) {
        self.preview = preview
        self.store = store
        // 默认勾选正文文件；自动跳过网盘分享里常见的推广/领容量占位图（仍保留在列表里，用户需要可手动勾上）
        let nonPromo = preview.items.filter { !Self.isLikelyPromoFile($0.name) }
        self.selectedIDs = Set((nonPromo.isEmpty ? preview.items : nonPromo).map(\.id))
        self.directory = Prefs.lastDir(.http) ?? Folders.directory(for: .http)
        self.wrapInShareFolder = preview.items.count > 1
        self.autoCleanQuarkTemp = CloudPanManager.autoCleanQuarkTemp
    }

    private static func isLikelyPromoFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        let promoKeywords = ["领取容量", "每日领取", "新用户手机端", "图文指引", "扫码领取", "防失联", "领取1tb", "免费领"]
        return promoKeywords.contains { lower.contains($0) }
    }

    var selectedItems: [CloudPanPreviewItem] {
        preview.items.filter { selectedIDs.contains($0.id) }
    }

    var selectedTotalBytes: Int64 {
        selectedItems.reduce(0) { $0 + max(0, $1.size) }
    }

    var allSelected: Bool {
        !preview.items.isEmpty && selectedIDs.count == preview.items.count
    }

    func toggleAll() {
        if allSelected {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(preview.items.map(\.id))
        }
    }

    func toggle(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        if panel.runModal() == .OK, let url = panel.url {
            directory = url
        }
    }

    func clearQuarkTempWithConfirm() {
        guard !cleaningTemp else { return }
        let alert = NSAlert()
        alert.messageText = L("清理夸克临时转存？")
        alert.informativeText = L("将删除夸克网盘「Shandian_Temp」文件夹中的临时转存文件以腾出空间，不会影响本地已下载文件，也不会动网盘里的其他任何文件。")
        alert.addButton(withTitle: L("确认清理"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        cleaningTemp = true
        infoMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let count = try await CloudPanManager.shared.clearAllQuarkTemp()
                self.cleaningTemp = false
                self.errorMessage = nil
                self.infoMessage = count > 0
                    ? String(format: L("已清理 %d 个临时转存文件，现在可以点击「开始下载」重试。"), count)
                    : L("临时目录「Shandian_Temp」已是空的，如仍提示空间不足请打开夸克网盘清理其他文件。")
            } catch {
                self.cleaningTemp = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func startDownload() {
        let picked = selectedItems
        guard !picked.isEmpty, !submitting else { return }
        if preview.provider == .quark {
            CloudPanManager.autoCleanQuarkTemp = autoCleanQuarkTemp
        }
        submitting = true
        errorMessage = nil
        infoMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await CloudPanManager.shared.resolveSelected(preview: self.preview, selected: picked)
                var baseDir = self.directory
                if self.wrapInShareFolder {
                    let safeFolder = Self.sanitizeFolderName(self.preview.shareTitle)
                    baseDir = baseDir.appendingPathComponent(safeFolder, isDirectory: true)
                    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                }
                if self.preview.provider == .quark && self.autoCleanQuarkTemp && !result.tempCleanupFids.isEmpty {
                    let keys = result.files.map { DownloadStore.linkKey($0.downloadURL) }
                    CloudPanManager.shared.registerQuarkCleanup(linkKeys: keys, fids: result.tempCleanupFids)
                }
                for file in result.files {
                    var targetDir = baseDir
                    if let rel = file.relativeFolder, !rel.isEmpty {
                        targetDir = baseDir.appendingPathComponent(rel, isDirectory: true)
                        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    }
                    self.store.start(
                        link: file.downloadURL,
                        headers: file.headers,
                        name: file.name,
                        dir: targetDir,
                        title: file.name,
                        originLink: self.preview.shareURL.absoluteString,
                        showWindow: true,
                        forceNew: true
                    )
                }
                if result.files.count == 1 {
                    self.store.notice = String(format: L("已开始下载「%@」"), result.files[0].name)
                } else {
                    self.store.notice = String(format: L("已添加 %d 个%@文件到下载队列"), result.files.count, self.preview.provider.displayName)
                }
                self.close?()
            } catch let err as CloudPanError {
                self.submitting = false
                if case .sessionExpired(let p) = err {
                    CloudPanManager.shared.logout(p)
                    self.errorMessage = err.localizedDescription
                } else {
                    self.errorMessage = err.localizedDescription
                }
            } catch {
                self.submitting = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private static func sanitizeFolderName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: #"[/\\:*?"<>|]"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "网盘分享" : String(cleaned.prefix(80))
    }
}

private struct CloudPanTaskView: View {
    @ObservedObject var model: CloudPanTaskModel
    private let warnColor = Color(red: 0.72, green: 0.34, blue: 0.22)

    var body: some View {
        let isSingle = model.preview.items.count == 1
        VStack(alignment: .leading, spacing: 14) {
            // 顶部标题
            HStack(spacing: 8) {
                Text(String(format: L("%@分享下载"), model.preview.provider.displayName))
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(model.preview.shareTitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.top, 12)

            // 多文件时才显示全选操作条；单文件直接展示干净卡片
            if !isSingle {
                HStack {
                    Button(model.allSelected ? L("取消全选") : L("全选")) {
                        model.toggleAll()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.tint)
                    Spacer()
                    Text(String(format: L("已选 %d / %d 个文件 · %@"),
                                model.selectedItems.count,
                                model.preview.items.count,
                                ByteCountFormatter.string(fromByteCount: model.selectedTotalBytes, countStyle: .file)))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            // 文件清单（单文件紧凑展示，不留大块空白；多文件可滚动）
            Group {
                if isSingle, let item = model.preview.items.first {
                    fileRow(item: item, showCheckbox: false)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.preview.items) { item in
                                fileRow(item: item, showCheckbox: true)
                                Divider().padding(.leading, 36)
                            }
                        }
                    }
                    .frame(minHeight: 150, maxHeight: 280)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                }
            }

            // 保存位置卡片（更清晰、更大方）
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("保存位置")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text(Folders.displayName(model.directory))
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("更改位置…") { model.pickDirectory() }
                        .controlSize(.regular)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))

                if !isSingle {
                    Toggle(String(format: L("在保存位置下新建「%@」文件夹"), model.preview.shareTitle), isOn: $model.wrapInShareFolder)
                        .font(.system(size: 13))
                        .padding(.leading, 2)
                }
                if model.preview.provider == .quark {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(L("下载完成后自动清理夸克临时转存（省空间）"), isOn: $model.autoCleanQuarkTemp)
                            .font(.system(size: 13))
                        Text("仅删除本次转存到「Shandian_Temp」的临时副本，不影响本地文件，不动网盘其他内容。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }
                    .padding(.leading, 2)
                }
            }

            if let info = model.infoMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                    Text(info)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(nsColor: .systemGreen).opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // 柔和错误卡片 + 一键清理临时转存 / 去网盘处理 / 打开原分享页
            if let err = model.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(warnColor)
                            .padding(.top, 1)
                        Text(err)
                            .font(.system(size: 12.5))
                            .foregroundStyle(warnColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if model.preview.provider == .quark {
                            Button(model.cleaningTemp ? L("清理中…") : L("清理临时转存")) {
                                model.clearQuarkTempWithConfirm()
                            }
                            .controlSize(.small)
                            .disabled(model.cleaningTemp)
                        }
                        Button(String(format: L("打开%@处理"), model.preview.provider.displayName)) {
                            NSWorkspace.shared.open(model.preview.provider.loginURL)
                        }
                        .controlSize(.small)
                        Button(L("打开原分享页")) {
                            NSWorkspace.shared.open(model.preview.shareURL)
                        }
                        .controlSize(.small)
                    }
                    .padding(.leading, 21)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(warnColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(warnColor.opacity(0.22), lineWidth: 0.8))
            }

            Spacer(minLength: 0)

            // 底部按钮
            HStack(spacing: 10) {
                if model.submitting {
                    ProgressView().controlSize(.small)
                    Text("正在准备下载链接…").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { model.close?() }
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.submitting)
                Button(model.selectedItems.count > 1
                       ? String(format: L("下载所选（%d）"), model.selectedItems.count)
                       : L("开始下载")) {
                    model.startDownload()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(model.selectedItems.isEmpty || model.submitting)
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 18)
    }

    @ViewBuilder
    private func fileRow(item: CloudPanPreviewItem, showCheckbox: Bool) -> some View {
        let checked = model.selectedIDs.contains(item.id)
        HStack(spacing: 10) {
            if showCheckbox {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(checked ? Theme.tint : Color.secondary.opacity(0.45))
            } else {
                Image(systemName: "doc.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.tint)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let folder = item.relativeFolder, !folder.isEmpty {
                    Text(folder)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            if item.size > 0 {
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .background(showCheckbox && checked ? Theme.tint.opacity(0.06) : Color.clear)
        .onTapGesture {
            if showCheckbox { model.toggle(item.id) }
        }
    }
}

// MARK: - 百度网盘分享确认弹窗（支持提取码、更改保存位置与自动清理临时转存）

@MainActor
final class BaiduSharePanels {
    static let shared = BaiduSharePanels()
    private var panels: [NSPanel] = []

    func present(shares: [URL], executable: URL, store: DownloadStore) {
        let model = BaiduShareModel(shares: shares, executable: executable, store: store)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        model.close = { [weak self, weak panel] in
            panel?.orderOut(nil)
            self?.panels.removeAll { $0 === panel }
        }
        let host = NSHostingView(rootView: BaiduShareView(model: model))
        panel.contentView = host
        panel.title = L("百度网盘分享下载")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.setContentSize(NSSize(width: 560, height: shares.count == 1 ? 515 : 300))
        panel.center()
        panels.append(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class BaiduShareModel: ObservableObject {
    let shares: [URL]
    let executable: URL
    let store: DownloadStore
    @Published var passcode: String
    @Published var directory: URL
    @Published var cleanCloudCopy = true
    @Published var checking = false
    @Published var preview: BaiduDownloads.SharePreview?
    @Published var selectedFileIDs: Set<String> = []
    @Published var precheckError: String?
    var close: (() -> Void)?
    private var checkGeneration = 0

    var canSelectRange: Bool {
        guard let files = preview?.files, files.count > 1 else { return false }
        return files.allSatisfy { !($0.fsID ?? "").isEmpty }
    }

    var allSelected: Bool {
        guard let files = preview?.files, !files.isEmpty else { return true }
        return selectedFileIDs.count == files.count
    }

    var selectedFiles: [BaiduDownloads.SharePreviewFile] {
        guard let files = preview?.files else { return [] }
        return files.filter { selectedFileIDs.contains($0.id) }
    }

    var selectedTotalBytes: Int64 {
        selectedFiles.reduce(0) { $0 + $1.size }
    }

    func toggleFile(_ id: String) {
        if selectedFileIDs.contains(id) {
            selectedFileIDs.remove(id)
        } else {
            selectedFileIDs.insert(id)
        }
    }

    func invertSelection() {
        guard let files = preview?.files else { return }
        selectedFileIDs = Set(files.map(\.id)).subtracting(selectedFileIDs)
    }

    func toggleSelectAll() {
        guard let files = preview?.files else { return }
        if allSelected {
            selectedFileIDs.removeAll()
        } else {
            selectedFileIDs = Set(files.map(\.id))
        }
    }

    init(shares: [URL], executable: URL, store: DownloadStore) {
        self.shares = shares
        self.executable = executable
        self.store = store
        self.passcode = shares.first.flatMap(LinkKind.sharePasscode) ?? ""
        self.directory = Prefs.lastDir(.http) ?? Folders.directory(for: .http)
        if shares.count == 1 {
            recheckShare()
        }
    }

    func recheckShare() {
        guard shares.count == 1, let first = shares.first else { return }
        checkGeneration += 1
        let gen = checkGeneration
        let code = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = code.isEmpty ? first : LinkKind.withSharePasscode(first, passcode: code)
        checking = true
        precheckError = nil
        preview = nil
        selectedFileIDs = []
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await BaiduDownloads.previewShare(url: target, executable: self.executable)
                guard self.checkGeneration == gen else { return }
                self.checking = false
                if result.files.isEmpty {
                    self.precheckError = L("分享链接中没有可下载的文件。")
                } else {
                    self.preview = result
                    self.selectedFileIDs = Set(result.files.map(\.id))
                }
            } catch {
                guard self.checkGeneration == gen else { return }
                self.checking = false
                self.precheckError = error.localizedDescription
            }
        }
    }

    func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        if panel.runModal() == .OK, let url = panel.url {
            directory = url
        }
    }

    func startDownload() {
        let code = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        let partial = canSelectRange && !allSelected
        let chosen = selectedFiles
        let selectedFSIDs: [String]? = partial ? chosen.compactMap(\.fsID) : nil
        let knownTitle: String? = {
            guard shares.count == 1 else { return nil }
            if partial, chosen.count == 1 { return chosen[0].name }
            return preview?.title
        }()
        let knownTotalBytes: Int64? = {
            guard shares.count == 1 else { return nil }
            if partial { return selectedTotalBytes }
            return preview?.truncated == false ? preview?.totalBytes : nil
        }()
        for share in shares {
            let target = (shares.count == 1 && !code.isEmpty) ? LinkKind.withSharePasscode(share, passcode: code) : share
            store.startBaiduShare(target, directory: directory, executable: executable,
                                  cleanCloudCopy: cleanCloudCopy,
                                  knownTitle: knownTitle, knownTotalBytes: knownTotalBytes,
                                  selectedFSIDs: selectedFSIDs)
        }
        close?()
    }

    func openInBrowser() {
        for share in shares { NSWorkspace.shared.open(share) }
        close?()
    }
}

private struct BaiduShareView: View {
    @ObservedObject var model: BaiduShareModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.shares.count > 1
                     ? String(format: L("百度网盘分享下载（%d 个链接）"), model.shares.count)
                     : L("百度网盘分享下载"))
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                if model.shares.count == 1 {
                    if model.checking {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.small)
                            Text("正在检查链接…").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    } else if model.preview != nil {
                        Label("预检通过", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                    }
                }
            }
            .padding(.top, 12)

            if let first = model.shares.first {
                Text(first.absoluteString)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let err = model.precheckError {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.failed)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(err)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.failed)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("如提取码刚修改，请在下方更正后点「重新检查」。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("重新检查") { model.recheckShare() }
                        .controlSize(.regular)
                }
                .padding(11)
                .background(Theme.failed.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.failed.opacity(0.25), lineWidth: 1))
            } else if let preview = model.preview {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(preview.title ?? L("分享内文件"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if model.canSelectRange {
                            Text(String(format: L("已选 %d / %d 个文件 · %@"),
                                        model.selectedFiles.count,
                                        preview.files.count,
                                        ByteCountFormatter.string(fromByteCount: model.selectedTotalBytes, countStyle: .file)))
                                .font(.system(size: 12, weight: model.allSelected ? .regular : .semibold))
                                .foregroundStyle(model.allSelected ? Color.secondary : Theme.tint)
                                .monospacedDigit()
                            Button { model.toggleSelectAll() } label: {
                                Label(model.allSelected ? L("取消全选") : L("全选"),
                                      systemImage: model.allSelected ? "xmark.circle" : "checkmark.circle")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Theme.tint)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Capsule().fill(Theme.tint.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                            Button { model.invertSelection() } label: {
                                Label(L("反选"), systemImage: "arrow.left.arrow.right")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Theme.tint)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Capsule().fill(Theme.tint.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(String(format: L("共 %d 个文件 · %@"),
                                        preview.files.count,
                                        ByteCountFormatter.string(fromByteCount: preview.totalBytes, countStyle: .file)))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.03))
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(preview.files) { item in
                                let checked = !model.canSelectRange || model.selectedFileIDs.contains(item.id)
                                HStack(spacing: 8) {
                                    if model.canSelectRange {
                                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 14))
                                            .foregroundStyle(checked ? Theme.tint : .secondary)
                                    } else {
                                        Image(systemName: "doc.fill")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Theme.tint)
                                    }
                                    Text(item.relativePath)
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .opacity(checked ? 1 : 0.5)
                                .background(model.canSelectRange && checked ? Theme.tint.opacity(0.05) : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if model.canSelectRange { model.toggleFile(item.id) }
                                }
                                Divider().padding(.leading, 30)
                            }
                        }
                    }
                    .frame(maxHeight: 176)
                }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            }

            if model.shares.count == 1 {
                HStack(spacing: 10) {
                    Text("提取码")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    TextField(L("无密码可留空"), text: $model.passcode)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                        .onSubmit { model.recheckShare() }
                    Button("重新检查") { model.recheckShare() }
                        .disabled(model.checking)
                    Spacer()
                }
            }

            // 保存位置卡片
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("保存位置")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(Folders.displayName(model.directory))
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("更改位置…") { model.pickDirectory() }
                    .controlSize(.regular)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))

            VStack(alignment: .leading, spacing: 2) {
                Toggle(L("下载完成后自动清理百度网盘临时转存"), isOn: $model.cleanCloudCopy)
                    .font(.system(size: 13))
                Text("闪电会先临时转存到「我的应用数据 → bdpan → Shandian」，下完后自动清理。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button("打开网页查看") { model.openInBrowser() }
                    .controlSize(.large)
                Spacer()
                Button("取消") { model.close?() }
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                Button("开始下载") { model.startDownload() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.checking || (model.shares.count == 1 && model.precheckError != nil) || (model.canSelectRange && model.selectedFiles.isEmpty))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 18)
    }
}
