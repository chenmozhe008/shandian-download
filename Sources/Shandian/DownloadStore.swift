import UniformTypeIdentifiers
import AppKit
import DiskArbitration
import SwiftUI
import Foundation
@preconcurrency import UserNotifications

/// 迅雷里那条任务的去向：取消了（没建成）/ 被删了。标签上各写一个短词，别把整句话塞进去（11-15 用户反馈重复且被截断）
enum ThunderGone: Equatable { case cancelled, deleted }

/// 界面上的一条下载，内核任务和视频站任务统一成这一种
struct Item: Identifiable, Equatable {
    enum Source: Equatable { case engine(String), video(UUID), archive(UUID), baidu(UUID), pending, thunder(String), cloud(String) }
    enum Status: Equatable { case resolving(Date), running, waiting, paused, done, failed(String) }

    var id: String
    var source: Source
    var title: String
    var rawTitle: String        // 原始发布名，悬停时显示
    var origin: String          // 磁力 / 种子文件 / B 站 / 夸克网盘 / 域名。右键菜单、边下边播、自动转交都靠它判断类型，别拿来放显示文字
    var originLabel: String?    // 界面上代替 origin 显示的文字（中转阶段）
    var category: Category
    var status: Status
    var downloaded: Int64
    var total: Int64
    var speed: Int64
    var file: URL?              // 主文件（截图、打开都用它）
    var createdAt: Date
    var thumbRemote: String?
    var linkKey: String         // 去重用：磁力 hash 或原始链接
    var location: URL? = nil    // 移到废纸篓时扔这个：多文件种子是整个文件夹，其余同 file
    var cloudProgress: Int?     // 云盘离线中：云端进度（0–100）
    var cloudStalled = false    // 云盘离线长时间 0% 无进度
    var cloudSuspiciousFake = false // 疑似伪装成影视文件的 .exe 假种
    var slow = false            // BT 连续 3 分钟几乎没速度（或解析超过 3 分钟）：界面上建议交给迅雷
    var link = ""               // 原始链接（交给迅雷用）
    var checking = false        // 正在检查本地已下载的数据
    var verificationFailed = false
    var verificationFinished = false
    var fromThunder = false
    var fileGone = false        // 下完后文件被用户在访达里删了或移走（硬盘没插不算）
    var avgSpeed: Int64 = 0     // 平滑后的速度，算剩余时间用；瞬时速度跳得厉害，行内和顶部估算会对不上
    var cleanupNotice: String?
    var subtitleNotice: String?
    var subtitleResultStatus: SubtitlePolisher.ProcessingResult.Status? = nil
    var failureContext: Diagnostics.Context?
    var videoStage: VideoJob.Stage?  // 视频站任务下载中处在哪一步
    var mediaItemIndex: Int? = nil
    var mediaItemCount: Int? = nil
    var isLive = false           // 直播流录制任务（无总大小与自动完成终点）
    var isAudioOnly = false      // 仅下载音频的任务（缩略图强制显示音频卡片）
    var waitingLastPiece = false // 离完成只差一点、速度归零在干等（末块常和没选中的小文件共用，或源很慢）
    var thunderHasOriginal = false
    var thunderDiskEstimate = false // 迅雷记录滞后时显示的是磁盘占用，不作为完成依据
    var thunderClosed = false   // 这条任务在迅雷里，但迅雷没打开，不会有进度
    var thunderLocated = true   // 迅雷任务：找到迅雷写的任务文件夹了吗（没找到就量不到进度，别写成「等待迅雷开始」）
    var thunderGone: ThunderGone?  // 迅雷那条出了状况（被删掉 / 根本没建成）：标签上只写短词，说明放在悬停提示里

    struct LocalProcessing: Equatable {
        let label: String
        let detail: String?
        let progress: Double
        var isTranscribing = false
    }
    var localProcessing: LocalProcessing? = nil

    struct ArchiveProgress: Equatable {
        let saved: Int
        let total: Int
        let packing: Bool
    }
    var archiveProgress: ArchiveProgress?
    var progressOverride: Double? = nil
    var videoCanPause = false
    var canPause: Bool {
        switch source {
        case .engine: true
        case .video: videoCanPause
        case .archive: archiveProgress?.packing == false
        default: false
        }
    }
    var progress: Double {
        if let override = progressOverride { return min(1, max(0, override)) }
        if total > 0 { return min(1, Double(downloaded) / Double(total)) }
        if let progress = archiveProgress, progress.total > 0 { return Double(progress.saved) / Double(progress.total) }
        return 0
    }
    /// An unknown total is not a percentage. The transfer row still shows bytes and speed.
    var rowProgressFraction: Double {
        if status == .running, isLive || videoStage == .preparing { return 0 }
        if let cloudProgress { return min(1, max(0, Double(cloudProgress) / 100)) }
        return progress
    }

    var facebookRowIsWorking: Bool {
        guard origin == "Facebook", case .video = source, status == .running else { return false }
        return videoStage == .preparing || videoStage == .merging || videoStage == .converting
            || ((videoStage == .video || videoStage == .audio) && total <= 0 && progress <= 0)
    }

    var rowShowsFinishingProgress: Bool {
        status == .running && (videoStage == .merging
            || (videoStage == .converting && progress <= 0.05)
            || archiveProgress?.packing == true)
    }

    var isResolvingState: Bool { if case .resolving = status { return true }; return false }
    var isActive: Bool { if case .done = status { return false }; return true }
}

enum Pane: Hashable {
    case active, done, trash, category(Category)
    var title: String {
        switch self {
        case .active: "正在下载"
        case .done: L("已完成")
        case .trash: "回收站"
        case .category(let c): c.rawValue
        }
    }
}

enum EngineState: Equatable { case starting, running, failed(String) }

@MainActor
final class DownloadStore: ObservableObject {
    @Published private(set) var items: [Item] = []
    @Published private(set) var speedHistory: [Double] = Array(repeating: 0, count: 60)
    @Published private(set) var engineState: EngineState = .starting
    @Published var section: Pane = .active
    @Published var search = ""
    @Published var showNewSheet = false
    @Published var newLinksText = ""
    @Published var clipboardLinks: [String]?     // 剪贴板里发现的新链接（一段文字里可能有多个）
    enum NoticeKind { case info, progress, success, warning }

    struct Banner {
        let text: String
        let kind: NoticeKind
        let transferComplete: Bool
    }

    @Published private(set) var banner: Banner?

    var notice: String? {
        get { banner?.text }
        set { showNotice(newValue) }
    }

    private func showNotice(_ text: String?, kind: NoticeKind? = nil, transferComplete: Bool = false) {
        noticeTimer?.cancel()
        guard let text else {
            banner = nil
            return
        }
        let kind = kind ?? (Self.noticeNeedsAttention(text) ? .warning : .info)
        banner = Banner(text: text, kind: kind, transferComplete: transferComplete)
        if noticeAction?.forText == text, noticeAction?.keepVisible == true { return }
        let seconds = transferComplete ? 2 : (kind == .warning ? 20 : (noticeAction?.forText == text ? 15 : 9))
        noticeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.noticeAction = nil
        }
    }

    private func showMCPResult(_ reply: MCPSubtitleReply) {
        guard let path = reply.subtitlePath, reply.subtitleStatus == "done" || reply.subtitleStatus == "partial" else { return }
        let file = URL(fileURLWithPath: path)
        let partial = reply.subtitleStatus == "partial"
        let title = partial ? L("AI 助手 · 字幕部分完成") : L("AI 助手 · 双语字幕已生成")
        let message = title + " · " + file.lastPathComponent + (partial ? " · " + (reply.message ?? "") : "")
        noticeAction = NoticeAction(title: L("在访达中显示"), forText: message, run: {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        })
        showNotice(message, kind: partial ? .warning : .success)
    }

    private func showSubtitleResult(_ message: String, status: SubtitlePolisher.ProcessingResult.Status,
                                    playsTranslationSound: Bool = false,
                                    notifyTitle: String? = nil, notifyItemID: String? = nil, notifyPath: String? = nil) {
        let bannerText = String(message.prefix(while: { !$0.isNewline }))
        switch status {
        case .success:
            showNotice(bannerText, kind: .success)
            if playsTranslationSound {
                Self.playProcessingSound()
                if let notifyTitle {
                    notifySubtitleDone(title: notifyTitle, itemID: notifyItemID, path: notifyPath)
                }
            }
        case .warning:
            showNotice(bannerText, kind: .warning)
        case .skipped:
            showNotice(bannerText, kind: .info)
        }
    }

    static func noticeNeedsAttention(_ text: String) -> Bool {
        ["失败", "无法", "出错", "不足", "过期", "没找到", "连不上", "failed", "can't", "couldn't", "error", "not enough", "expired", "not found"]
            .contains { text.lowercased().contains($0) }
    }
    /// 提示右侧的按钮：重复链接时是「定位任务」，点了滚到那条任务并选中。
    /// 记着它属于哪条提示（forText），提示换了就不再显示，免得点在旧任务上
    struct NoticeAction {
        var title: String
        var forText: String
        var run: () -> Void
        var keepVisible = false
        var help: String? = nil
    }
    @Published var noticeAction: NoticeAction?
    private var noticeTimer: Task<Void, Never>?
    @Published var hoveredID: String?
    @Published var removalTarget: Item?          // 等待确认移除的任务
    struct SubtitleDiscoveryTarget: Identifiable {
        var id: String { release.signature }
        let release: MovieSubtitleLookup.Release
    }
    @Published var subtitleDiscoveryTarget: SubtitleDiscoveryTarget?
    private var embeddedChineseExports: Set<URL> = []

    func exportOriginalEnglish(for video: URL) {
        guard let name = SubtitlePolisher.originalSourceName(for: video) else {
            showNotice(L("未找到原字幕备份"), kind: .warning)
            return
        }
        let panel = NSSavePanel()
        panel.title = L("导出原字幕…")
        panel.nameFieldStringValue = name
        panel.directoryURL = video.deletingLastPathComponent()
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try SubtitlePolisher.exportOriginalSource(for: video, to: destination)
            showNotice(L("已导出原字幕，双语字幕未更改。"), kind: .success)
        } catch CocoaError.fileWriteFileExists {
            showNotice(L("该文件已存在，请换一个文件名，原字幕未更改。"), kind: .warning)
        } catch {
            showNotice(L("无法导出原字幕，请检查保存位置。"), kind: .warning)
        }
    }

    func exportEditingSRT(from source: URL, video: URL) {
        let panel = NSSavePanel()
        panel.title = L("导出剪辑用 SRT…")
        panel.message = L("默认存到「SRT 字幕」子文件夹，避免播放器自动加载两份字幕。")
        if let format = UTType(filenameExtension: "srt") { panel.allowedContentTypes = [format] }
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = String(format: L("%@（剪辑用）.srt"), video.deletingPathExtension().lastPathComponent)
        let outputFolder = video.deletingLastPathComponent().appendingPathComponent("SRT 字幕", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
            panel.directoryURL = outputFolder
        } catch {
            showNotice(L("无法创建「SRT 字幕」文件夹，原字幕未更改。"), kind: .warning)
            return
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let ass = try String(contentsOf: source, encoding: .utf8)
            guard let srt = SubtitlePolisher.editingSRT(from: ass) else {
                showNotice(L("原字幕里没有可导出的内容。"), kind: .warning)
                return
            }
            try Data(srt.utf8).write(to: destination, options: .withoutOverwriting)
            showNotice(L("已导出剪辑用 SRT，原字幕未更改。"), kind: .success)
        } catch CocoaError.fileWriteFileExists {
            showNotice(L("该文件已存在，请换一个文件名，原字幕未更改。"), kind: .warning)
        } catch {
            showNotice(L("无法导出剪辑用 SRT，原字幕未更改。"), kind: .warning)
        }
    }

    func exportEmbeddedChinese(for video: URL) {
        let key = video.standardizedFileURL
        guard embeddedChineseExports.insert(key).inserted else { return }
        showNotice(L("正在读取内嵌中文字幕…"), kind: .progress)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                guard let track = SubtitlePolisher.embeddedSimplifiedTrack(for: key) else {
                    return (false, nil as URL?)
                }
                return (true, SubtitlePolisher.extractEmbeddedSubtitle(for: key, selectedSimplifiedTrack: track))
            }.value
            guard let self else { return }
            self.embeddedChineseExports.remove(key)
            if let file = result.1 {
                self.showSubtitleResult(L("已导出内嵌简体中文字幕，原视频未更改。"), status: .success)
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } else {
                self.showSubtitleResult(result.0 ? L("找到了内嵌简中轨，但无法导出。可在播放器中选择原轨。")
                    : L("未发现可导出的内嵌简中轨。可在播放器中查看现有字幕轨。"), status: .warning)
            }
        }
    }
    @Published var folderDrawerTarget: Item?     // 展开查看文件夹/合集文件抽屉的目标任务
    private var updatingMultiSelection = false
    @Published var selectedID: String? {         // 列表里单击选中的任务（高亮、键盘操作对象）
        didSet {
            guard !updatingMultiSelection else { return }
            let next: Set<String> = selectedID.map { [$0] } ?? []
            if selectedIDs != next { selectedIDs = next }
        }
    }
    @Published var selectedIDs: Set<String> = [] // ⌘ / Shift 多选集合

    func isSelected(_ id: String) -> Bool {
        selectedIDs.contains(id)
    }

    func selectItem(_ id: String, in list: [Item], command: Bool, shift: Bool) {
        if shift, let anchor = selectedID,
           let i = list.firstIndex(where: { $0.id == anchor }),
           let j = list.firstIndex(where: { $0.id == id }) {
            updatingMultiSelection = true
            defer { updatingMultiSelection = false }
            let range = min(i, j)...max(i, j)
            selectedIDs.formUnion(list[range].map(\.id))
            selectedID = id
        } else if command {
            updatingMultiSelection = true
            defer { updatingMultiSelection = false }
            if selectedIDs.contains(id) {
                selectedIDs.remove(id)
                if selectedID == id { selectedID = selectedIDs.first }
            } else {
                if let current = selectedID { selectedIDs.insert(current) }
                selectedIDs.insert(id)
                selectedID = id
            }
        } else {
            if selectedID == id && selectedIDs == [id] {
                clearSelection()
            } else {
                selectedID = id
            }
        }
    }

    func selectAll(in list: [Item]) {
        updatingMultiSelection = true
        defer { updatingMultiSelection = false }
        selectedIDs = Set(list.map(\.id))
        selectedID = list.last?.id
    }

    func clearSelection() {
        selectedID = nil
        selectedIDs.removeAll()
    }

    func polishSubtitles(for videoURL: URL, mode: SubtitleMode, config: SubtitlePolishConfig = .current,
                         preservePreviousTranslation: Bool = false,
                         onCompletion: ((SubtitlePolisher.ProcessingResult) -> Void)? = nil) {
        guard !SubtitlePolisher.sharesSubtitleName(videoURL) else {
            showNotice(SubtitlePolisher.nameConflictMessage, kind: .warning)
            onCompletion?(.init(SubtitlePolisher.nameConflictMessage, .warning))
            return
        }
        // Translation can complete with an aligned existing Chinese sidecar.
        guard mode == .translate || !mode.isAI || config.isConfiguredForAI else {
            notice = L("请在设置中启用并配置 AI 字幕服务")
            onCompletion?(.init(notice ?? L("AI 字幕服务尚未配置"), .warning))
            return
        }
        let pathKey = videoURL.path
        let jobIndex = videoJobs.firstIndex { $0.filePath == pathKey && $0.state == .done }
        if localProcessingByPath[pathKey] != nil || (jobIndex.map { videoJobs[$0].subtitleProcessing == true } == true) {
            notice = L("此视频的字幕正在处理")
            onCompletion?(.init(L("此视频的字幕正在处理"), .skipped))
            return
        }
        showNotice(mode.progressTitle, kind: .progress)
        localProcessingByPath[pathKey] = Item.LocalProcessing(label: L("正在翻译字幕"), detail: L("准备中…"), progress: 0.05)
        if let jobIndex, mode.isAI {
            var job = videoJobs[jobIndex]
            job.subtitleProcessing = true
            job.subtitleResultStatus = nil
            job.stage = .translating
            job.progress = 0.05
            job.subtitleNotice = notice
            videoJobs[jobIndex] = job
            saveVideos()
            rebuild()
        } else {
            rebuild()
        }
        let singleVideoSubtitleRequest = jobIndex.map { videoJobs[$0].options?.explicitSingleSubtitleRequest == true } == true
        let useChineseEnglish = mode == .translate && !singleVideoSubtitleRequest
            && jobIndex.map { videoJobs[$0].options?.transcribeForBilingual == true } == true
        let onTranscribeProgress: @Sendable (Double) -> Void = { [weak self] pct in
            Task { @MainActor in
                guard let self, self.localProcessingByPath[pathKey] != nil else { return }
                self.localProcessingByPath[pathKey] = Item.LocalProcessing(
                    label: L("正在转写语音"),
                    detail: L("本地识别语音中…"),
                    progress: max(0.05, min(0.99, 0.05 + pct * 0.94)), isTranscribing: true
                )
                self.rebuild()
            }
        }
        let onTranslateProgress: @Sendable (Int, Int) -> Void = { [weak self] completed, total in
            Task { @MainActor in
                guard let self, self.localProcessingByPath[pathKey] != nil else { return }
                self.localProcessingByPath[pathKey] = Item.LocalProcessing(
                    label: L("正在翻译字幕"),
                    detail: "\(completed * 100 / max(1, total))%",
                    progress: max(0.05, min(0.99, Double(completed) / Double(max(1, total))))
                )
                self.rebuild()
            }
        }
        manualSubtitleTasks[pathKey] = Task { [weak self] in
            defer {
                self?.manualSubtitleTasks[pathKey] = nil
                if Task.isCancelled {
                    self?.localProcessingByPath[pathKey] = nil
                    self?.rebuild()
                }
            }
            guard !Task.isCancelled else { return }
            var generatedEnglish: SubtitlePolisher.GeneratedEnglish? = (mode == .translate)
                ? self?.restoredOriginalReceipts.removeValue(forKey: pathKey)
                : nil
            if SubtitlePolisher.findSubtitle(for: videoURL, preferForeign: mode == .translate) == nil && !SubtitlePolisher.hasBackup(for: videoURL) {
                let extraction = Task.detached(priority: .userInitiated) {
                    SubtitlePolisher.extractEmbeddedSubtitle(for: videoURL, preferForeign: mode == .translate, requireNewFile: true)
                }
                let extracted = await withTaskCancellationHandler {
                    await extraction.value
                } onCancel: { extraction.cancel() }
                guard !Task.isCancelled else { return }
                if let extracted { generatedEnglish = .init(video: videoURL, created: extracted) }
                if extracted == nil, config.isConfiguredForAI || !mode.isAI {
                    if let tools = SubtitleTranscriber.configuredTools {
                        self?.localProcessingByPath[pathKey] = Item.LocalProcessing(label: L("正在转写语音"), detail: L("正在提取音轨…"), progress: 0.05, isTranscribing: true)
                        self?.rebuild()
                        let recognition = Task.detached(priority: .userInitiated) { () -> SubtitleTranscriber.Outcome? in
                            try? SubtitleTranscriber.transcribe(videoURL, tools: tools) { bin, args in
                                let proc = Process()
                                proc.executableURL = URL(fileURLWithPath: bin)
                                proc.arguments = args
                                proc.standardOutput = FileHandle.nullDevice
                                let errPipe = Pipe()
                                proc.standardError = errPipe
                                try Task.checkCancellation()
                                try proc.run()
                                let reader = errPipe.fileHandleForReading
                                var pending = Data()
                                while true {
                                    if Task.isCancelled { if proc.isRunning { proc.terminate() }; break }
                                    let chunk = reader.availableData
                                    if chunk.isEmpty { break }
                                    pending.append(chunk)
                                    while let idx = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                                        let lineData = pending.prefix(upTo: idx)
                                        pending.removeSubrange(...idx)
                                        if let line = String(data: lineData, encoding: .utf8),
                                           let pct = SubtitleTranscriber.parseWhisperProgress(line: line) {
                                            onTranscribeProgress(pct)
                                        }
                                    }
                                }
                                proc.waitUntilExit()
                                return proc.terminationStatus == 0
                            }
                        }
                        let outcome = await withTaskCancellationHandler {
                            await recognition.value
                        } onCancel: { recognition.cancel() }
                        guard !Task.isCancelled else { return }
                        if case .generated(let source) = outcome {
                            generatedEnglish = .init(video: videoURL, created: source)
                        }
                        if case .skippedChinese = outcome {
                            let msg = L("识别到中文原声，已跳过翻译。")
                            guard let self else { return }
                            self.localProcessingByPath.removeValue(forKey: pathKey)
                            if let index = self.videoJobs.firstIndex(where: { $0.filePath == pathKey && $0.state == .done }) {
                                var job = self.videoJobs[index]
                                job.subtitleProcessing = nil
                                job.stage = nil
                                job.subtitleNotice = msg
                                job.subtitleResultStatus = .skipped
                                self.updateVideo(job, announcesSubtitleResult: false)
                            } else {
                                self.rebuild()
                            }
                            self.showSubtitleResult(msg, status: .skipped)
                            onCompletion?(.init(msg, .skipped))
                            return
                        }
                        if case .noSpeech = outcome {
                            let msg = L("未检测到可转写的对白，已跳过字幕生成。")
                            guard let self else { return }
                            self.localProcessingByPath.removeValue(forKey: pathKey)
                            if let index = self.videoJobs.firstIndex(where: { $0.filePath == pathKey && $0.state == .done }) {
                                var job = self.videoJobs[index]
                                job.subtitleProcessing = nil
                                job.stage = nil
                                job.subtitleNotice = msg
                                job.subtitleResultStatus = .skipped
                                self.updateVideo(job, announcesSubtitleResult: false)
                            } else {
                                self.rebuild()
                            }
                            self.showSubtitleResult(msg, status: .skipped)
                            onCompletion?(.init(msg, .skipped))
                            return
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            self?.localProcessingByPath[pathKey] = Item.LocalProcessing(label: L("正在翻译字幕"), detail: L("准备中…"), progress: 0.05)
            self?.rebuild()
            let result = await SubtitlePolisher.process(videoURL: videoURL, config: config, mode: mode,
                                                          chineseEnglish: useChineseEnglish,
                                                          translateChineseSource: singleVideoSubtitleRequest && mode == .translate,
                                                          preservePreviousTranslation: preservePreviousTranslation,
                                                          generatedEnglish: generatedEnglish,
                                                          progress: onTranslateProgress)
                ?? SubtitlePolisher.ProcessingResult(L("未找到外挂或内嵌字幕，可在设置中配置本地语音识别"), .warning)
            guard !Task.isCancelled, let self else { return }
            self.localProcessingByPath.removeValue(forKey: pathKey)
            if let index = self.videoJobs.firstIndex(where: { $0.filePath == pathKey && $0.state == .done }) {
                var job = self.videoJobs[index]
                job.subtitleProcessing = nil
                job.stage = nil
                job.progress = 1.0
                job.subtitleNotice = result.message
                job.subtitleResultStatus = result.status
                if let output = result.outputURL { job.subtitleOutputPath = output.path }
                self.updateVideo(job, announcesSubtitleResult: false)
            } else {
                self.rebuild()
            }
            self.showSubtitleResult(result.message, status: result.status,
                                    playsTranslationSound: result.playsTranslationSound,
                                    notifyTitle: videoURL.deletingPathExtension().lastPathComponent,
                                    notifyPath: videoURL.path)
            onCompletion?(result)
        }
    }

    func restoreSubtitles(for videoURL: URL) {
        let outcome = SubtitlePolisher.restoreOriginalWithReceipt(for: videoURL)
        if outcome.restored {
            if let receipt = outcome.receipt {
                restoredOriginalReceipts[videoURL.standardizedFileURL.path] = receipt
            }
            showNotice(L("已恢复原字幕"), kind: .success)
        } else {
            showNotice(L("未能恢复原字幕，请检查备份或同名文件。"), kind: .warning)
        }
    }

    private var burningSubtitlePaths = Set<String>()
    private var localProcessingByPath: [String: Item.LocalProcessing] = [:]
    private var manualSubtitleTasks: [String: Task<Void, Never>] = [:]
    private var restoredOriginalReceipts: [String: SubtitlePolisher.GeneratedEnglish] = [:]

    struct SubtitleExportRuntime {
        var hasFFmpeg: @MainActor () -> Bool = { Thumbnails.ffmpeg != nil }
        var prepareFFmpeg: @MainActor () async -> Void = { _ = await MediaRuntime.ensureFFmpeg() }
        var render: @Sendable (URL, @escaping @Sendable (Double) -> Void) -> URL? = { url, progress in
            SubtitlePolisher.burnHardSubtitles(videoURL: url, progress: progress)
        }
    }

    @discardableResult
    func burnHardSubtitles(for videoURL: URL, runtime: SubtitleExportRuntime = .init()) -> Task<Void, Never>? {
        let key = videoURL.path
        guard burningSubtitlePaths.insert(key).inserted else { return nil }
        guard FileManager.default.isReadableFile(atPath: key),
              SubtitlePolisher.preferredBurnSubtitle(for: videoURL) != nil else {
            burningSubtitlePaths.remove(key)
            noticeAction = nil
            showNotice(L("找不到原视频或同目录的字幕文件，无法导出。"), kind: .warning)
            return nil
        }

        let needsFFmpeg = !runtime.hasFFmpeg()
        let preparing = L("正在补齐视频处理组件…")
        let exporting = L("正在导出带字幕视频")
        let firstLabel = needsFFmpeg ? preparing : exporting
        localProcessingByPath[key] = Item.LocalProcessing(label: firstLabel, detail: nil, progress: needsFFmpeg ? 0 : 0.05)
        rebuild()
        noticeAction = nil
        showNotice(firstLabel, kind: .progress)

        let onProgress: @Sendable (Double) -> Void = { [weak self] pct in
            Task { @MainActor in
                guard let self, self.burningSubtitlePaths.contains(key) else { return }
                self.localProcessingByPath[key] = Item.LocalProcessing(label: exporting, detail: nil, progress: pct)
                self.rebuild()
            }
        }
        return Task { [weak self] in
            guard let self else { return }
            defer {
                self.burningSubtitlePaths.remove(key)
                self.localProcessingByPath.removeValue(forKey: key)
                self.rebuild()
            }

            if needsFFmpeg {
                await runtime.prepareFFmpeg()
                guard !Task.isCancelled else { return }
                // 字幕压制只需要 FFmpeg；即使一并补齐的 ffprobe 失败，也不挡住这个操作。
                guard runtime.hasFFmpeg() else {
                    let message = L("视频处理组件补齐失败，未导出。可前往设置重试。")
                    self.noticeAction = NoticeAction(title: L("打开下载设置"), forText: message, run: {
                        SettingsNavigation.shared.open(.download)
                    })
                    self.showNotice(message, kind: .warning)
                    return
                }
                guard FileManager.default.isReadableFile(atPath: key),
                      SubtitlePolisher.preferredBurnSubtitle(for: videoURL) != nil else {
                    self.noticeAction = nil
                    self.showNotice(L("找不到原视频或同目录的字幕文件，无法导出。"), kind: .warning)
                    return
                }
                self.localProcessingByPath[key] = Item.LocalProcessing(label: exporting, detail: nil, progress: 0.05)
                self.rebuild()
                self.noticeAction = nil
                self.showNotice(exporting, kind: .progress)
            }

            let render = runtime.render
            let output = await Task.detached(priority: .userInitiated) {
                render(videoURL, onProgress)
            }.value
            if let output {
                let msg = String(localized: "已导出带字幕视频：\(output.lastPathComponent)")
                self.noticeAction = NoticeAction(title: L("在访达中显示"), forText: msg, run: {
                    NSWorkspace.shared.activateFileViewerSelecting([output])
                })
                self.showNotice(msg, kind: .success)
                self.notifyExportDone(file: output)
            } else {
                self.noticeAction = nil
                self.showNotice(L("导出带字幕视频失败，请确认视频同目录存在字幕文件"), kind: .warning)
            }
        }
    }
    /// 要让列表滚过去的任务 id（重复添加时定位到已有那条）
    @Published var scrollTarget: String?
    /// 刚跳过去的任务：高亮闪两下，眼睛能跟上（值变化才会重放动画）
    @Published var flashID: String?

    let thumbs = Thumbnails()
    var openMainWindow: (() -> Void)?
    private var watcher: ClipboardWatcher?
    private var gateway: Gateway?
    private let weChatHandoff = WeChatHandoff()
    private var weChatParsingShares = Set<String>()
    private let host = EngineHost()
    private let videoRunner = VideoSiteRunner()
    private var queuedVideos: [UUID: @MainActor () -> Void] = [:]
    private var nativeStarts: [String: @MainActor () async -> Void] = [:]
    private var admission = TransferAdmission()
    private var batchChime = BatchChime()
    private var heldSubmissions = false
    private var inFlightSubmissions: Set<String> { admission.submitting.union(admission.awaitingPoll) }

    private func enqueueVideo(_ job: VideoJob, into dir: URL, headers: [String: String], config: SubtitlePolishConfig) {
        let selected = (job.options ?? .init()).runConfig(config)
        queuedVideos[job.id] = { [weak self] in
            self?.videoRunner.start(job, into: dir, headers: headers, subtitleConfig: selected) { [weak self] updated in
                Task { @MainActor in self?.updateVideo(updated) }
            }
        }
        admission.enqueue(job.id.uuidString)
    }

    private func drainTransfers() {
        if admission.waiting.isEmpty { heldSubmissions = false; return }
        guard !heldSubmissions else { return }
        var occupied = videoJobs.filter { ($0.state == .running || $0.subtitleProcessing == true) && queuedVideos[$0.id] == nil }.count
        occupied += engineItems.filter { $0.status == .running || $0.status == .waiting || $0.isResolvingState }.count
        while let next = admission.next(limit: Prefs.maxRunning, active: occupied) {
            if let start = nativeStarts.removeValue(forKey: next) {
                Task {
                    if pending.contains(where: { $0.id == next }) { await start() }
                    admission.release(next)
                    if pending.contains(where: { $0.id == next }) { dropPending(next) }
                    rebuild()
                }
            } else {
                admission.release(next)
                if let uuid = UUID(uuidString: next), let start = queuedVideos.removeValue(forKey: uuid) {
                    occupied += 1
                    start()
                }
            }
        }
    }

    private func endBatchMember(_ id: String, succeeded: Bool, translated: Bool = false) {
        switch batchChime.finish(id, succeeded: succeeded, translated: translated) {
        case .translation where Prefs.processingSound: Self.playProcessingSound()
        case .translation, .download: if Prefs.doneSound { Self.playDoneSound() }
        case .none: break
        }
    }

    private let receiptGate = NativeReceiptGate()

    private func submitNative(_ ticket: String, restoreID: String?,
                              create: @MainActor () async throws -> String) async throws -> String? {
        let existing = Set(engineItems.map(\.id)).union(admission.awaitingPoll)
        let result = try await receiptGate.submit(ticket: ticket, knownIDs: existing,
            pending: { self.pending.contains(where: { $0.id == ticket }) },
            create: create,
            withdraw: { id in try await self.host.client.delete(id, withFiles: false) },
            accepted: { id, finishedEarly in
                self.admission.release(ticket, receipt: finishedEarly ? nil : id)
                self.batchChime.accepted(ticket, as: id)
                self.acceptRestored(restoreID)
                if finishedEarly {
                    if self.batchChime.contains(id) { self.endBatchMember(id, succeeded: true) }
                    else if Prefs.doneSound { Self.playDoneSound() }
                }
            },
            releaseUnmatched: { if Prefs.doneSound { Self.playDoneSound() } })
        switch result {
        case .accepted(let id): return id
        case .duplicate:
            if pending.contains(where: { $0.id == ticket }) { notice = L("任务已存在，未重复添加。") }
        case .cancelled: await poll()
        case .withdrawalFailed:
            notice = L("任务已提交，未能撤回。请检查下载列表。")
            await poll()
        }
        return nil
    }

    private var weChatTasks: [UUID: Task<Void, Never>] = [:]
    private let sleepGuard = SleepGuard()
    private var videoJobs: [VideoJob] = []
    private var mcpSubtitleJobs: [UUID: MCPSubtitleJob] = [:]
    private let archives = ArchiveDownloads()
    private var readingFeishuDocuments: Set<URL> = []
    private let baiduDownloads = BaiduDownloads()
    private var pending: [Item] = []
    /// 还在解析（找种子信息）的磁力 / 种子，存盘：解析可能要很久，期间重启 App 不能丢，避免解析期间重启后丢失
    /// originLink：这条任务的原始链接（磁力 / 网页）。从迅雷收回时用本地种子建任务，但菜单里的
    /// 「交给云盘离线」「用迅雷下载」还得靠原始链接，不记下来这两项就没了（11-01 用户反馈右键菜单变空）
    struct PendingRecord: Codable, Equatable {
        var link: String; var headers: [String: String]; var name: String?; var dir: String; var selectFiles: [Int]?
        var originLink: String? = nil; var carryDownloaded: Int64? = nil; var carryTotal: Int64? = nil
        var title: String? = nil; var verifyExisting: Bool? = nil; var replacingThunderID: String? = nil
    }
    private var pendingRecords: [String: PendingRecord] = [:]
    private var pendingRecordFile = VideoRecordFile(url: EngineConfig.supportDir.appendingPathComponent("pending.json"))
    private var deferredPendingRecords = [PendingRecord]()
    private var replayingPending = false

    @discardableResult private func savePending() -> Bool {
        if replayingPending { return true } // The on-disk list stays intact during a synchronous replay.
        guard (try? pendingRecordFile.save(deferredPendingRecords + Array(pendingRecords.values))) == true else {
            notice = L("待解析任务记录无法保存，已保留原记录。")
            return false
        }
        return true
    }

    private func dropPending(_ id: String) {
        admission.cancel(id)
        nativeStarts[id] = nil
        endBatchMember(id, succeeded: false)
        pending.removeAll { $0.id == id }
        if pendingRecords.removeValue(forKey: id) != nil { savePending() }
    }

    /// 启动时把上次没解析完的接着解析
    private func restorePending() {
        guard !deferredPendingRecords.isEmpty, pendingRecordFile.canWrite else { return }
        let list = deferredPendingRecords
        deferredPendingRecords = []
        replayingPending = true
        for r in list {
            let count = pendingRecords.count
            let carry = r.carryDownloaded.map { (downloaded: $0, total: r.carryTotal ?? $0) }
            start(link: r.link, headers: r.headers, name: r.name, dir: URL(fileURLWithPath: r.dir), selectFiles: r.selectFiles,
                  carry: carry, title: r.title, originLink: r.originLink, verifyExisting: r.verifyExisting ?? false,
                  replacingThunderID: r.replacingThunderID)
            if pendingRecords.count == count { deferredPendingRecords.append(r) }
        }
        replayingPending = false
        savePending()
    }
    private var engineItems: [Item] = []
    private var lastStatus: [String: Item.Status] = [:]
    private var engineSeeded = false   // 启动后第一次拿到内核任务列表之前，已完成的都是老任务，不发通知
    private var engineSettled = false  // 内核已启动且设置已写入（新磁力要带上 tracker）；之前收到的链接先排队
    private var waitingForEngine: [() -> Void] = []
    private var smoothSpeed: [String: Double] = [:]
    /// 校验刚结束的时间：内核的速度是滚动窗口，校验时读硬盘的 30–40 MB/s 会当下载速度残留几秒（11-04 实测）
    private var checkedAt: [String: Date] = [:]
    /// 已处理过「校验完成」的任务：校验只要几秒时，轮询可能看不到 checking，直接看到 complete
    private var verifiedSeen: Set<String> = []
    private var autoRetries: [String: (count: Int, at: Date)] = [:]
    private var slowSince: [String: Date] = [:]
    private var noSpeedSince: [String: Date] = [:]
    private var thunderJobs: [ThunderJob] = ThunderBridge.load()

    /// 云盘离线（PikPak）中的任务：云端下好后拉回本地
    struct CloudJob: Codable, Equatable {
        var id: String; var title: String; var link: String; var dir: String
        var engineID: String?; var partial: String?; var total: Int64
        var taskID = ""; var fileID = ""; var progress = 0; var createdAt = Date()
        var lastProgressAt: Date?
        var pendingRecord: PendingRecord?
        var thunderJob: ThunderJob?
        var pulling: [String]?      // 已在从云盘拉回的内核任务
        var includesAllCloudFiles: Bool? // 旧任务无法确认时保留云端内容
        var preparingPulls: Bool? // 创建拉回任务尚未全部完成，可在重启后恢复原任务
        var cleanupReady: Bool?
        var cleanupPath: String?
        var cleanupSize: Int64?
        var cleanupAccount: String?
        var cleanupFiles: [CloudLocalFile]?
        var spaceRetried: Bool?     // 空间不足后已清回收站重交过一次
        /// 拉回本地的文件；旧记录只有单个路径
        var localCopies: [CloudLocalFile] {
            if let cleanupFiles { return cleanupFiles }
            guard let cleanupPath, let cleanupSize else { return [] }
            return [CloudLocalFile(path: cleanupPath, size: cleanupSize)]
        }
    }
    struct CloudLocalFile: Codable, Equatable { var path: String; var size: Int64 }
    @Published private var cloudJobs: [CloudJob] = []
    private var cloudRecordFile = VideoRecordFile(url: EngineConfig.supportDir.appendingPathComponent("cloud.json"), iso8601: true)
    var cloudCleanupCount: Int { cloudJobs.filter { $0.cleanupReady == true }.count }
    private var protectedEngineIDs: Set<String> {
        Set(thunderJobs.compactMap(\.sourceEngineID) + cloudJobs.compactMap(\.engineID)
            + cloudJobs.compactMap { $0.thunderJob?.sourceEngineID }
            + cloudJobs.filter { $0.preparingPulls == true }.flatMap { $0.pulling ?? [] })
    }
    private var cloudPolling = false
    @discardableResult private func saveCloud() -> Bool {
        guard (try? cloudRecordFile.save(cloudJobs)) == true else {
            notice = L("云盘任务记录无法保存，原文件已保留。")
            return false
        }
        return true
    }

    static func createCloudPulls(_ files: [PikPak.RemoteFile], create: (PikPak.RemoteFile) async throws -> String,
                                 rollback: (String) async -> Void) async throws -> [String] {
        var created: [String] = []
        do {
            for file in files { created.append(try await create(file)) }
            return created
        } catch {
            for id in created { await rollback(id) }
            throw error
        }
    }

    static func cloudCopyCanBeRemoved(file: URL?, expectedSize: Int64) -> Bool {
        guard let file, expectedSize > 0,
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value else { return false }
        return size == expectedSize
    }

    static func cloudCleanupAllowed(account: String?, currentAccount: String?, path: String?, size: Int64?) -> Bool {
        guard let account, !account.isEmpty, account == currentAccount, let path, let size else { return false }
        return cloudCopyCanBeRemoved(file: URL(fileURLWithPath: path), expectedSize: size)
    }

    static func cloudCleanupAllowed(account: String?, currentAccount: String?, files: [CloudLocalFile]) -> Bool {
        !files.isEmpty && files.allSatisfy { cloudCleanupAllowed(account: account, currentAccount: currentAccount, path: $0.path, size: $0.size) }
    }

    static func rollbackCloudPulls(_ ids: [String], existing: Set<String>, delete: (String) async throws -> Void) async throws {
        for id in ids where existing.contains(id) { try await delete(id) }
    }

    static func unrecordedCloudPulls(_ job: CloudJob, tasks: [EngineTask]) -> [String] {
        let directory = URL(fileURLWithPath: job.dir).standardizedFileURL
        guard directory.lastPathComponent == job.id,
              HandoffFiles.isCloudHolderName(directory.deletingLastPathComponent().lastPathComponent) else { return [] }
        let known = Set(job.pulling ?? [])
        return tasks.compactMap { task in
            guard !known.contains(task.id), task.id != job.engineID,
                  let path = task.meta.opts?.path,
                  URL(fileURLWithPath: path).standardizedFileURL == directory else { return nil }
            return task.id
        }
    }

    /// 回收站（参照迅雷）：移除的任务留一条记录，能重新下载、找到文件
    struct RemovedRecord: Codable, Identifiable, Equatable {
        var id: String; var title: String; var origin: String; var link: String
        var path: String?; var size: Int64; var removedAt: Date; var filesTrashed: Bool
        var identity: FileIdentity? = nil
        var moveResult: MoveResult? = nil

        enum MoveResult: String, Codable { case notRequested, pending, confirmed, failed }

        var hasDownloadLink: Bool { !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var revealURL: URL? {
            guard moveResult != .confirmed, moveResult != .pending, !filesTrashed,
                  let path, let identity, identity == FileIdentity.at(URL(fileURLWithPath: path)) else { return nil }
            return URL(fileURLWithPath: path)
        }

        var stateLabel: String {
            if moveResult == .confirmed { return L("文件已移到废纸篓") }
            if moveResult == .pending { return L("正在移到废纸篓…") }
            if moveResult == .failed { return L("未确认移到废纸篓") }
            if moveResult == nil { return L("旧记录，文件位置未核实") }
            return revealURL == nil ? L("未在原位置找到文件") : L("文件还在原位置")
        }
    }

    struct FileIdentity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let createdAtMillis: Int64?

        static func at(_ url: URL) -> Self? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let type = attrs[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory,
                  let dev = attrs[.systemNumber] as? NSNumber,
                  let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
            return .init(device: dev.uint64Value, inode: inode.uint64Value, createdAtMillis: (attrs[.creationDate] as? Date).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) })
        }
    }
    @Published private(set) var removedRecords: [RemovedRecord] = []
    private var committedRemoved: [RemovedRecord] = []
    private var removedRecordFile = VideoRecordFile(url: EngineConfig.supportDir.appendingPathComponent("removed.json"), iso8601: true)

    private func loadTaskRecords() {
        do { cloudJobs = try cloudRecordFile.load(CloudJob.self) }
        catch { notice = L("云盘任务记录无法读取，已保护原文件。") }
        do { deferredPendingRecords = try pendingRecordFile.load(PendingRecord.self) }
        catch { notice = L("待解析记录无法读取，已保护原文件。") }
        do {
            removedRecords = try removedRecordFile.load(RemovedRecord.self).map { record in
                var record = record
                if record.moveResult == .pending { record.moveResult = .failed }
                return record
            }
            committedRemoved = removedRecords
        } catch { notice = L("回收站记录无法读取，已保护原文件。") }
    }

    @discardableResult private func saveRemoved() -> Bool {
        guard (try? removedRecordFile.save(removedRecords)) == true else {
            removedRecords = committedRemoved
            notice = L("回收站记录无法保存，已保留上一份记录。")
            return false
        }
        committedRemoved = removedRecords
        return true
    }

    private func acceptRestored(_ id: String?) {
        guard let id, let index = removedRecords.firstIndex(where: { $0.id == id }) else { return }
        removedRecords.remove(at: index)
        saveRemoved()
    }
    func linkForRemovedItem(_ item: Item) -> String {
        item.link.isEmpty ? (videoJobs.first { $0.id.uuidString == item.id }?.url ?? "") : item.link
    }

    private func recordRemoval(_ item: Item, path: URL?, identity: FileIdentity?, moveResult: RemovedRecord.MoveResult) -> String? {
        let link = linkForRemovedItem(item)
        let key = UUID().uuidString
        removedRecords.insert(RemovedRecord(id: key, title: item.title, origin: item.origin, link: link,
                                            path: path?.path, size: item.total, removedAt: Date(),
                                            filesTrashed: false, identity: identity, moveResult: moveResult), at: 0)

        return saveRemoved() ? key : nil
    }

    private func updateMoveResult(_ outcome: RemovedRecord.MoveResult, for key: String) {
        guard let i = removedRecords.firstIndex(where: { $0.id == key }) else { return }
        removedRecords[i].moveResult = outcome
        removedRecords[i].filesTrashed = outcome == .confirmed
        saveRemoved()
        if outcome == .failed { notice = L("任务已移除，但未能将文件移到废纸篓") }
    }

    func redownload(_ r: RemovedRecord) {
        guard r.hasDownloadLink else { notice = L("这条记录没有保存链接，无法重新下载"); return }
        if LinkKind.isWeChatChannelShare(r.link) || LinkKind.baiduShareURL(r.link) != nil
            || LinkKind.quarkShareURL(r.link) != nil || LinkKind.alipanShareURL(r.link) != nil {
            request([r.link]); return
        }
        request([r.link], restoreID: r.id)
    }
    func revealRemovedRecord(_ r: RemovedRecord) {
        guard let url = removedRecords.first(where: { $0.id == r.id })?.revealURL else {
            notice = L("无法确认原文件位置")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func deleteRecord(_ r: RemovedRecord) { removedRecords.removeAll { $0.id == r.id }; saveRemoved() }
    // 只删除回收站记录；不触碰原文件、macOS 废纸篓或下载任务。
    func deleteRecords(withIDs ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let countBefore = removedRecords.count
        removedRecords.removeAll { ids.contains($0.id) && $0.moveResult != .pending }
        if removedRecords.count != countBefore { saveRemoved() }
    }

    func clearRecords() { removedRecords.removeAll(); saveRemoved() }
    private var rescuePrompted = Set<String>()
    private var rescueWaitingKey: String?
    /// 云盘通道现在能用：已关联且登录没失效
    var hasCloudRoute: Bool { PikPak.loggedInUser != nil && !PikPak.sessionInvalid }

    // MARK: 定时下载

    nonisolated static func insideSchedule(hour: Int, from: Int, to: Int) -> Bool {
        if from == to { return true }
        return from < to ? (hour >= from && hour < to) : (hour >= from || hour < to)
    }

    private static let scheduleHeldKey = "scheduleHeldIDs", scheduleSeenKey = "scheduleSeenIDs"
    private var scheduleHeld = Set(UserDefaults.standard.stringArray(forKey: DownloadStore.scheduleHeldKey) ?? [])
    /// 这轮时段外已经处理过的任务：用户手动继续的不再暂停
    private var scheduleSeen = Set(UserDefaults.standard.stringArray(forKey: DownloadStore.scheduleSeenKey) ?? [])

    private func saveSchedule() {
        UserDefaults.standard.set(Array(scheduleHeld), forKey: Self.scheduleHeldKey)
        UserDefaults.standard.set(Array(scheduleSeen), forKey: Self.scheduleSeenKey)
    }

    func applyDownloadSchedule() {
        let hour = Calendar.current.component(.hour, from: Date())
        let inside = !Prefs.scheduleOn || Self.insideSchedule(hour: hour, from: Prefs.scheduleFrom, to: Prefs.scheduleTo)
        if inside {
            let held = scheduleHeld
            guard !held.isEmpty || !scheduleSeen.isEmpty else { return }
            scheduleHeld = []; scheduleSeen = []; saveSchedule()
            let alive = engineItems.filter { held.contains($0.id) && $0.status == .paused }
            guard !alive.isEmpty else { return }
            Task {
                for item in alive { try? await host.client.resume(item.id) }
                notice = String(localized: "到下载时段了，已继续 \(alive.count) 条任务")
                await poll()
            }
            return
        }
        let targets = engineItems.filter { ($0.status == .running || $0.status == .waiting) && !scheduleSeen.contains($0.id) && !protectedEngineIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        for item in targets { scheduleSeen.insert(item.id); scheduleHeld.insert(item.id) }
        saveSchedule()
        Task {
            for item in targets { try? await host.client.pause(item.id) }
            let from = String(format: "%02d:00", Prefs.scheduleFrom)
            notice = String(localized: "现在不在下载时段，已暂停 \(targets.count) 条任务，\(from) 自动继续")
            await poll()
        }
    }

    private var recentFailures = Diagnostics.Recent()

    func hasRecentFailure(at now: Date) -> Bool {
        !recentFailures.snapshot(items, now: now).isEmpty
    }

    func exportDiagnostics(for item: Item? = nil) {
        let selectedID = item?.id
        Diagnostics.save(selected: selectedID != nil) {
            self.recentFailures.snapshot(self.items, selectedID: selectedID)
        }
    }

    func feedbackVideoLink(for item: Item) -> YouTubeVideoLink? {
        guard case .video(let id) = item.source, case .failed = item.status,
              let video = videoJobs.first(where: { $0.id == id }) else { return nil }
        return YouTubeVideoLink(video.url)
    }

    /// 下不动时的出路：迅雷排前面（本机直连、不花代理流量），云盘写明会消耗代理流量。
    /// 登录 PikPak 成功后自动把这条任务交过去
    func offerRescue(_ item: Item) {
        let alert = NSAlert()
        alert.messageText = L("这条任务下不动了")
        alert.informativeText = L("这个资源在 BT 网络里几乎没人分享，可以换一条路接着下：\n\n迅雷：用本机的迅雷接着下，下完回到原来的保存位置。走本机直连，不消耗代理流量。\n\nPikPak 云盘：由它的服务器先下好，再取回本机，用完自动清理。取回走系统代理，会消耗代理流量；免费账号每天约 3 次，需要科学上网。")
        alert.addButton(withTitle: ThunderBridge.installed ? L("用迅雷下载") : L("去安装迅雷"))
        alert.addButton(withTitle: L("登录 PikPak"))
        alert.addButton(withTitle: L("先不用"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if ThunderBridge.installed { handToThunder(item) } else { ThunderBridge.openOfficialSite() }
        case .alertSecondButtonReturn:
            rescueWaitingKey = item.linkKey
            NotificationCenter.default.post(name: PikPak.relinkRequested, object: nil)
        default: break
        }
    }

    /// 自动转云盘前先问一句：取回这段走代理，流量算在用户头上。
    /// 同一条任务只问一次；同一轮里多条卡住合成一个框，不连环弹（11-06 用户定）
    func queueCloudConsent(_ item: Item) {
        guard !cloudAsked.contains(item.linkKey) else { return }
        cloudAsked.insert(item.linkKey)
        if !cloudConsentQueue.contains(where: { $0.linkKey == item.linkKey }) { cloudConsentQueue.append(item) }
        guard !cloudConsentShowing else { return }
        cloudConsentShowing = true
        Task { @MainActor in
            // 等一拍，同一轮轮询里其它卡住的任务也进来，一起问
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            while !cloudConsentQueue.isEmpty {
                let batch = cloudConsentQueue
                cloudConsentQueue.removeAll()
                let used: Int?
                do {
                    used = try await PikPak.shared.offlinesUsedToday()
                } catch PikPak.PikPakError.sessionExpired, PikPak.PikPakError.notLoggedIn {
                    promptPikPakRelink(for: batch.first)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                } catch {
                    used = nil
                }
                switch askCloudConsent(batch, used: used) {
                case .cloud:
                    for one in batch { sendToCloud(one, consented: true) }
                case .thunder:
                    if ThunderBridge.installed { for one in batch { handToThunder(one, promptIfMissing: false) } }
                    else { ThunderBridge.openOfficialSite() }
                case .later:
                    break
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            cloudConsentShowing = false
        }
    }

    private enum CloudConsent { case cloud, thunder, later }

    private func askCloudConsent(_ batch: [Item], used: Int?) -> CloudConsent {
        let alert = NSAlert()
        let total = batch.reduce(Int64(0)) { $0 + max(0, $1.total) }
        alert.messageText = batch.count == 1
            ? L("这条下不动了，要用云盘离线接着下吗？")
            : String(localized: "有 \(batch.count) 条下不动了，要用云盘离线接着下吗？")
        let subject = batch.count == 1 ? String(localized: "「\(batch[0].title)」") : L("这些任务")
        var lines = [String(localized: "\(subject)在 BT 网络里几乎没人分享。PikPak 的服务器会先把它下到云端，再取回本机。")]
        var traffic = total > 0
            ? String(localized: "取回这段走系统代理，约 \(total.bytesText) 会算在你的代理流量里。")
            : L("取回这段走系统代理，会消耗你的代理流量。")
        if let used { traffic += String(localized: " 免费账号每天约 \(PikPak.freeDailyOfflines) 次离线，今天已用 \(used) 次。") }
        lines.append(traffic)
        lines.append(ThunderBridge.installed
            ? L("装了迅雷的话，同样的资源走迅雷不花代理流量。")
            : L("装上迅雷的话，同样的资源走迅雷不花代理流量。"))
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: L("用云盘下载（消耗代理流量）"))
        alert.addButton(withTitle: ThunderBridge.installed ? L("交给迅雷") : L("先去装迅雷"))
        alert.addButton(withTitle: L("继续等"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .cloud
        case .alertSecondButtonReturn: return .thunder
        default: return .later
        }
    }

    /// 云盘也走不了时的提示条：先讲迅雷，没装就给官网
    private func suggestRoute(_ item: Item) {
        let text: String
        let action: NoticeAction
        if ThunderBridge.installed {
            text = String(localized: "「\(item.title)」下不动了，交给迅雷接着下？")
            action = NoticeAction(title: L("交给迅雷"), forText: text) { [weak self] in self?.handToThunder(item) }
        } else if hasCloudRoute {
            text = String(localized: "「\(item.title)」下不动了，装上迅雷通常就能接着下")
            action = NoticeAction(title: L("去装迅雷"), forText: text) { ThunderBridge.openOfficialSite() }
        } else {
            text = String(localized: "「\(item.title)」下不动了，换条路（迅雷或云盘）才能接着下")
            action = NoticeAction(title: L("换条路"), forText: text) { [weak self] in self?.offerRescue(item) }
        }
        noticeAction = action
        notice = text
    }

    private static let cloudTrafficAckKey = "cloudTrafficAcknowledged"

    /// 用户自己点「交给云盘离线」时也说明一次会消耗代理流量（11-06 用户定）。勾了「不再提示」就不再问
    private func confirmCloudTraffic(_ item: Item) -> Bool {
        if UserDefaults.standard.bool(forKey: Self.cloudTrafficAckKey) { return true }
        let alert = NSAlert()
        alert.messageText = L("用云盘离线会消耗代理流量")
        let size = item.total > 0 ? String(localized: "这条约 \(item.total.bytesText)，") : ""
        alert.informativeText = String(localized: "PikPak 先把资源下到云端，再取回本机。取回这段走系统代理，\(size)流量会算在你的代理流量里。\n\n免费账号每天约 \(PikPak.freeDailyOfflines) 次离线。装了迅雷的话，走迅雷不花代理流量。")
        let check = NSButton(checkboxWithTitle: L("以后不再提示"), target: nil, action: nil)
        check.state = .off
        check.sizeToFit()
        alert.accessoryView = check
        alert.addButton(withTitle: L("继续用云盘"))
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        let ok = alert.runModal() == .alertFirstButtonReturn
        if ok, check.state == .on { UserDefaults.standard.set(true, forKey: Self.cloudTrafficAckKey) }
        return ok
    }

    private func finishRescueAfterLogin() {
        guard let key = rescueWaitingKey, hasCloudRoute else { return }
        rescueWaitingKey = nil
        // 这条是从「换条路」里选了登录 PikPak，弹窗里已经写明会消耗代理流量，不再问第二遍
        if let item = items.first(where: { $0.linkKey == key && $0.isActive }) { sendToCloud(item, consented: true) }
    }

    /// 换路下完的累计次数，只存在本机。告诉用户它救回了多少，也是将来说这个卖点的真实依据
    static let rescuedKey = "rescuedCount"
    private func countRescue() -> String {
        let count = UserDefaults.standard.integer(forKey: Self.rescuedKey) + 1
        UserDefaults.standard.set(count, forKey: Self.rescuedKey)
        return String(localized: "这是换路救回的第 \(count) 条")
    }

    /// 自动转交试过的任务（按链接记）：云盘失败后任务恢复，再下不动就轮到迅雷，不会反复消耗云盘次数
    private var cloudTried = Set<String>()
    private var cloudUnreachableNoticed = false
    private var cloudStallNoticed = Set<String>()
    private var thunderTried = Set<String>()

    /// 云端离线超过 2 分钟仍停在 0%，视为无进度停滞（常见于冷门死种或假种）
    static func isCloudStalled(progress: Int, lastProgressAt: Date, now: Date = Date()) -> Bool {
        progress == 0 && now.timeIntervalSince(lastProgressAt) >= 120
    }

    /// 检测伪装成高清影视资源的 .exe 可疑假种（如 `Movie (2026) 1080p WEB-DL H 264.exe`）
    static func isSuspiciousFakeMovieExe(_ title: String) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasSuffix(".exe") else { return false }
        let tags = ["1080p", "2160p", "720p", "4k", "web-dl", "webrip", "bluray", "bdrip", "remux", "h264", "h 264", "x264", "x265", "hevc", "ddp5"]
        return tags.contains { lower.contains($0) }
    }

    /// PikPak 未登录或登录已过期时，直接强提示引导重新关联（或改用迅雷），避免拖到失败后仅闪过轻提示
    private func promptPikPakRelink(for item: Item?) {
        let alert = NSAlert()
        alert.messageText = PikPak.loggedInUser == nil ? L("还没有关联 PikPak") : L("PikPak 登录已失效，请重新关联")
        alert.informativeText = L("重新关联 PikPak 后即可继续使用云盘中转；如果本机装了迅雷，也可以直接改用迅雷下载。")
        alert.addButton(withTitle: L("重新关联 PikPak"))
        let canThunder = item != nil && ThunderBridge.installed
        if canThunder { alert.addButton(withTitle: L("改用迅雷")) }
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let item { rescueWaitingKey = item.linkKey }
            NotificationCenter.default.post(name: PikPak.relinkRequested, object: nil)
        case .alertSecondButtonReturn where canThunder:
            if let item { handToThunder(item) }
        default: break
        }
    }
    /// 问过「要不要用云盘」的任务：用户选了「继续等」就不再打扰，直到重启
    private var cloudAsked = Set<String>()
    /// 等确认的任务与「正在弹」标记：同一时刻只弹一个框，多条一起问
    private var cloudConsentQueue: [Item] = []
    private var cloudConsentShowing = false
    private let launchedAt = Date()

    /// 下了一半以上不自动转：云端要整部重新取回，反而更慢。刚启动时任务还在重新连接，也先不转
    static func canAutoHand(progress: Double, sinceLaunch: TimeInterval) -> Bool {
        progress < 0.5 && sinceLaunch > 120
    }

    /// 下不动之后走哪条路。迅雷优先——它走本机直连，不花代理流量、也不占云盘的免费次数；
    /// 云盘要把文件经系统代理取回，这段流量算在用户头上，所以必须先问（11-06 用户定）
    enum RescueRoute: Equatable {
        case thunder    // 直接交给迅雷
        case askCloud   // 先问一句「要消耗代理流量，转吗」
        case suggest    // 云盘这条路走不了：提示装迅雷 / 换条路
        case skip       // 问过了，用户选了继续等，不再打扰
    }

    static func rescueRoute(thunderReady: Bool, cloudReady: Bool, cloudAsked: Bool) -> RescueRoute {
        if thunderReady { return .thunder }
        if cloudReady { return cloudAsked ? .skip : .askCloud }
        return .suggest
    }

    /// 从中转目录移回保存目录的已完成任务：内核记的还是旧路径，界面按这里的显示
    struct RelocatedFile: Codable, Equatable { var file: String; var folder: String? }
    private var relocated: [String: RelocatedFile] = DownloadStore.loadRelocated()
    private static let migratedOldHandoffKey = "handoffFolders.migrated.v1"
    private var migratedOldCloudFolders = UserDefaults.standard.bool(forKey: DownloadStore.migratedOldHandoffKey)
    private static var relocatedFile: URL { EngineConfig.supportDir.appendingPathComponent("relocated.json") }
    private static func loadRelocated() -> [String: RelocatedFile] {
        (try? Data(contentsOf: relocatedFile)).flatMap { try? JSONDecoder().decode([String: RelocatedFile].self, from: $0) } ?? [:]
    }
    private func saveRelocated() {
        if let d = try? JSONEncoder().encode(relocated) { try? PrivateFile.write(d, to: Self.relocatedFile) }
    }
    /// 退出时各 BT 任务已下的量；重启后低于它就是在校验
    private var checkFloor: [String: Int64] = (UserDefaults.standard.dictionary(forKey: "progressAtQuit") as? [String: Int64]) ?? [:]
    /// 每个任务上次进度变化的时间和字节数：判断「卡在最后一点」
    private var lastBytes: [String: (bytes: Int64, at: Date)] = [:]
    /// 卡在最后一点时自动重新校验的次数与时间
    private var lastPieceRetries: [String: Int] = [:]
    private var lastPieceRetryAt: [String: Date] = [:]
    /// 内核任务 id → 原始链接。从迅雷收回的任务是拿本地种子建的（内核那边 url 是 data:），
    /// 原始磁力得另外记着，右键的「交给云盘离线」「用迅雷下载」才有得用
    /// 收回时搬走的文件夹原来在哪（按 infohash）。迅雷的旧任务还认那个位置，再交给它时要搬回去（11-05 用户：获取种子文件失败）
    private var thunderFolders: [String: String] = {
        (try? Data(contentsOf: DownloadStore.thunderFoldersFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }()
    private static var thunderFoldersFile: URL { EngineConfig.supportDir.appendingPathComponent("thunder-folders.json") }
    private func saveThunderFolders() {
        if let d = try? JSONEncoder().encode(thunderFolders) { try? PrivateFile.write(d, to: Self.thunderFoldersFile) }
    }

    private var sourceLinks: [String: String] = DownloadStore.loadSourceLinks()
    private var mirrorTried: [String: Set<String>] = [:]
    private var mirrorSwitching: Set<String> = []
    private var mirrorExhausted: Set<String> = []
    private var mirrorOriginalHeaders: [String: [String: String]] = [:]
    private static var sourceLinkFile: URL { EngineConfig.supportDir.appendingPathComponent("source-links.json") }
    private static func loadSourceLinks() -> [String: String] {
        (try? Data(contentsOf: sourceLinkFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    private func saveSourceLinks() {
        if let d = try? JSONEncoder().encode(sourceLinks) { try? PrivateFile.write(d, to: Self.sourceLinkFile) }
    }
    private var seenClipboard = Set<String>()
    private var pollTask: Task<Void, Never>?
    private var videoRecordFile = VideoRecordFile(url: EngineConfig.supportDir.appendingPathComponent("videos.json"))

    nonisolated static let panHosts: [(String, String)] = [("baidupcs.com", "百度网盘"), ("baidu.com", "百度网盘"), ("quark.cn", "夸克网盘"),
        ("aliyundrive", "阿里云盘"), ("alipan", "阿里云盘"), ("123pan", "123 云盘"), ("123684", "123 云盘"), ("189.cn", "天翼云盘"),
        ("ctyunxs", "天翼云盘"), ("139.com", "移动云盘"), ("uc.cn", "UC 网盘"), ("xunlei.com", "迅雷云盘")]

    private var pausedForEject = Set<String>()

    /// 推出硬盘：内核暂停后仍开着那块盘上的文件，盘会推不出。用 DiskArbitration 在系统批准推出前先处理：
    /// 记下要续的任务 → 全部暂停 → 结束内核（文件随之关闭）→ 批准推出 → 2 秒后重启内核，不在这块盘上的任务接着下
    private var daSession: DASession?

    private func watchVolumes() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.volumesChanged() }
            }
        }
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
        daSession = session
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, ctx in
            guard let ctx, let desc = DADiskCopyDescription(disk) as? [CFString: Any],
                  let url = desc[kDADiskDescriptionVolumePathKey] as? URL else { return nil }
            let store = Unmanaged<DownloadStore>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { store.releaseVolume(url.path) }
            return nil   // 批准
        }, ctx)
        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    private func releaseVolume(_ vol: String) {
        // 直接看内核开着哪些文件：任务删了、完成了，内核也可能还开着
        // 刚启动、内核状态还没就绪时也要处理，只看内核实际开着的文件
        guard host.holdsFiles(on: vol) else { return }
        let running = engineItems.filter { $0.isActive && $0.status != .paused && !protectedEngineIDs.contains($0.id) }
        for i in running { if case .engine(let id) = i.source { pausedForEject.insert(id) } }
        host.suspend()
        host.kill()
        engineState = .starting
        notice = L("已为推出硬盘暂停下载，硬盘插回后接着下")
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await startEngine()
            volumesChanged()   // 不在被推出的盘上的任务马上续
        }
    }

    private func volumesChanged() {
        guard !pausedForEject.isEmpty, engineState == .running else { return }
        Task {
            guard let tasks = try? await host.client.tasks() else { return }
            for t in tasks where pausedForEject.contains(t.id) && !protectedEngineIDs.contains(t.id) && Self.volumeAvailable(t.meta.opts?.path) {
                do { try await host.client.resume(t.id); pausedForEject.remove(t.id) }
                catch { notice = L("磁盘已接入，部分任务未能继续。请在列表中重试。") }
            }
        }
    }

    /// 新内核不用 .part 文件（见 engine/ 补丁）：换内核前把没下完的 BT 文件改回正式名字，
    /// 新内核找得到已下的数据，校验一次就接着下，不用重下
    nonisolated static func promotePartFiles(_ tasks: [EngineTask]) {
        let fm = FileManager.default
        for t in tasks where t.protocol == "bt" && t.status != "done" {
            let dir = URL(fileURLWithPath: t.meta.opts?.path ?? "")
            let resName = t.meta.res?.name ?? ""
            for f in t.meta.res?.files ?? [] {
                let rel = [f.path ?? "", f.name].filter { !$0.isEmpty }.joined(separator: "/")
                for base in [dir.appendingPathComponent(resName).appendingPathComponent(rel), dir.appendingPathComponent(rel)] {
                    let part = URL(fileURLWithPath: base.path + ".part")
                    if fm.fileExists(atPath: part.path), !fm.fileExists(atPath: base.path) { try? fm.moveItem(at: part, to: base) }
                }
            }
        }
    }

    /// 路径所在的盘插着没有（本机路径总是在）
    nonisolated static func volumeAvailable(_ path: String?) -> Bool {
        guard let path else { return true }
        let c = URL(fileURLWithPath: path).pathComponents
        guard c.count > 2, c[1] == "Volumes" else { return true }
        return FileManager.default.fileExists(atPath: "/Volumes/" + c[2])
    }

    let updates = UpdateChecker()

    /// Only an accepted, persisted engine job can be resumed using its original ID and options.
    private var nonResumableTasks: Bool {
        if videoRunner.processingSubtitles || !manualSubtitleTasks.isEmpty || !localProcessingByPath.isEmpty ||
            !embeddedChineseExports.isEmpty || !pending.isEmpty || !waitingForEngine.isEmpty ||
            !readingFeishuDocuments.isEmpty || !weChatParsingShares.isEmpty || !weChatTasks.isEmpty ||
            !queuedVideos.isEmpty || !inFlightSubmissions.isEmpty ||
            videoJobs.contains(where: { $0.state == .running || $0.subtitleProcessing == true }) { return true }
        if !removingIDs.isEmpty || WhisperModelDownloader.shared.activeModelID != nil { return true }
        let protected = protectedEngineIDs
        return items.contains { item in
            switch item.status {
            case .failed, .paused, .done: return false
            case .running, .waiting, .resolving:
                if case .engine(let id) = item.source { return protected.contains(id) || item.isResolvingState }
                return true
            }
        }
    }

    init(startServices: Bool = true) {
        updates.hasBlockingWork = { [weak self] in self?.nonResumableTasks ?? true }
        guard startServices else { return }
        loadTaskRecords()
        loadVideos()
        archives.onChange = { [weak self] in self?.rebuild() }
        archives.onNotice = { [weak self] text in self?.notice = text }
        baiduDownloads.onChange = { [weak self] in self?.rebuild() }
        baiduDownloads.onNotice = { [weak self] text in self?.notice = text }
        rebuild()
        watchVolumes()
        Task { await boot() }
        NotificationCenter.default.addObserver(forName: PikPak.loginChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finishRescueAfterLogin() }
        }

        watcher = ClipboardWatcher(store: self)
        gateway = Gateway(store: self); gateway?.start()
        Task.detached { await YtDlp.ensureFresh() }
        Task.detached(priority: .utility) { _ = MediaRuntime.ffmpegPath }
        BrowserExtension.install()
        updates.startAutomaticChecks()
        checkExtensionReloadPrompt()
        NotificationCenter.default.addObserver(forName: BrowserExtension.statusChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkExtensionReloadPrompt() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.checkClipboard()
                self?.checkExtensionReloadPrompt()
                self?.showPendingSecondaryBrowserReload()
            }
        }
    }

    private func checkExtensionReloadPrompt() {
        guard notice == nil, let browser = BrowserExtension.needsReloadBrowser else { return }
        let prompt = BrowserExtension.reloadNotice(for: browser)
        noticeAction = NoticeAction(title: prompt.action, forText: prompt.text, run: { [weak self] in
            self?.notice = nil
            self?.noticeAction = nil
            // 提示出现后，用户可能在系统设置里换了默认浏览器。
            guard let currentDefault = BrowserExtension.needsReloadBrowser else { return }
            BrowserExtension.dismissReloadPrompt(for: currentDefault)
            BrowserExtension.openExtensionsPage(for: currentDefault)
        }, keepVisible: true, help: prompt.help)
        notice = prompt.text
    }

    private var pendingSecondaryBrowserReload: String?

    /// 只记录真正交来任务的备用浏览器。不抢前台；切回闪电时再显示。
    func suggestSecondaryBrowserReload(for browser: String) {
        guard BrowserExtension.secondaryReloadVersion(for: browser) != nil else { return }
        pendingSecondaryBrowserReload = browser
        showPendingSecondaryBrowserReload()
    }

    private func showPendingSecondaryBrowserReload() {
        guard NSApp.isActive, notice == nil, let browser = pendingSecondaryBrowserReload else { return }
        pendingSecondaryBrowserReload = nil
        guard let version = BrowserExtension.secondaryReloadVersion(for: browser) else { return }
        let message = String(format: L("%@ 的闪电扩展有更新。"), browser)
        noticeAction = NoticeAction(title: L("扩展设置"), forText: message, run: {
            SettingsNavigation.shared.open(.browser)
        }, help: BrowserExtension.reloadNotice(for: browser).help)
        showNotice(message, kind: .info)
        BrowserExtension.markSecondaryReloadNotice(for: browser, version: version)
    }

    // MARK: 启动与轮询

    func boot() async {
        await startEngine()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    var engineToken: String { host.stored.token }

    /// 偏好设置改了同时下载数等，重新写进内核
    func reapplyEngineSettings() {
        rebuild()
        guard engineState == .running else { return }
        Task { await host.client.applySettings(defaultDir: Folders.downloads.path) }
    }
    func forwardToEngine(method: String, path: String, body: Data?) async -> (Int, Data) {
        await host.client.forward(method: method, path: path, body: body)
    }

    /// 退出时暂停所有任务（内核不关），记下正在下的，下次打开接着下
    func shutdown() {
        let running = engineItems.filter { ($0.status == .running || $0.status == .waiting) && !protectedEngineIDs.contains($0.id) }.compactMap { i -> String? in
            if case .engine(let id) = i.source { return id }; return nil
        }
        let paused = Set(engineItems.filter { $0.status == .paused }.map(\.id))
        let pendingResume = Set(UserDefaults.standard.stringArray(forKey: "resumeOnLaunch") ?? [])
        UserDefaults.standard.set(Array(pendingResume.subtracting(paused).union(running).union(pausedForEject)), forKey: "resumeOnLaunch")
        var floor: [String: Int64] = [:]
        // 取较大的：还在校验时退出，内核报的是校验进度，比真实已下的少
        for i in engineItems where i.isActive { floor[i.id] = max(i.downloaded, checkFloor[i.id] ?? 0) }
        UserDefaults.standard.set(floor, forKey: "progressAtQuit")
        manualSubtitleTasks.values.forEach { $0.cancel() }
        videoRunner.cancelAll()
        baiduDownloads.shutdown()
        weChatTasks.values.forEach { $0.cancel() }
        weChatTasks.removeAll()
        host.suspend()
    }

    private func startEngine() async {
        engineState = .starting
        engineSettled = false
        await LocalProxy.check()
        // 先记续传、再暂停回读；任何一步未确认都不得停止旧内核或在下一次探活失败时偷换。
        var allowReplacement = true
        if host.bundledEngineIsNewer, await host.client.isAlive() {
            do {
                let prefs = UserDefaults.standard
                let recorded = Set(prefs.stringArray(forKey: "resumeOnLaunch") ?? [])
                let known = Set(engineItems.filter(\.isActive).map(\.id)).union(recorded)
                let tasks = try await EngineHandoff.prepare(known: known, protected: protectedEngineIDs,
                    snapshot: { try await self.host.client.handoffSnapshot() },
                    remember: { active in
                        let ids = recorded.union(active)
                        prefs.set(ids.sorted(), forKey: "resumeOnLaunch")
                        return prefs.synchronize() && Set(prefs.stringArray(forKey: "resumeOnLaunch") ?? []) == ids
                    },
                    pause: {
                        try await self.host.client.pauseAll()
                        try await Task.sleep(for: .seconds(1))
                    })
                host.kill()
                guard host.confirmedStopped else { throw EngineHandoff.Failure.notPaused }
                Self.promotePartFiles(tasks)
            } catch {
                allowReplacement = false
                notice = L("暂时无法确认原任务状态，已推迟更换下载内核。")
            }
        }
        switch await host.start(allowReplacement: allowReplacement) {
        case .running:
            engineState = .running
            await host.client.applySettings(defaultDir: Folders.downloads.path)
            // 存在没插着的硬盘上的不续，等插上（diskMounted 通知）再续
            let ids = UserDefaults.standard.stringArray(forKey: "resumeOnLaunch") ?? []
            if let tasks = try? await host.client.handoffSnapshot() {
                var retry = EngineHandoff.unconfirmed(Set(ids), in: tasks)
                for t in tasks where ids.contains(t.id) && !protectedEngineIDs.contains(t.id) {
                    if !Self.volumeAvailable(t.meta.opts?.path) { pausedForEject.insert(t.id); continue }
                    guard t.status == "pause" else { continue }
                    do { try await host.client.resume(t.id) }
                    catch { retry.insert(t.id) }
                }
                UserDefaults.standard.set(Array(retry), forKey: "resumeOnLaunch")
                if !retry.isEmpty { notice = L("部分下载未能继续，请在任务列表中点继续。") }
            } else if !ids.isEmpty { notice = L("暂时无法核对原任务，已保留续传记录。") }
            restorePending()
            for job in cloudJobs where job.taskID.isEmpty && job.pulling == nil {
                cloudFailed(job.id, L("云盘提交中断"))
            }
            if !cloudJobs.isEmpty { pollCloud() }
            engineSettled = true
        case .failed(let m):
            engineState = .failed(m)
            if !waitingForEngine.isEmpty {
                notice = L("下载内核启动失败，链接没有添加")
                waitingForEngine.removeAll()
            }
        }
    }

    private func poll() async {
        let beforePoll = admission.awaitingPoll
        var firstLoad = false
        if engineState == .running, let tasks = try? await host.client.tasks() {
            firstLoad = !engineSeeded
            engineItems = tasks.map { t in
                var it = Self.item(from: t)
                if let moved = relocated[t.id] {
                    it.file = URL(fileURLWithPath: moved.file)
                    it.location = URL(fileURLWithPath: moved.folder ?? moved.file)
                }
                // 从迅雷收回的任务是拿本地种子建的，内核那边没有原始链接；补回去，菜单才完整
                if let o = sourceLinks[t.id] {
                    if it.link.isEmpty { it.link = o }
                    it.fromThunder = true
                }
                return it
            }
            // 已经不在内核里的任务，别再留着链接
            let alive = Set(tasks.map(\.id))
            admission.observed(alive.union(beforePoll))
            for orphan in beforePoll.subtracting(alive) { endBatchMember(orphan, succeeded: false) }
            if relocated.contains(where: { !alive.contains($0.key) }) {
                relocated = relocated.filter { alive.contains($0.key) }; saveRelocated()
            }
            if sourceLinks.contains(where: { !alive.contains($0.key) }) {
                sourceLinks = sourceLinks.filter { alive.contains($0.key) }; saveSourceLinks()
            }
            mirrorTried = mirrorTried.filter { alive.contains($0.key) }
            mirrorExhausted = mirrorExhausted.filter { alive.contains($0) }
            mirrorOriginalHeaders = mirrorOriginalHeaders.filter { alive.contains($0.key) }
            checkMirrorFallback(tasks)
            for k in engineItems.indices {
                let id = engineItems[k].id
                if engineItems[k].checking || engineItems[k].verificationFailed { continue }
                guard let floor = checkFloor[id] else { continue }
                if engineItems[k].status == .running, engineItems[k].downloaded < floor - floor / 50 {
                    engineItems[k].checking = true; engineItems[k].speed = 0
                    engineItems[k].downloaded = floor  // 进度条停在退出前的位置，不往回跳
                } else if !engineItems[k].isActive || engineItems[k].downloaded > floor + 50 << 20 {
                    // 刚启动时内核先报退出前的值、过几秒才掉到 0 开始校验，所以要明显超过才算校验完
                    checkFloor[id] = nil
                }
            }
            // 离完成只差一点、进度却不动了：BT 的末块常常和没选中的小文件（说明 txt、海报图）共用一个分片，
            // 也可能这一块在网上的源很少。别一直写「正在连接」，照实说在补最后一点（11-01 用户反馈：卡住不动）
            for k in engineItems.indices {
                let id = engineItems[k].id
                let it = engineItems[k]
                guard it.status == .running, !it.checking, it.total > 0, it.downloaded > 0, it.downloaded < it.total,
                      Double(it.downloaded) / Double(it.total) > 0.995 else {
                    lastBytes[id] = nil
                    engineItems[k].waitingLastPiece = false
                    continue
                }
                if let prev = lastBytes[id], prev.bytes == it.downloaded {
                    engineItems[k].waitingLastPiece = Date().timeIntervalSince(prev.at) > 30
                    // 干等超过 1 分钟：让内核把那半块数据重新校验、清掉重下。
                    // 11-01 实测（4.24 GB 种子只剩最后一块）：卡住 60 秒后一次重新校验，几秒内就以 10–30 KB/s 继续下了。
                    // 每次最多自动试 3 次、两次间隔 90 秒，免得一直在校验
                    let tries = lastPieceRetries[id] ?? 0
                    if Date().timeIntervalSince(prev.at) > 60, it.speed == 0, tries < 3,
                       Date().timeIntervalSince(lastPieceRetryAt[id] ?? .distantPast) > 90 {
                        lastPieceRetries[id] = tries + 1
                        lastPieceRetryAt[id] = Date()
                        Task { try? await host.client.verifyExisting(id: id) }
                    }
                } else {
                    lastBytes[id] = (it.downloaded, Date())
                    engineItems[k].waitingLastPiece = false
                    if lastPieceRetries[id] != nil { lastPieceRetries[id] = nil }
                }
            }
        }
        for k in engineItems.indices {
            let id = engineItems[k].id
            if engineItems[k].checking { checkedAt[id] = Date(); verifiedSeen.insert(id); continue }
            if engineItems[k].verificationFinished, verifiedSeen.insert(id).inserted { checkedAt[id] = Date() }
            guard let at = checkedAt[id] else { continue }
            if Date().timeIntervalSince(at) < 10 { engineItems[k].speed = 0 } else { checkedAt[id] = nil }
        }
        // 指数平滑，约 5 次轮询的窗口；行内剩余时间和顶部「全部完成」用同一个值
        // 本地后处理阶段（合并/转写/翻译）不再有网络下载，立刻清零平滑速度，避免残留旧下载速度缓慢衰减。
        var next: [String: Double] = [:]
        for i in engineItems + videoJobs.map(Self.item(from:)) where i.status == .running {
            if i.videoStage?.isPostProcessing == true {
                next[i.id] = 0
            } else {
                next[i.id] = smoothSpeed[i.id].map { $0 * 0.8 + Double(i.speed) * 0.2 } ?? Double(i.speed)
            }
        }
        smoothSpeed = next
        if thunderJobs.contains(where: { !$0.done || ($0.completionVerified != true && $0.legacyCompletionPreserved != true && $0.folder.map { FileManager.default.fileExists(atPath: $0) } == true) }) {
            for k in thunderJobs.indices where !thunderJobs[k].done || (thunderJobs[k].completionVerified != true && thunderJobs[k].legacyCompletionPreserved != true && thunderJobs[k].folder.map { FileManager.default.fileExists(atPath: $0) } == true) { ThunderBridge.measure(&thunderJobs[k]) }
            ThunderBridge.save(thunderJobs)
        }
        moveFinishedThunderJobsHome()
        checkThunderTasksAlive()
        followThunderLaunchState()
        applyDownloadSchedule()
        baiduDownloads.refreshProgress()
        rebuild()
        if firstLoad { engineSeeded = true }
        if engineSeeded, !migratedOldCloudFolders {
            migratedOldCloudFolders = true
            await migrateOldHandoffFolders()
            UserDefaults.standard.set(true, forKey: Self.migratedOldHandoffKey)
        }
        if engineSettled, engineSeeded, !waitingForEngine.isEmpty {
            let waiting = waitingForEngine
            waitingForEngine.removeAll()
            waiting.forEach { $0() }
        }
        sleepGuard.update(downloading: items.contains { $0.status == .running })
        autoRetry()
        speedHistory.append(Double(totalSpeed)); speedHistory.removeFirst(speedHistory.count - 60)
    }

    /// 中转阶段任务行上显示的文字。只改显示，origin 保持真实类型（11-05 改 origin 导致取回后右键菜单消失）
    static func handoffLabel(_ item: Item, pulling: Bool) -> String? {
        guard item.isActive else { return nil }
        if pulling { return "PikPak 中转 · 取回本机" }
        guard item.fromThunder else { return nil }
        if item.checking { return "迅雷中转 · 取回素材" }
        guard item.downloaded > 0 else { return nil }   // 迅雷还没下到东西，别写「已取回」
        return item.status == .running ? "迅雷素材已取回 · 继续下载" : "迅雷素材已取回"
    }

    private var reclaimedEngineIDs = Set<String>()

    /// 上次查「迅雷里这条任务还在不在」的时间（每条 20 秒查一次，别每秒都读迅雷的账本）
    private var thunderCheckedAt: [String: Date] = [:]

    private func rebuild() {
        drainTransfers()
        let facebookTitles = VideoSmartNamer.facebookVerifiedTitles(videoJobs)
        let waiting = Set(admission.waiting)
        let videos = videoJobs.map { Self.item(from: $0, facebookTitles: facebookTitles) }
        let pulling = Set(cloudJobs.flatMap { $0.pulling ?? [] })
        let beingReclaimed = Set(pendingRecords.values.compactMap(\.replacingThunderID))
        var all = pending + engineItems.filter { e in
            !reclaimedEngineIDs.contains(e.id)
                && !cloudJobs.contains { $0.engineID == e.id || $0.thunderJob?.sourceEngineID == e.id }
                && !thunderJobs.contains { $0.sourceEngineID == e.id }
                && !(pulling.contains(e.id) && Self.isSubtitle(e))   // 字幕跟着片子走，一部片只显示一条
        }.map { e in
            var e = e
            e.originLabel = Self.handoffLabel(e, pulling: pulling.contains(e.id))
            return e
        }
            + videos + archives.items + baiduDownloads.items
            + thunderJobs.filter { !beingReclaimed.contains($0.id) }.map(Self.item(from:))
            + cloudJobs.filter { $0.pulling == nil }.map(Self.item(from:))
        all.sort { $0.createdAt > $1.createdAt }
        // 总暂停后用户又在迅雷里点了开始：文件还在写就不再显示暂停
        if let held = thunderHeldAt, Date().timeIntervalSince(held) > 15, thunderJobs.contains(where: { !$0.done && $0.speed > 0 }) { thunderHeldAt = nil }
        let thunderRunning = ThunderBridge.isRunning
        for k in all.indices {
            if waiting.contains(all[k].id) {
                all[k].status = heldSubmissions ? .paused : .waiting
                all[k].videoStage = nil
            }
            if case .video(let id) = all[k].source, all[k].status == .running {
                let availability = videoRunner.pauseAvailability(id)
                all[k].videoCanPause = availability != .unavailable
                if availability == .paused {
                    all[k].status = .paused
                    all[k].speed = 0
                    all[k].videoStage = nil
                    smoothSpeed[all[k].id] = 0
                }
            }
            if let path = all[k].file?.path, let proc = localProcessingByPath[path] {
                all[k].localProcessing = proc
            }
            if case .thunder = all[k].source, thunderHeldAt != nil, all[k].isActive { all[k].status = .paused; all[k].speed = 0 }
            if case .thunder = all[k].source, all[k].isActive, !thunderRunning, !Self.isFailedStatus(all[k].status) { all[k].thunderClosed = true; all[k].speed = 0 }
            switch all[k].source {
            case .thunder: all[k].avgSpeed = all[k].speed
            case .archive, .baidu: break // 使用各自传输层提供的实时速度
            default:
                if all[k].videoStage?.isPostProcessing == true {
                    all[k].avgSpeed = 0
                    smoothSpeed[all[k].id] = 0
                } else {
                    all[k].avgSpeed = Int64(smoothSpeed[all[k].id] ?? 0)
                }
            }
            // 国内热门资源常是迅雷用户之间传，BT 网络里几乎没人：慢了 3 分钟就建议交给迅雷
            let i = all[k]
            let isBT = i.origin == "磁力" || i.origin == "种子文件"
            // 只差最后一点的不算「冷门」：这时候交出去（迅雷 / 云盘）会把几 GB 重下一遍，得不偿失
            let nearlyDone = i.total > 0 && Double(i.downloaded) / Double(i.total) > 0.99
            let stuck = isBT && !i.checking && !nearlyDone && (i.isResolvingState || (i.status == .running && i.avgSpeed < 50 << 10))
            if stuck { slowSince[i.id] = slowSince[i.id] ?? Date() } else { slowSince[i.id] = nil }
            // 完全没速度 1 分钟就够了（磁力起速实测 5–18 秒）；还有一点速度的多给点时间，3 分钟
            let noSpeed = i.isResolvingState || i.avgSpeed < 1 << 10
            if stuck && noSpeed { noSpeedSince[i.id] = noSpeedSince[i.id] ?? Date() } else { noSpeedSince[i.id] = nil }
            all[k].slow = stuck && (Date().timeIntervalSince(slowSince[i.id] ?? Date()) > 180
                || Date().timeIntervalSince(noSpeedSince[i.id] ?? Date()) > 60)
            if all[k].slow, !all[k].link.isEmpty, Self.canAutoHand(progress: i.progress, sinceLaunch: Date().timeIntervalSince(launchedAt)) {
                let it = all[k]
                let route = Self.rescueRoute(
                    thunderReady: Prefs.autoThunder && ThunderBridge.installed && !thunderTried.contains(i.linkKey),
                    cloudReady: Prefs.autoCloud && hasCloudRoute && !PikPak.recentlyUnreachable && !cloudTried.contains(i.linkKey),
                    cloudAsked: cloudAsked.contains(i.linkKey))
                switch route {
                case .thunder:
                    // 迅雷走本机直连：不花代理流量，也不占云盘每天的免费次数，可以静默转
                    thunderTried.insert(i.linkKey)
                    Task { @MainActor in self.handToThunder(it, promptIfMissing: false) }
                case .askCloud:
                    // 云盘要把文件经系统代理取回，流量算在用户头上：先问，不自动转
                    Task { @MainActor in self.queueCloudConsent(it) }
                case .suggest:
                    guard !rescuePrompted.contains(i.linkKey) else { break }
                    rescuePrompted.insert(i.linkKey)
                    Task { @MainActor in self.suggestRoute(it) }
                case .skip:
                    break
                }
            }
            if !all[k].isActive, let f = all[k].location ?? all[k].file { all[k].fileGone = Self.isGone(f) }
        }
        // 从未完成变成完成；小文件一个轮询周期就下完，第一次出现就是完成的也算（启动时已有的老任务除外）
        let newlyFinished = all.filter { $0.status == .done && (lastStatus[$0.id].map { $0 != .done } ?? engineSeeded) }
        for i in newlyFinished { didFinish(i) }
        for item in all where batchChime.contains(item.id) {
            switch item.status {
            case .done:
                if case .video(let id) = item.source, let job = videoJobs.first(where: { $0.id == id }) {
                    if job.subtitleProcessing != true { endBatchMember(item.id, succeeded: true, translated: job.subtitleDidTranslate == true) }
                } else { endBatchMember(item.id, succeeded: true) }
            case .failed:
                if case .engine = item.source, (autoRetries[item.id]?.count ?? 0) < 3 { continue }
                endBatchMember(item.id, succeeded: false)
            default: break
            }
        }
        for i in all { lastStatus[i.id] = i.status }
        for i in all where i.category == .movie && (i.origin == "磁力" || i.origin == "种子文件" || i.origin == "迅雷") {
            thumbs.requestPoster(id: i.id, title: i.title)
        }
        for i in all where i.category == .movie || i.category == .other {
            if let f = i.file, FileSelection.videoExt.contains(f.pathExtension.lowercased()) {
                thumbs.requestFrame(id: i.id, video: f, progress: i.progress)
            }
        }
        for i in all where i.thumbRemote != nil { thumbs.requestRemote(id: i.id, url: i.thumbRemote) }
        // 视频网站：封面没有或取不到，就从下好的视频里截一帧
        for i in all where i.category == .video && !i.isActive && (i.thumbRemote == nil || thumbs.remoteFailed.contains(i.id)) {
            if let f = i.file, FileSelection.videoExt.contains(f.pathExtension.lowercased()) { thumbs.requestFrame(id: i.id, video: f, progress: 1) }
        }
        if all != items {
            recentFailures.update(previous: items, current: all)
            items = all
        } else {
            recentFailures.expire()
        }
        if let finished = newlyFinished.first,
           Self.shouldAutoSwitchToDone(currentSection: section, remainingActiveCount: all.filter(\.isActive).count) {
            selectedID = finished.id
            selectedIDs = [finished.id]
            scrollTarget = finished.id
            section = .done
        }
    }

    nonisolated static func shouldAutoSwitchToDone(currentSection: Pane, remainingActiveCount: Int) -> Bool {
        currentSection == .active && remainingActiveCount == 0
    }

    /// 内核任务失败（断网、服务器临时出错）自动重试，间隔 30 秒、最多 3 次；还不行就留给用户手动重试
    private func autoRetry() {
        for i in engineItems {
            guard case .failed = i.status, case .engine(let id) = i.source else { continue }
            let r = autoRetries[i.id] ?? (0, .distantPast)
            guard r.count < 3, Date().timeIntervalSince(r.at) > 30 else { continue }
            autoRetries[i.id] = (r.count + 1, Date())
            Task { try? await host.client.resume(id) }
        }
    }

    /// 文件不在了才算；所在的移动硬盘没插上时不算，免得一拔硬盘满屏「已删除」
    private static func isGone(_ f: URL) -> Bool {
        let comps = f.pathComponents
        if comps.count > 2, comps[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + comps[2]) { return false }
        return !FileManager.default.fileExists(atPath: f.path)
    }

    // MARK: 视图用

    /// 顶部和菜单栏的总速度：用平滑后的值，瞬时值一秒一变看着闹心（10-29 用户反馈）
    var totalSpeed: Int64 { items.reduce(0) { sum, item in
        if case .thunder = item.source { return sum }
        return sum + (item.isActive ? item.avgSpeed : 0)
    } }
    var activeItems: [Item] { filtered(items.filter(\.isActive)) }
    var doneItems: [Item] { filtered(items.filter { !$0.isActive }) }
    func items(in c: Category) -> [Item] { filtered(items.filter { $0.category == c }) }
    func count(_ s: Pane) -> Int {
        switch s {
        case .active: items.filter(\.isActive).count
        case .done: items.filter { !$0.isActive }.count
        case .trash: removedRecords.count
        case .category(let c): items.filter { $0.category == c }.count
        }
    }
    private func filtered(_ list: [Item]) -> [Item] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? list : list.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    /// 剩余时间按最近 5 秒的平均速度估，不跟着瞬时速度乱跳
    var etaAll: Double {
        // 无法准确判断迅雷网络速度和完成时间，不能把它算成全部任务的预计时间。
        if items.contains(where: { item in
            guard item.isActive else { return false }
            if case .thunder = item.source { return true }
            if item.isLive { return true }
            return item.status != .running || item.checking || item.videoStage?.isPostProcessing == true
        }) { return .infinity }
        let left = items.filter(\.isActive).reduce(Int64(0)) { $0 + max(0, $1.total - $1.downloaded) }
        let avg = items.filter(\.isActive).reduce(Int64(0)) { $0 + $1.avgSpeed }
        return avg > 0 ? Double(left) / Double(avg) : .infinity
    }

    /// 当前页面里按显示顺序排列的任务（键盘上下移动用）
    var visibleItems: [Item] {
        switch section {
        case .active: activeItems
        case .done: doneItems
        case .trash: []
        case .category(let c): items(in: c).filter(\.isActive) + items(in: c).filter { !$0.isActive }
        }
    }

    /// 停止正在进行的直播录制并保存已录下的片段，进入「已完成」。
    func stopLiveRecording(_ item: Item) {
        guard case .video(let id) = item.source, item.isLive, item.status == .running else { return }
        videoRunner.stopAndSave(id)
        notice = L("正在停止录制并保存已录视频…")
    }

    /// 双击 / 回车：下载中的暂停或继续，失败的重试，下完的打开
    func primaryAction(_ item: Item) {
        if item.fileGone { return }
        if !item.isActive { open(item); return }
        if case .thunder = item.source { openThunder(); return }   // 迅雷里的任务到迅雷里管
        if case .failed = item.status { retry(item); return }
        togglePause(item)
    }

    @Published var keyboardScrollTarget: String?

    func focusFirstVisibleTaskIfNeeded() {
        let list = visibleItems
        if let selectedID, list.contains(where: { $0.id == selectedID }) { return }
        selectedID = list.first?.id
        keyboardScrollTarget = selectedID
    }

    /// 键盘：↑↓ 按显示顺序选择并定位，空格 / 回车暂停继续（下完的打开）。
    func handleKey(_ key: KeyEquivalent) -> Bool {
        let list = visibleItems
        guard !list.isEmpty else { return false }
        let i = list.firstIndex { $0.id == selectedID }
        switch key {
        case .upArrow, .downArrow:
            let next = MainTaskKey.adjacent(in: list.map(\.id), selected: selectedID, forward: key == .downArrow)
            if next != selectedID {
                selectedID = next
                keyboardScrollTarget = next
            }
        case .space, .return: if let i { primaryAction(list[i]) } else { return false }
        default: return false
        }
        return true
    }

    // MARK: 添加

    /// 粘贴、拖入、浏览器传来的都走这里；一段文字里有多个链接就逐个加
    func add(text: String) {
        let links = LinkKind.pastedLinks(from: text)
        guard !links.isEmpty else { notice = L("没有识别到可下载的链接"); return }
        request(links)
        section = .active
    }

    func add(link: String) { add(link: link, headers: [:], name: nil) }

    /// headers/name 来自浏览器（自带扩展、LinkSwift 经网关传来），网盘直链靠它们鉴权
    func add(link: String, headers: [String: String], name: String?, forceVideo: Bool = false, knownSize: Int64? = nil) {
        request([link], headers: headers, name: name, forceVideo: forceVideo, knownSize: knownSize)
    }

    /// 重复添加：不再静默忽略，切到列表、滚到那条任务并高亮，再给一条能停留的提示
    /// （10-29 自查重复投链接时毫无反应；11-01 用户反馈只弹一条小提示、人还留在新建下载界面）
    private func reveal(existing: Item, retryLink: String? = nil, headers: [String: String] = [:], name: String? = nil, forceVideo: Bool = false) {
        reveal(existingID: existing.id, retryLink: retryLink, headers: headers, name: name, forceVideo: forceVideo)
    }

    private func reveal(existingID id: String, retryLink: String? = nil, headers: [String: String] = [:], name: String? = nil, forceVideo: Bool = false) {
        guard let existing = items.first(where: { $0.id == id }) else { return }
        NewTaskPanels.shared.dismissAll()   // 确认框盖在窗口上，不收起就看不到列表
        showNewSheet = false
        focus(id)
        if existing.isActive {
            let text = String(localized: "「\(existing.title)」正在下载中")
            noticeAction = NoticeAction(title: L("定位任务"), forText: text, run: { [weak self] in self?.focus(id) })
            notice = text
        } else {
            let link = retryLink ?? (existing.link.isEmpty ? nil : existing.link)
            if let link {
                let text = String(localized: "「\(existing.title)」已下载过，需要重新下载吗？")
                let isVideo = forceVideo || LinkKind.of(link) == .videoSite
                noticeAction = NoticeAction(title: L("重新下载"), forText: text, run: { [weak self] in
                    guard let self else { return }
                    self.notice = nil
                    self.noticeAction = nil
                    if isVideo {
                        NewTaskPanels.shared.present(links: [link], headers: headers, name: name, store: self, forceVideo: forceVideo, forceNew: true)
                    } else {
                        self.start(link: link, headers: headers, name: name, forceVideo: forceVideo, forceNew: true)
                    }
                }, keepVisible: true)
                notice = text
            } else {
                let text = String(localized: "「\(existing.title)」已下载过")
                noticeAction = NoticeAction(title: L("定位任务"), forText: text, run: { [weak self] in self?.focus(id) })
                notice = text
            }
        }
    }

    /// 切到这条任务所在的页面、选中并滚过去（提示里的「定位任务」也走这里）
    func openCompletedFromNotification(itemID: String?, path: String?) {
        if let itemID, items.contains(where: { $0.id == itemID }) {
            focus(itemID)
            return
        }
        if let path, let match = doneItems.first(where: { $0.file?.path == path || $0.location?.path == path }) {
            focus(match.id)
            return
        }
        section = .done
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where !(w is NSPanel) && w.canBecomeMain { w.makeKeyAndOrderFront(nil) }
    }

    func focus(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        section = item.isActive ? .active : .done
        selectedID = id
        scrollTarget = id
        flashID = nil
        flashID = id
        // 从浏览器复制的链接常常是「App 在后台」或主窗口已关闭：确保把主窗口拉出来并提到最前
        presentMainWindow()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self?.flashID == id { self?.flashID = nil }
        }
    }

    /// 批量抓取时仅返回所查询链接中已有的项，不向扩展暴露完整历史。
    func existingLinks(in links: [String]) -> [String] {
        let keys = Set(items.map(\.linkKey))
        return links.filter { keys.contains(Self.linkKey($0)) }
    }

    /// 要交给内核的链接赶上内核启动中：先记下，等读到任务列表后再处理，查重才准。已接管返回 true
    private func deferUntilEngineReady(_ links: [String], forceVideo: Bool = false, then work: @escaping () -> Void) -> Bool {
        guard !forceVideo, links.contains(where: { LinkKind.of($0).map { $0 != .videoSite } ?? false }) else { return false }
        if case .failed = engineState {
            notice = L("下载内核启动失败，链接没有添加")
            return true
        }
        guard !engineSettled || !engineSeeded else { return false }
        waitingForEngine.append(work)
        notice = L("下载内核正在启动，就绪后自动添加链接")
        return true
    }

    /// shandian://add 带 confirm=0：不弹确认框，按默认规则直接下
    func startWithoutAsking(_ links: [String]) {
        let downloads = handleFeishuDocuments(in: handleCloudPanShares(in: handleBaiduShares(in: handleWeChatShares(in: links))))
        if deferUntilEngineReady(downloads, then: { [weak self] in self?.startWithoutAsking(downloads) }) { return }
        let batch = downloads.count > 1 ? UUID() : nil
        downloads.forEach { start(link: $0, showWindow: false, batch: batch) }
    }

    private func handleBaiduShares(in links: [String]) -> [String] {
        var shares: [URL] = []
        let downloads = links.filter { link in
            guard let share = LinkKind.baiduShareURL(link) else { return true }
            seenClipboard.insert(link)
            if !shares.contains(share) { shares.append(share) }
            return false
        }
        guard !shares.isEmpty else { return downloads }
        if let executable = BaiduDownloads.executable {
            BaiduSharePanels.shared.present(shares: shares, executable: executable, store: self)
            return downloads
        }
        let alert = NSAlert()
        alert.messageText = L("检测到百度网盘分享链接")
        alert.informativeText = L("用闪电下载需要先安装百度官方 bdpan 工具并授权百度账号。也可以在百度网盘分享页选择文件下载。")
        alert.addButton(withTitle: L("打开百度网盘分享页"))
        alert.addButton(withTitle: L("安装与授权说明"))
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(BaiduDownloads.setupURL)
        } else if response == .alertFirstButtonReturn {
            for share in shares { NSWorkspace.shared.open(share) }
        }
        return downloads
    }

    func startBaiduShare(_ share: URL, directory: URL, executable: URL, cleanCloudCopy: Bool,
                         knownTitle: String? = nil, knownTotalBytes: Int64? = nil,
                         selectedFSIDs: [String]? = nil) {
        baiduDownloads.start(share: share, directory: directory, executable: executable,
                             cleanCloudCopy: cleanCloudCopy, knownTitle: knownTitle,
                             knownTotalBytes: knownTotalBytes, selectedFSIDs: selectedFSIDs)
        presentActiveWindow()
    }

    /// 夸克网盘 / 阿里云盘分享链接：自动识别提取码；未登录时弹官方网页登录，缺密码/密码错时弹窗输入，解析出直链后直接送入下载队列。
    private func handleCloudPanShares(in links: [String]) -> [String] {
        var shares: [URL] = []
        let downloads = links.filter { link in
            guard let share = LinkKind.quarkShareURL(link) ?? LinkKind.alipanShareURL(link) else { return true }
            seenClipboard.insert(link)
            if !shares.contains(share) { shares.append(share) }
            return false
        }
        guard !shares.isEmpty else { return downloads }
        if deferUntilEngineReady(shares.map(\.absoluteString), then: { [weak self] in
            for share in shares { self?.startCloudPanShare(url: share, passcode: LinkKind.sharePasscode(in: share)) }
        }) {
            return downloads
        }
        for share in shares {
            startCloudPanShare(url: share, passcode: LinkKind.sharePasscode(in: share))
        }
        return downloads
    }

    func startCloudPanShare(url: URL, passcode: String?) {
        guard let provider = CloudPanProvider.detect(url: url) else { return }
        if !CloudPanManager.shared.isLoggedIn(provider) {
            notice = String(format: L("请先登录%@，登录完成后会自动开始下载"), provider.displayName)
            CloudPanLoginWindow.present(provider: provider) { [weak self] ok in
                guard ok else { return }
                self?.startCloudPanShare(url: url, passcode: passcode)
            }
            return
        }
        presentActiveWindow()
        notice = String(format: L("正在读取%@文件列表…"), provider.displayName)
        Task { [weak self] in
            guard let self else { return }
            do {
                let preview = try await CloudPanManager.shared.previewShare(url: url, passcode: passcode)
                self.notice = nil
                CloudPanTaskPanels.shared.present(preview: preview, store: self)
            } catch let err as CloudPanError {
                switch err {
                case .passcodeRequired(let p), .wrongPasscode(let p):
                    let isWrong: Bool
                    if case .wrongPasscode = err { isWrong = true } else { isWrong = false }
                    self.promptCloudPanPasscode(url: url, provider: p, isWrong: isWrong)
                case .sessionExpired(let p):
                    CloudPanManager.shared.logout(p)
                    self.notice = String(format: L("%@登录已过期，请重新登录"), p.displayName)
                    CloudPanLoginWindow.present(provider: p) { [weak self] ok in
                        guard ok else { return }
                        self?.startCloudPanShare(url: url, passcode: passcode)
                    }
                case .notLoggedIn(let p):
                    CloudPanLoginWindow.present(provider: p) { [weak self] ok in
                        guard ok else { return }
                        self?.startCloudPanShare(url: url, passcode: passcode)
                    }
                default:
                    self.notice = err.localizedDescription
                }
            } catch {
                self.notice = String(format: L("%@解析失败：%@"), provider.displayName, error.localizedDescription)
            }
        }
    }

    private func promptCloudPanPasscode(url: URL, provider: CloudPanProvider, isWrong: Bool) {
        let alert = NSAlert()
        alert.messageText = isWrong
            ? String(format: L("%@提取码不正确"), provider.displayName)
            : String(format: L("请输入%@提取码"), provider.displayName)
        alert.informativeText = isWrong
            ? L("请核对后重新输入 4 位提取码，确认后会直接开始下载。")
            : L("这个分享链接设置了访问密码，输入提取码后闪电会自动解析下载。")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = L("输入提取码")
        alert.accessoryView = field
        alert.addButton(withTitle: L("开始下载"))
        alert.addButton(withTitle: L("打开网页查看"))
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        let res = alert.runModal()
        if res == .alertFirstButtonReturn {
            let code = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }
            let updated = LinkKind.withSharePasscode(url, passcode: code)
            startCloudPanShare(url: updated, passcode: code)
        } else if res == .alertSecondButtonReturn {
            NSWorkspace.shared.open(url)
        }
    }

    func startZipBundle(archiveName: String, entries: [ArchiveDownloads.Entry]) {
        archives.start(name: archiveName, directory: Prefs.lastDir(.http) ?? Folders.directory(for: .http),
                       entries: entries)
        presentActiveWindow()
    }

    private func handleFeishuDocuments(in links: [String]) -> [String] {
        links.filter { link in
            guard let document = FeishuMedia.documentURL(link) else { return true }
            seenClipboard.insert(link)
            guard !readingFeishuDocuments.contains(document) else { return false }
            let executable = FeishuMedia.executable
            let alert = NSAlert()
            alert.messageText = L("下载飞书文档音视频")
            alert.informativeText = executable == nil
                ? L("请先安装飞书官方 lark-cli 并授权能访问此文档的飞书账号。")
                : L("闪电通过已授权的飞书账号读取这篇文档，将有下载权限的原始音视频附件保存到同一个文件夹。")
            alert.addButton(withTitle: executable == nil ? L("安装与授权说明") : L("下载到文件夹"))
            alert.addButton(withTitle: L("打开飞书文档"))
            alert.addButton(withTitle: L("取消"))
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let executable { downloadFeishuMedia(document, executable: executable) }
                else { NSWorkspace.shared.open(FeishuMedia.setupURL) }
            case .alertSecondButtonReturn: NSWorkspace.shared.open(document)
            default: break
            }
            return false
        }
    }

    @discardableResult
    func downloadFeishuMedia(_ document: URL, executable: URL, selectedIDs: Set<String>? = nil) -> Bool {
        guard readingFeishuDocuments.insert(document).inserted else { return false }
        notice = L("正在读取飞书文档音视频…")
        presentActiveWindow()
        Task {
            defer { readingFeishuDocuments.remove(document) }
            do {
                let bundle = try await Task.detached(priority: .userInitiated) {
                    try FeishuMedia.prepare(document, executable: executable, selectedIDs: selectedIDs)
                }.value
                startZipBundle(archiveName: bundle.name, entries: bundle.entries)
            } catch {
                notice = (error as? FeishuMedia.Failure)?.localizedDescription ?? FeishuMedia.Failure.cli.localizedDescription
            }
        }
        return true
    }

    /// 把主窗口拉到最前；如果主窗口已被关闭（隐藏在菜单栏后台），重新打开它
    func presentMainWindow() {
        DockIconVisibility.prepareForWindowPresentation()
        if let win = NSApp.windows.first(where: {
            ($0.identifier?.rawValue == "main" || ($0.level == .normal && !($0 is NSPanel) && $0.frame.width >= 900))
                && ($0.isVisible || $0.isMiniaturized)
        }) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            openMainWindow?()
        }
    }

    /// 触发下载后把主窗口切到「下载中」并弹到最前，让用户立刻看到正在下载的画面
    func presentActiveWindow() {
        section = .active
        presentMainWindow()
    }

    /// 所有入口都走这里：去掉已在列表里的，再弹新建任务确认框（关掉询问时直接下载）
    /// 迅雷云盘分享页暂不支持闪电直接下载：用户手动粘贴时友好提示，不作为普通直链下 HTML，也不强制拉起迅雷。
    private func handleXunleiShares(in links: [String]) -> [String] {
        var found = false
        let rest = links.filter { link in
            guard LinkKind.xunleiShareURL(link) != nil else { return true }
            seenClipboard.insert(link)
            found = true
            return false
        }
        if found {
            notice = L("迅雷云盘暂不支持闪电直接下载，请先在网页点「保存到云盘」后用迅雷下载")
        }
        return rest
    }

    func request(_ links: [String], headers: [String: String] = [:], name: String? = nil, forceVideo: Bool = false, knownSize: Int64? = nil, restoreID: String? = nil) {
        if links.count == 1, let link = links.first, LinkKind.isFacebookFeed(link) {
            notice = L("请打开这条 Facebook 视频的详情页，或复制该视频的分享链接")
            return
        }
        let downloads = links.filter { LinkKind.douyinBrowserURL($0) == nil }
        let douyinLinks = links.filter { LinkKind.douyinBrowserURL($0) != nil }
        if !douyinLinks.isEmpty { showDouyinBrowserNotice(douyinLinks) }
        let otherLinks = handleFeishuDocuments(in: handleXunleiShares(in: handleCloudPanShares(in: handleBaiduShares(in: handleWeChatShares(in: downloads)))))
        guard !otherLinks.isEmpty else { return }
        if deferUntilEngineReady(otherLinks, forceVideo: forceVideo, then: { [weak self] in
            self?.request(otherLinks, headers: headers, name: name, forceVideo: forceVideo, knownSize: knownSize, restoreID: restoreID)
        }) { return }
        // 百度网盘单文件直链续传：若已有同名（且大小匹配）的未完成百度直链任务且已下部分分段，后台自动换链继续下，保留已下载分段
        if otherLinks.count == 1, let baiduLink = otherLinks.first,
           refreshExpiredBaiduDirectTaskIfMatched(link: baiduLink, headers: headers, name: name, knownSize: knownSize) {
            return
        }
        var fresh: [String] = []
        var dupes: [(id: String, link: String)] = []      // 已在列表里的任务（按出现顺序，用来定位或提供重新下载）
        for l in otherLinks where LinkKind.of(l) != nil {
            seenClipboard.insert(l)
            if let existing = items.first(where: { $0.linkKey == Self.linkKey(l) }) {
                // 之前失败的同一个链接再交过来：当作重试，不挡
                if case .failed = existing.status { retry(existing); continue }
                // 已完成但原文件已被删或移走：自动清掉旧失效记录，放行重新下载
                if !existing.isActive && existing.fileGone {
                    remove(existing, moveFiles: false)
                } else {
                    dupes.append((existing.id, l)); continue
                }
            }
            if !fresh.contains(l) { fresh.append(l) }
        }
        guard !fresh.isEmpty else {
            // 全是老链接：直接跳到第一条，并给出重新下载入口
            if let first = dupes.first {
                reveal(existingID: first.id, retryLink: first.link, headers: headers, name: name, forceVideo: forceVideo)
            }
            return
        }
        // 有新有旧：新链接照常走确认框，旧的只在提示里说一句，别把人从这里拉走
        if !dupes.isEmpty {
            notice = String(localized: "\(dupes.count) 个链接已在列表里，已跳过")
        }
        if NewTaskPanels.ask {
            NewTaskPanels.shared.present(links: fresh, headers: headers, name: name, store: self, forceVideo: forceVideo, knownSize: fresh.count == 1 ? knownSize : nil, restoreID: restoreID)
        } else {
            let batch = fresh.count > 1 ? UUID() : nil
            fresh.forEach { start(link: $0, headers: headers, name: fresh.count == 1 ? name : nil, forceVideo: forceVideo, restoreID: restoreID, batch: batch) }
        }
    }

    private static func isBaiduDirectLink(_ raw: String) -> Bool {
        guard let host = URL(string: raw)?.host?.lowercased() else { return false }
        return host.hasSuffix(".baidupcs.com") || host == "baidupcs.com" || host.hasSuffix(".pcs.baidu.com") || host == "pcs.baidu.com"
    }

    /// 百度网盘单文件直链过期后，用户重新点下载时自动匹配原未完成任务，后台 patchRequest 换新直链并继续续传（保留已下分段）。
    private func refreshExpiredBaiduDirectTaskIfMatched(link: String, headers: [String: String], name: String?, knownSize: Int64?) -> Bool {
        guard Self.isBaiduDirectLink(link) else { return false }
        let targetName = (name?.isEmpty == false ? name! : Self.displayName(link)).lowercased()
        guard !targetName.isEmpty else { return false }
        guard let matched = items.first(where: { item in
            guard case .engine = item.source, item.isActive, item.downloaded > 0,
                  Self.isBaiduDirectLink(item.link) else { return false }
            let sameName = item.rawTitle.lowercased() == targetName || item.title.lowercased() == targetName
            guard sameName else { return false }
            if let knownSize, knownSize > 0, item.total > 0, item.total != knownSize { return false }
            return true
        }), case .engine(let taskID) = matched.source else { return false }
        presentActiveWindow()
        focus(matched.id)
        notice = String(localized: "已为「\(matched.title)」后台换链并继续断点续传")
        Task {
            do {
                try await host.client.patchRequest(id: taskID, url: link, headers: headers)
                try await host.client.resume(taskID)
                await poll()
            } catch {
                notice = L("百度网盘后台换链失败，请重试下载")
            }
        }
        return true
    }

    /// 确认框里预读文件名、大小、种子文件列表；网页上的种子先取回
    func resolveForPanel(_ link: String, headers: [String: String]) async -> ResolvedResource? {
        guard LinkKind.baiduShareURL(link) == nil, LinkKind.quarkShareURL(link) == nil, LinkKind.alipanShareURL(link) == nil,
              let kind = LinkKind.of(link) else { return nil }
        var url = link
        if kind == .torrentFile {
            if link.lowercased().hasPrefix("http") {
                guard let data = await Self.fetchTorrent(link) else { return nil }
                url = "data:application/x-bittorrent;base64," + data.base64EncodedString()
            } else { url = Self.torrentDataURL(link) ?? link }
        }
        return try? await host.client.resolve(url: url, headers: kind == .torrentFile ? [:] : headers)
    }

    /// 真正开始下载。dir / selectFiles 来自确认框；不给就按默认规则（按类型存、种子只选正片）。
    /// carry 用于从迅雷收回：任务解析、校验期间先把迅雷已经下好的量显示出来，别让用户以为从头再来；
    /// title 同样用于收回——本地种子文件名是 `.magent_<hash>.torrent`，不能拿它当标题；
    /// originLink 也用于收回：建任务用本地种子，但原始磁力要留着给右键菜单用
    func start(link: String, headers: [String: String] = [:], name: String? = nil, dir chosen: URL? = nil, forceVideo: Bool = false, selectFiles chosenFiles: [Int]? = nil, carry: (downloaded: Int64, total: Int64)? = nil, title givenTitle: String? = nil, originLink: String? = nil, verifyExisting: Bool = false, replacingThunderID: String? = nil, showWindow: Bool = true, videoOptions: VideoOptions? = nil, subtitleConfig: SubtitlePolishConfig = .current, forceNew: Bool = false, mcpVideoID: UUID? = nil, restoreID: String? = nil, batch: UUID? = nil) {
        if LinkKind.douyinBrowserURL(link) != nil { showDouyinBrowserNotice([link]); return }
        if LinkKind.isWeChatChannelShare(link) { requestWeChatDownload(link); return }
        if LinkKind.isFacebookFeed(link) {
            notice = L("请打开这条 Facebook 视频的详情页，或复制该视频的分享链接")
            return
        }
        if let share = LinkKind.quarkShareURL(link) ?? LinkKind.alipanShareURL(link) {
            startCloudPanShare(url: share, passcode: LinkKind.sharePasscode(in: share)); return
        }
        if LinkKind.isBilibiliLiveHomePage(link) {
            notice = L("这是 B 站直播首页，请先点进具体直播间再下载")
            return
        }
        guard LinkKind.baiduShareURL(link) == nil, LinkKind.xunleiShareURL(link) == nil, FeishuMedia.documentURL(link) == nil,
              let detectedKind = LinkKind.of(link) else { return }
        let kind: LinkKind = forceVideo ? .videoSite : detectedKind
        let key = Self.linkKey(link)
        if !forceNew, let existing = items.first(where: { $0.linkKey == key && $0.id != replacingThunderID }) {
            if !existing.isActive && existing.fileGone {
                remove(existing, moveFiles: false)
            } else {
                reveal(existing: existing, retryLink: link, headers: headers, name: name, forceVideo: forceVideo)
                if showWindow { presentActiveWindow() }
                return
            }
        }
        let dir = chosen ?? Prefs.lastDir(kind) ?? Folders.directory(for: kind)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if kind == .videoSite {
            guard permitsTrackedVideoDownload() else { return }
            let isLive = LinkKind.isLiveStreamURL(link)
            if isLive {
                let alert = NSAlert()
                alert.messageText = L("检测到正在进行的直播")
                alert.informativeText = L("直播没有固定大小和结束时间，普通下载无法自动完成。\n\n你可以等直播结束后再下载回放，或者作为「录制直播」持续保存，需要时手动停止。")
                alert.addButton(withTitle: L("暂不下载"))
                alert.addButton(withTitle: L("继续录制直播"))
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            let site = VideoSiteRunner.siteName(link)
            let xHint = site == "X" ? name.flatMap { raw -> String? in
                guard !VideoSmartNamer.isPlaceholderXTitle(raw, url: link, displayName: Self.displayName(link)) else { return nil }
                let s = VideoSmartNamer.sanitizeFilename(raw)
                return s.isEmpty ? nil : s
            } : nil
            let xPreviewTitle = xHint.flatMap {
                let parsed = VideoSmartNamer.splitQuotedHint($0)
                let normalized = parsed.author.map { "\($0) - \(parsed.body)" } ?? parsed.body
                return VideoSmartNamer.cleanFileStem(rawTitle: normalized, url: link) ?? $0
            }
            let title = site == "Facebook" && LinkKind.facebookVideoID(link) != nil
                ? VideoSmartNamer.facebookTitle(raw: name ?? "", url: link) : (xPreviewTitle ?? link)
            var job = VideoJob(url: link, title: title, site: site, options: videoOptions ?? VideoOptions.current, outputDirectory: dir.path)
            if let xHint { job.suggestedTitle = xHint }
            if isLive { job.isLive = true }
            if let mcpVideoID { job.id = mcpVideoID }
            videoJobs.append(job)
            guard saveVideos() else { videoJobs.removeAll { $0.id == job.id }; return }
            acceptRestored(restoreID)
            batchChime.register(job.id.uuidString, group: batch)
            enqueueVideo(job, into: dir, headers: headers, config: subtitleConfig)
            rebuild()
            selectedID = job.id.uuidString
            notice = isLive
                ? String(localized: "已开始录制：\(L(VideoSiteRunner.siteName(link))) 直播")
                : String(localized: "已添加：\(L(VideoSiteRunner.siteName(link))) 视频")
            if showWindow { presentActiveWindow() }

            return
        }

        let localTorrent = kind == .torrentFile && !link.lowercased().hasPrefix("http")
        let url = localTorrent ? Self.torrentDataURL(link) ?? link : link
        if kind == .magnet || kind == .torrentFile {
            // 先解析文件列表，只勾主视频和字幕；磁力要先从网络拿到种子信息
            let shown = givenTitle ?? Self.displayName(link)
            let pendingCategory: Category = MediaLibraryCategory.screenWork(shown) ? .movie : .other
            var placeholder = Item(id: "pending-" + UUID().uuidString, source: .pending, title: pendingCategory == .movie ? PrettyTitle.clean(shown) : shown, rawTitle: shown,
                                   origin: kind == .magnet ? "磁力" : "种子文件", category: pendingCategory, status: .resolving(Date()),
                                   downloaded: carry?.downloaded ?? 0, total: max(carry?.total ?? 0, carry?.downloaded ?? 0),
                                   speed: 0, file: nil, createdAt: Date(), thumbRemote: nil, linkKey: key)
            placeholder.link = originLink ?? (localTorrent ? "" : link)
            pending.append(placeholder); rebuild()
            pendingRecords[placeholder.id] = PendingRecord(link: link, headers: headers, name: name, dir: dir.path, selectFiles: chosenFiles, originLink: originLink,
                                                          carryDownloaded: carry?.downloaded, carryTotal: carry?.total, title: givenTitle,
                                                          verifyExisting: verifyExisting, replacingThunderID: replacingThunderID)
            guard savePending() else {
                pending.removeAll { $0.id == placeholder.id }
                pendingRecords[placeholder.id] = nil
                rebuild()
                return
            }
            selectedID = placeholder.id
            notice = String(localized: "已添加：\(placeholder.title)")
            if showWindow { presentActiveWindow() }
            let ticket = placeholder.id
            batchChime.register(ticket, group: batch)
            admission.enqueue(ticket)
            nativeStarts[ticket] = { [weak self] in
                guard let self else { return }
                var url = url
                if kind == .torrentFile, !localTorrent {
                    guard let data = await Self.fetchTorrent(link) else {
                        notice = L("无法获取种子文件")
                        dropPending(placeholder.id); rebuild(); return
                    }
                    url = "data:application/x-bittorrent;base64," + data.base64EncodedString()
                }
                let select: [Int]?
                if let chosenFiles { select = chosenFiles } else {
                    let resolved = try? await host.client.resolve(url: url)
                    select = resolved.flatMap { FileSelection.pick($0.files) }
                }
                guard pending.contains(where: { $0.id == placeholder.id }) else { return }  // 解析期间被移除了
                do {
                    guard let id = try await submitNative(ticket, restoreID: restoreID, create: {
                        try await self.host.client.create(url: url, directory: dir.path, selectFiles: select, verifyExisting: verifyExisting)
                    }) else { return }
                    remember(id, originLink: originLink, carry: carry)
                    if let replacingThunderID, let previous = thunderJobs.first(where: { $0.id == replacingThunderID }) {
                        // 新任务读到之前先藏着，整个收回过程列表里始终只有一行，不闪（11-05 用户：多出两行又消失）
                        reclaimedEngineIDs.insert(id)
                        if let old = previous.sourceEngineID {
                            try? await host.client.delete(old, withFiles: false)
                            engineItems.removeAll { $0.id == old }
                        }
                        thunderJobs.removeAll { $0.id == replacingThunderID }; ThunderBridge.save(thunderJobs)
                        notice = L("正在取回迅雷素材，取完后自动继续下载")
                        await poll()
                        reclaimedEngineIDs.remove(id)
                    }
                    if selectedID == placeholder.id { selectedID = id }
                } catch {
                    notice = replacingThunderID == nil ? String(localized: "添加失败：\(error.localizedDescription)") : String(localized: "收回失败，迅雷任务仍保留：\(error.localizedDescription)")
                }
                dropPending(placeholder.id)
                await poll()
            }
            rebuild()
        } else {
            let shownName = name ?? Self.displayName(link)
            let ticket = "submission-" + UUID().uuidString
            let origin = URL(string: link)?.host ?? "下载"
            var row = Item(id: ticket, source: .pending, title: shownName, rawTitle: shownName,
                           origin: origin, category: .other, status: .waiting,
                           downloaded: 0, total: 0, speed: 0, file: nil, createdAt: Date(), thumbRemote: nil, linkKey: key)
            row.link = link
            pending.append(row)
            batchChime.register(ticket, group: batch)
            admission.enqueue(ticket)
            if showWindow { presentActiveWindow() }
            nativeStarts[ticket] = { [weak self] in
                guard let self else { return }
                do {
                    var targetURL = url
                    var targetHeaders = headers
                    if GitHubMirror.isSupported(url),
                       let picked = await GitHubMirror.pick(original: url, headers: headers) {
                        targetURL = picked
                        if GitHubMirror.split(picked) != nil {
                            targetHeaders = GitHubMirror.mirrorHeaders(headers)
                        }
                    }
                    guard pending.contains(where: { $0.id == ticket }) else { return }
                    guard let id = try await submitNative(ticket, restoreID: restoreID, create: {
                        try await self.host.client.create(url: targetURL, directory: dir.path, headers: targetHeaders, name: name)
                    }) else { return }
                    dropPending(ticket)
                    if GitHubMirror.isSupported(url) {
                        mirrorTried[id, default: []].insert(targetURL)
                        if !headers.isEmpty { mirrorOriginalHeaders[id] = headers }
                    }
                    selectedID = id
                    notice = String(localized: "已添加：\(shownName)")
                } catch { notice = String(localized: "添加失败：\(error.localizedDescription)") }
                await poll()
            }
            rebuild()
        }
    }

    /// 建好内核任务后记两件事：原始链接（右键的「交给云盘离线」「用迅雷下载」靠它，从迅雷收回的任务
    /// 内核那边只有本地种子的 data: 地址）、收回时的起始进度（校验期间进度不跳回 0）
    private func remember(_ id: String, originLink: String?, carry: (downloaded: Int64, total: Int64)?) {
        if let originLink, !originLink.isEmpty { sourceLinks[id] = originLink; saveSourceLinks() }
    }

    func submitNewSheet() {
        let text = newLinksText
        newLinksText = ""; showNewSheet = false
        add(text: text)
    }

    // MARK: 操作

    func togglePause(_ item: Item) {
        if case .video(let id) = item.source {
            let availability = videoRunner.pauseAvailability(id)
            if availability == .unavailable || !videoRunner.setPaused(id, paused: availability != .paused) {
                showNotice(L("这条视频当前阶段不能暂停。"), kind: .warning)
            }
            rebuild()
            return
        }
        if case .archive(let id) = item.source {
            if item.status == .paused || Self.isFailedStatus(item.status) { archives.resume(id) }
            else { archives.pause(id) }
            return
        }
        guard case .engine(let id) = item.source else { return }
        Task {
            if item.status == .paused || { if case .failed = item.status { return true }; return false }() {
                try? await host.client.resume(id)
            } else { try? await host.client.pause(id) }
            await poll()
        }
    }

    var allPaused: Bool {
        let hasPaused = items.contains { $0.status == .paused }
        return !items.contains {
            if case .baidu = $0.source { return false }
            if case .video = $0.source, $0.status == .running, !$0.canPause, hasPaused { return false }
            return $0.status == .running || $0.status == .waiting
        }
    }

    /// 交给迅雷的任务：迅雷没开就提示一次，打开后任务如果停着就自动继续（11-05 用户定）。
    /// 只看「没开 → 开了」这一下，用户之后在迅雷里手动暂停的不会被拉起来
    private var thunderWasRunning: Bool?
    private func followThunderLaunchState() {
        let active = thunderJobs.filter { !$0.done }
        let running = ThunderBridge.isRunning
        defer { thunderWasRunning = running }
        guard !active.isEmpty, thunderWasRunning != running else { return }
        if !running {
            let text = String(localized: "迅雷没有打开，交给它的 \(active.count) 条任务不会继续下载")
            noticeAction = NoticeAction(title: "打开迅雷", forText: text, run: { [weak self] in self?.openThunder() })
            notice = text
        } else if thunderWasRunning == false, thunderHeldAt == nil {
            Task {
                if await ThunderBridge.resumeJobsAfterLaunch(active) { notice = L("迅雷已打开，任务自动继续下载") }
            }
        }
    }

    /// 总暂停连迅雷一起停，界面上这些任务显示已暂停；只有这样停的，总继续才去开迅雷（11-05 用户：点了迅雷没反应也没提示）
    private var thunderHeldAt: Date?
    private var hasActiveThunderJob: Bool { thunderJobs.contains { !$0.done } }

    func toggleAll() {
        Task {
            if allPaused {
                heldSubmissions = false
                rebuild()
                for item in items where item.status == .paused {
                    if case .archive(let id) = item.source { archives.resume(id) }
                    if case .video(let id) = item.source { videoRunner.setPaused(id, paused: false) }
                }
                rebuild()
                for item in engineItems where item.status == .paused && !protectedEngineIDs.contains(item.id) {
                    if case .engine(let id) = item.source { try? await host.client.resume(id) }
                }
                if thunderHeldAt != nil {
                    thunderHeldAt = nil
                    notice = await ThunderBridge.setAllTasks(paused: false) ? L("已全部继续，迅雷里之前暂停的任务也会一起开始") : L("闪电的任务已继续；迅雷没能自动开始，请到迅雷点「全部开始」")
                }
            } else {
                heldSubmissions = !admission.waiting.isEmpty
                var skippedVideos = false
                for item in items where item.status == .running {
                    if case .archive(let id) = item.source { archives.pause(id) }
                    if case .video(let id) = item.source, !videoRunner.setPaused(id, paused: true) { skippedVideos = true }
                }
                rebuild()
                try? await host.client.pauseAll()
                if hasActiveThunderJob {
                    if await ThunderBridge.setAllTasks(paused: true) {
                        thunderHeldAt = Date()
                        notice = L("已全部暂停，包括迅雷里的任务")
                    } else {
                        let text = L("闪电的任务已暂停；迅雷没能自动暂停，请到迅雷暂停，或在系统设置里允许「辅助功能」")
                        noticeAction = NoticeAction(title: "打开迅雷", forText: text, run: { [weak self] in self?.openThunder() })
                        notice = text
                    }
                }
                if skippedVideos {
                    showNotice(L("部分视频正在解析、录制或处理，当前不能暂停。"), kind: .warning)
                }
            }
            await poll()
        }
    }

    /// 浏览器扩展问交过来的下载怎么样了：失败就移除（残缺文件进废纸篓），扩展会交回浏览器重新下载。
    /// 返回 failed / running / done / waiting / none（不在列表里，比如确认框里取消了）
    func handBackIfFailed(link: String) -> String {
        guard let item = items.first(where: { $0.linkKey == Self.linkKey(link) }) else { return "none" }
        switch item.status {
        case .failed:
            remove(item, moveFiles: true)
            notice = String(localized: "「\(item.title)」没下成，已交回浏览器下载")
            return "failed"
        case .done: return "done"
        case .running, .resolving: return item.downloaded > 0 ? "receiving" : "running"
        case .waiting, .paused: return "waiting"
        }
    }

    /// Only the task's own file/folder is considered; shared download roots are never recycled.
    static func removalTarget(for item: Item) -> URL? {
        if item.fileGone { return nil }
        if case .pending = item.source { return nil }
        if case .cloud = item.source { return nil }
        let fallback: URL?
        if case .thunder = item.source, item.location?.lastPathComponent == item.rawTitle {
            fallback = item.location
        } else { fallback = nil }
        guard let file = item.file ?? fallback else { return nil }
        let root = file.standardizedFileURL.resolvingSymlinksInPath()
        let protected = [Folders.videos, Folders.downloads, FileManager.default.homeDirectoryForCurrentUser]
        if protected.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == root.path })
            || root.pathComponents.count < 3 { return nil }
        if case .video = item.source { return videoTrashTarget(for: file) }
        if let location = item.location {
            let directory = location.standardizedFileURL.resolvingSymlinksInPath()
            let trusted = !protected.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath().path == directory.path })
                && directory.pathComponents.count >= 3
            // Confirm the specific project folder contains the known file. Never trust a generic
            // destination directory retained by an older task.
            let knownDirectory: Bool
            if case .engine = item.source { knownDirectory = true }
            else { knownDirectory = directory.lastPathComponent == item.rawTitle }
            if trusted && (directory.path == root.path || (root.path.hasPrefix(directory.path + "/") && knownDirectory)) {
                return location
            }
        }
        return file
    }

    /// Remove the task first, then only mark the file recycled after macOS confirms the exact move.
    private var removingIDs = Set<String>()
    func remove(_ item: Item, moveFiles: Bool) {
        if case .pending = item.source { dropPending(item.id); rebuild(); return }
        guard !removingIDs.contains(item.id) else { return }
        let target = Self.removalTarget(for: item)
        let originalIdentity = target.flatMap(FileIdentity.at)
        let linkSnapshot = videoJobs.first { $0.id.uuidString == item.id }?.url
        var recordItem = item
        if recordItem.link.isEmpty, let linkSnapshot { recordItem.link = linkSnapshot }
        // Persist the reversible record before deleting anything, and retract it if the source refuses.
        guard let key = recordRemoval(recordItem, path: target, identity: originalIdentity,
                                      moveResult: moveFiles ? .pending : .notRequested) else { return }
        removingIDs.insert(item.id)
        func rollbackRemoval() {
            removingIDs.remove(item.id)
            removedRecords.removeAll { $0.id == key }
            if saveRemoved() { notice = L("没有移除这条任务，文件未更改") }
        }
        func finishRemoval() {
            removingIDs.remove(item.id)
            endBatchMember(item.id, succeeded: false)
            if let file = item.file { manualSubtitleTasks[file.path]?.cancel() }
            if removedRecords.count > 500, removingIDs.isEmpty {
                removedRecords.removeLast(removedRecords.count - 500)
                saveRemoved()
            }
            guard moveFiles else { return }
            guard let target, let originalIdentity, originalIdentity == FileIdentity.at(target) else {
                updateMoveResult(.failed, for: key); return
            }
            NSWorkspace.shared.recycle([target]) { [weak self] moved, error in
                let confirmed = error == nil && moved.count == 1 && FileIdentity.at(target) != originalIdentity
                Task { @MainActor [weak self] in self?.updateMoveResult(confirmed ? .confirmed : .failed, for: key) }
            }
        }
        switch item.source {
        case .engine(let id):
            Task {
                do {
                    try await host.client.delete(id, withFiles: false)
                    finishRemoval()
                    await poll()
                } catch { rollbackRemoval() }
            }
        case .archive(let id):
            archives.remove(id); finishRemoval()
        case .baidu(let id):
            baiduDownloads.remove(id); finishRemoval()
        case .video(let id):
            let old = videoJobs
            let removedJob = old.first { $0.id == id }
            videoJobs.removeAll { $0.id == id }
            guard saveVideos() else { videoJobs = old; rollbackRemoval(); return }
            queuedVideos[id] = nil
            admission.cancel(id.uuidString)
            videoRunner.cancel(id)
            weChatTasks.removeValue(forKey: id)?.cancel()
            let tempRoot = removedJob?.outputDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Folders.videos
            VideoSiteRunner.cleanupTempDirectory(for: id, in: tempRoot)
            finishRemoval(); rebuild()
        case .pending:
            return
        case .thunder(let id):
            forgetThunder(id); finishRemoval()
        case .cloud(let id):
            // 不再等云端；原来暂停着的 BT 任务一并移除
            let old = cloudJobs
            let engineID = old.first(where: { $0.id == id })?.engineID
            cloudJobs.removeAll { $0.id == id }
            guard saveCloud() else { cloudJobs = old; rollbackRemoval(); return }
            if let e = engineID { Task { try? await host.client.delete(e, withFiles: false); await poll() } }
            finishRemoval(); rebuild()
        }
    }

    /// 打开迅雷本体。交给迅雷的任务记在迅雷里，它被卸载或挪走后要给个明确说明，不能静默失败
    func openThunder() {
        guard let app = ThunderBridge.appURL else {
            notice = L("没找到迅雷。这条任务可以用「收回」改由闪电全能下载接着下，不用重下")
            return
        }
        NSWorkspace.shared.open(app)
    }

    /// 用户主动要用迅雷、但本机没装：说明清楚它是什么、装不装都行，并给出官网
    func promptInstallThunder() {
        ThunderBridge.recheck()
        if ThunderBridge.installed { return }
        let alert = ThunderBridge.installAlert()
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            ThunderBridge.openOfficialSite()
            notice = L("已打开迅雷官网；装好后再点「用迅雷下载」")
        }
    }

    /// 菜单打开后任务仍可能完成、移除或转交。改交下载前必须核对最新状态，而不是沿用菜单里的快照。
    static func currentUnfinishedRouteItem(_ snapshot: Item, in items: [Item]) -> Item? {
        guard snapshot.isActive else { return nil }
        return items.first { $0.id == snapshot.id && $0.source == snapshot.source && $0.isActive }
    }

    /// 云盘离线：BT 任务先暂停（云盘失败了还能接着 BT），交给 PikPak；云端下好后按直链拉回同一个位置
    func sendToCloud(_ snapshot: Item, automatic: Bool = false, consented: Bool = false) {
        guard let candidate = Self.currentUnfinishedRouteItem(snapshot, in: items) else { return }
        guard PikPak.loggedInUser != nil, !PikPak.sessionInvalid else {
            promptPikPakRelink(for: candidate)
            return
        }
        guard !candidate.link.isEmpty, !cloudJobs.contains(where: { $0.link == candidate.link && $0.cleanupReady != true }) else { return }
        // 取回这段走代理、吃的是用户的流量：自动转已由 queueCloudConsent 问过，手动点也先说明一次
        guard consented || confirmCloudTraffic(candidate) else { return }
        // 确认框打开期间也可能下载完成。
        guard let item = Self.currentUnfinishedRouteItem(candidate, in: items) else { return }
        cloudTried.insert(item.linkKey)
        let base = item.location ?? item.file
        let dir = (item.location != nil && item.location != item.file ? item.location?.deletingLastPathComponent() : item.file?.deletingLastPathComponent())?.path
            ?? (pendingRecords[item.id]?.dir ?? Prefs.lastDir(.magnet)?.path ?? Folders.movies.path)
        var engineID: String?
        var pendingRecord: PendingRecord?
        var thunderJob: ThunderJob?
        switch item.source {
        case .engine(let id): engineID = id
        case .pending:
            guard let record = pendingRecords[item.id] else { return }
            pendingRecord = record
        case .thunder(let id):
            guard let original = thunderJobs.first(where: { $0.id == id }) else { return }
            thunderJob = original
        default: return
        }
        let cloudID = "cloud-" + UUID().uuidString
        let cloudDir = URL(fileURLWithPath: dir).appendingPathComponent(HandoffFiles.hiddenCloudFolder).appendingPathComponent(cloudID).path
        do { try FileManager.default.createDirectory(atPath: cloudDir, withIntermediateDirectories: true) }
        catch { notice = L("无法创建云盘保存位置，原任务仍保留"); return }
        let job = CloudJob(id: cloudID, title: item.title, link: item.link, dir: cloudDir,
                           engineID: engineID, partial: thunderJob == nil ? base?.path : nil, total: item.total,
                           pendingRecord: pendingRecord, thunderJob: thunderJob, cleanupAccount: PikPak.loggedInUser)
        cloudJobs.append(job)
        guard saveCloud() else {
            cloudJobs.removeAll { $0.id == job.id }
            notice = L("无法保存云盘任务状态，原任务仍保留")
            return
        }
        if let thunderJob { thunderJobs.removeAll { $0.id == thunderJob.id }; ThunderBridge.save(thunderJobs) }
        if pendingRecord != nil { dropPending(item.id) }
        selectedID = job.id; rebuild()
        Task {
            do {
                if let engineID { try await host.client.pause(engineID) }
                try await PikPak.shared.makeRoom(need: item.total)
                let t: PikPak.Task
                do {
                    t = try await PikPak.shared.offline(item.link)
                } catch {
                    let msg = error.localizedDescription.lowercased()
                    let isSpace = ["空间", "容量", "space", "storage", "quota"].contains { msg.contains($0) }
                    if isSpace, let emptied = try? await PikPak.shared.emptyAllTrash(), emptied > 0 {
                        t = try await PikPak.shared.offline(item.link)
                    } else {
                        throw error
                    }
                }
                if let k = cloudJobs.firstIndex(where: { $0.id == job.id }) {
                    cloudJobs[k].taskID = t.id; cloudJobs[k].fileID = t.fileID; cloudJobs[k].progress = t.progress; saveCloud()
                }
                let used = (try? await PikPak.shared.offlinesUsedToday()).map { String(localized: "，今天第 \($0) 次（免费约 \(PikPak.freeDailyOfflines) 次）") } ?? ""
                if automatic { notice = String(localized: "「\(item.title)」下不动，已自动交给 PikPak\(used)") }
                else { notice = thunderJob == nil ? String(localized: "已交给 PikPak 云盘离线「\(item.title)」\(used)") : String(localized: "已交给 PikPak\(used)；迅雷任务请在迅雷中暂停") }
                pollCloud()
            } catch { cloudFailed(job.id, error.localizedDescription) }
        }
    }

    private func cloudFailed(_ id: String, _ message: String) {
        guard let job = cloudJobs.first(where: { $0.id == id }) else { return }
        let message = message.replacingOccurrences(of: "继续使用需开通会员", with: L("请检查云盘容量或服务限制"))
        cloudJobs.removeAll { $0.id == id }; saveCloud()
        let dirURL = URL(fileURLWithPath: job.dir)
        if HandoffFiles.cloudBase(of: dirURL) != nil {
            HandoffFiles.removeIfEmpty(dirURL)
            HandoffFiles.removeIfEmpty(dirURL.deletingLastPathComponent())
        }
        rebuild()
        if let e = job.engineID {
            Task {
                do { try await host.client.resume(e); cloudFailureNotice(String(localized: "云盘离线失败：\(message)，已恢复原下载")) }
                catch { cloudFailureNotice(String(localized: "云盘离线失败：\(message)；原任务恢复失败，请手动继续")) }
                await poll()
            }
        } else if let previous = job.thunderJob {
            if !thunderJobs.contains(where: { $0.id == previous.id }) { thunderJobs.append(previous); ThunderBridge.save(thunderJobs) }
            rebuild(); cloudFailureNotice(String(localized: "云盘离线失败：\(message)，已恢复迅雷任务记录"))
        } else if let r = job.pendingRecord {
            let carry = r.carryDownloaded.map { (downloaded: $0, total: r.carryTotal ?? $0) }
            start(link: r.link, headers: r.headers, name: r.name, dir: URL(fileURLWithPath: r.dir), selectFiles: r.selectFiles,
                  carry: carry, title: r.title, originLink: r.originLink, verifyExisting: r.verifyExisting ?? false,
                  replacingThunderID: r.replacingThunderID)
            cloudFailureNotice(String(localized: "云盘离线失败：\(message)，已恢复原任务解析"))
        } else {
            cloudFailureNotice(String(localized: "云盘离线失败：\(message)，请重新添加任务"))
        }
    }

    private func cloudFailureNotice(_ text: String) {
        if text.contains("重新关联") || text.lowercased().contains("relink") {
            noticeAction = NoticeAction(title: "重新关联", forText: text, run: { NotificationCenter.default.post(name: PikPak.relinkRequested, object: nil) }, keepVisible: true)
        }
        if ["空间", "容量", "space", "storage"].contains(where: { text.lowercased().contains($0) }) {
            noticeAction = NoticeAction(title: "管理云盘空间", forText: text, run: { [weak self] in self?.manageCloudCopies() }, keepVisible: true)
        }
        notice = text
    }

    func manageCloudCopies() {
        guard let job = cloudJobs.first(where: { $0.cleanupReady == true }) else {
            NSWorkspace.shared.open(URL(string: "https://mypikpak.com/drive/")!)
            notice = L("已打开 PikPak 云盘；请检查容量和不需要的文件")
            return
        }
        guard Self.cloudCleanupAllowed(account: job.cleanupAccount, currentAccount: PikPak.loggedInUser, files: job.localCopies) else {
            notice = L("无法确认关联账号或本地文件，请在 PikPak 网页中检查云端副本")
            NSWorkspace.shared.open(URL(string: "https://mypikpak.com/drive/")!)
            return
        }
        let alert = NSAlert()
        alert.messageText = L("清理云端副本？")
        alert.informativeText = String(localized: "\(job.title)\n\n本地文件已核对大小。云端副本会移入 PikPak 回收站，容量没有释放时会彻底删除；本地文件不会删除。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清理云端副本"))
        alert.addButton(withTitle: L("稍后处理"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await cleanCloudCopy(job) }
    }

    private static func isSubtitle(_ item: Item) -> Bool {
        item.file.map { FileSelection.subtitleExt.contains($0.pathExtension.lowercased()) } ?? false
    }

    /// 迅雷下完：片子移回保存目录，原任务和它的半截文件一起清掉。这之后迅雷里那条任务会显示文件不在，不影响这边
    private func moveFinishedThunderJobsHome() {
        for k in thunderJobs.indices where thunderJobs[k].done && thunderJobs[k].homeMoveTried != true {
            guard let path = thunderJobs[k].folder, FileManager.default.fileExists(atPath: path),
                  let home = ThunderBridge.homeFolder(of: URL(fileURLWithPath: path)) else { continue }
            let folder = URL(fileURLWithPath: path)
            thunderJobs[k].homeMoveTried = true
            let source = thunderJobs[k].sourceEngineID
            let partial = source.flatMap { id in engineItems.first { $0.id == id } }.flatMap { $0.location ?? $0.file }
            do {
                if let moved = try HandoffFiles.moveThunderFolder(folder, to: home, partial: partial, keepName: false) {
                    thunderJobs[k].folder = moved.path
                    thunderJobs[k].dir = moved.deletingLastPathComponent().path
                    ThunderBridge.removeEmptyHolders(from: folder)
                }
                if let source {
                    thunderJobs[k].sourceEngineID = nil
                    Task { try? await host.client.delete(source, withFiles: false) }
                }
            } catch {
                notice = String(localized: "「\(thunderJobs[k].title)」已下完，但没能移回保存目录：\(error.localizedDescription)")
            }
            ThunderBridge.save(thunderJobs)
        }
    }

    /// 迅雷里的任务被用户删掉、或者根本没建成（在新任务窗口里点了取消）之后，这条其实已经不会再有进度了。
    /// 只读迅雷的任务账本（见 `ThunderBridge.liveness`），每条 20 秒查一次，不碰迅雷界面、不弹授权框
    private func checkThunderTasksAlive() {
        guard !thunderJobs.isEmpty else { return }
        if thunderCheckedAt.count > 200 {
            thunderCheckedAt = thunderCheckedAt.filter { id, _ in thunderJobs.contains { $0.id == id } }
        }
        var changed = false
        for k in thunderJobs.indices {
            let job = thunderJobs[k]
            guard !job.done, job.goneAt == nil else { continue }
            // 刚交出去先不判，别拿「账本还没写进来」当「没建成」。
            // 需要用户在迅雷点「立即下载」的那种（辅助功能没生效）：任务要么他点了（账本立刻就有），
            // 要么他取消了 —— 25 秒够用，不用干等两分钟，否则「请在迅雷查看」会一直挂着（11-15 用户反馈）
            let grace: TimeInterval = job.submitState == .needsAccessibility ? 25 : 120
            guard Date().timeIntervalSince(job.createdAt) > grace else { continue }
            if let at = thunderCheckedAt[job.id], Date().timeIntervalSince(at) < 20 { continue }
            thunderCheckedAt[job.id] = Date()
            let jobID = job.id
            switch ThunderBridge.liveness(of: job) {
            case .removed:
                thunderJobs[k].goneAt = Date()
                thunderJobs[k].speed = 0
                changed = true
                markThunderTrouble(L("迅雷里这条任务已被删除"), jobID: jobID, action: L("重新交给迅雷"),
                                   run: { [weak self] in self?.resubmitToThunder(jobID) })
            case .neverCreated:
                // 我们那次没看到迅雷建任务，两分钟过去账本里还是没有它，文件也一个字节没落：用户点了取消。
                // 不能再挂着「请在迅雷查看」，否则用户以为它还在迅雷里下（11-15 用户反馈）
                guard job.submitState != .submitted, job.bytes == 0, job.folder == nil else { continue }
                thunderJobs[k].goneAt = Date()
                thunderJobs[k].neverStarted = true
                thunderJobs[k].speed = 0
                changed = true
                // 迅雷没建成任务，我们建的那个空目录也一并收掉，别在保存目录里留个空壳
                HandoffFiles.removeIfEmpty(URL(fileURLWithPath: job.dir))
                markThunderTrouble(L("没交给迅雷：迅雷里没有这条任务"), jobID: jobID, action: L("重新交给迅雷"),
                                   run: { [weak self] in self?.resubmitToThunder(jobID) })
            case .alive, .unknown:
                continue
            }
        }
        if changed { ThunderBridge.save(thunderJobs) }
    }

    /// 迅雷那条出了状况：提示写短句（标题一长提示就两行），把列表滚到这条并闪一下，让用户知道是哪一条
    private func markThunderTrouble(_ text: String, jobID: String, action: String, run: @escaping () -> Void) {
        noticeAction = NoticeAction(title: action, forText: text, run: run)
        notice = text
        selectedID = jobID
        scrollTarget = jobID
        flashID = nil
        flashID = jobID
    }

    private static func isFailedStatus(_ status: Item.Status) -> Bool {
        if case .failed = status { return true }
        return false
    }

    /// 迅雷里的任务被删掉后重新交一次。这条本来就在迅雷手里，没有引擎任务可退，直接重新提交到同一个目录
    func resubmitToThunder(_ jobID: String) {
        guard let i = thunderJobs.firstIndex(where: { $0.id == jobID }) else { return }
        let job = thunderJobs[i]
        guard !job.link.isEmpty else { notice = L("这条任务没留下链接，交不了"); return }
        guard ThunderBridge.installed else { promptInstallThunder(); return }
        let safeDir = ThunderBridge.handoffBase(URL(fileURLWithPath: job.dir)).appendingPathComponent("迅雷下载", isDirectory: true)
            .appendingPathComponent(job.id, isDirectory: true).path
        do {
            try FileManager.default.createDirectory(atPath: safeDir, withIntermediateDirectories: true)
        } catch {
            notice = String(localized: "无法交给迅雷：\(error.localizedDescription)")
            return
        }
        thunderCheckedAt[job.id] = nil
        thunderJobs[i].dir = safeDir
        thunderJobs[i].folder = nil
        thunderJobs[i].goneAt = nil
        thunderJobs[i].neverStarted = nil
        thunderJobs[i].submitState = nil
        thunderJobs[i].done = false
        thunderJobs[i].checked = nil
        thunderJobs[i].dlSize = nil
        thunderJobs[i].written = nil
        thunderJobs[i].bytes = 0
        thunderJobs[i].speed = 0
        thunderJobs[i].measuredAt = nil
        thunderJobs[i].lastChangeAt = nil
        thunderJobs[i].createdAt = Date()
        ThunderBridge.save(thunderJobs)
        selectedID = job.id
        rebuild()
        ThunderBridge.open(link: job.link, saveDir: safeDir) { [weak self] result in
            self?.handleThunderSubmit(result, jobID: job.id, title: job.title, manual: true)
        }
    }

    /// 交给迅雷之后的结果处理（首次转交和「被删了重新交」共用）。
    /// 提示统一写一行短句：以前带整条片名，两行之长、每次转交都弹（11-15 用户反馈太吵）
    private func handleThunderSubmit(_ result: ThunderBridge.SubmitResult, jobID: String, title: String, manual: Bool) {
        if let i = thunderJobs.firstIndex(where: { $0.id == jobID }) {
            thunderJobs[i].submitState = switch result {
            case .submitted: .submitted
            case .unconfirmed: .unconfirmed
            case .needsAccessibility: .needsAccessibility
            case .alreadyExists: nil
            }
            ThunderBridge.save(thunderJobs)
        }
        switch result {
        case .submitted:
            // 静默：行上已经写着「迅雷任务」，进度也在动，不必每次再弹一条确认
            startThunderIfPaused(jobID)
        case .unconfirmed:
            let text = L("请在迅雷点一下「立即下载」")
            noticeAction = NoticeAction(title: L("打开迅雷"), forText: text, run: { [weak self] in self?.openThunder() })
            notice = text
        case .needsAccessibility:
            // 每次运行只提醒一次：设置里有「去允许」，行上也写着「请在迅雷查看」，不必每次转交都弹
            guard !axHintShown else { return }
            axHintShown = true
            let text = L("请在迅雷点「立即下载」；允许控制迅雷后可自动")
            noticeAction = NoticeAction(title: L("去允许"), forText: text, run: { [weak self] in self?.askAccessibility() })
            notice = text
        case .alreadyExists:
            thunderRefusedDuplicate(jobID: jobID, safeDir: thunderJobs.first { $0.id == jobID }?.dir ?? "", title: title, manual: manual)
        }
    }

    /// 本次运行是否已经提醒过「辅助功能」：只在第一次转交时弹一次，之后靠行上的「请在迅雷查看」和设置里的入口
    private var axHintShown = false

    /// 用户自己点「去允许」才弹系统授权框；交任务时不弹（系统框每调一次就弹一次，11-15 用户反馈反复弹）
    private func askAccessibility() {
        ThunderBridge.openAccessibilitySettings()
        ThunderBridge.promptAccessibility()
    }

    /// 云盘取回的文件移回保存目录。一个文件直接放保存目录；片子带字幕时放进以片名命名的文件夹。
    /// 字幕的内核任务随后移除（文件留着），已完成里只留片子一条。返回移动后的路径和大小，移动失败的保持原路径
    @discardableResult
    private func moveCloudFilesHome(_ items: [Item], directory: URL, title: String, partial: URL?) async -> [CloudLocalFile] {
        let current = items.compactMap { item in item.file.map { CloudLocalFile(path: $0.path, size: item.total) } }
        guard let base = HandoffFiles.cloudBase(of: directory) else { return current }
        let fm = FileManager.default
        let total = items.reduce(Int64(0)) { $0 + $1.total }
        if let partial, HandoffFiles.isDisposablePartial(partial, base: base, finished: directory, finishedSize: total) {
            try? fm.trashItem(at: partial, resultingItemURL: nil)
        }
        var home = base
        if items.count > 1 {
            home = HandoffFiles.unique(base.appendingPathComponent(HandoffFiles.safeName(title)))
            guard (try? fm.createDirectory(at: home, withIntermediateDirectories: true)) != nil else { return current }
        }
        var result: [CloudLocalFile] = []
        for item in items {
            guard let file = item.file else { continue }
            let target = HandoffFiles.unique(home.appendingPathComponent(file.lastPathComponent))
            guard (try? fm.moveItem(at: file, to: target)) != nil else {
                result.append(CloudLocalFile(path: file.path, size: item.total))
                continue
            }
            result.append(CloudLocalFile(path: target.path, size: item.total))
            relocated[item.id] = RelocatedFile(file: target.path, folder: items.count > 1 ? home.path : nil)
        }
        saveRelocated()
        HandoffFiles.removeIfEmpty(directory)
        HandoffFiles.removeIfEmpty(directory.deletingLastPathComponent())
        let videos = items.contains { !Self.isSubtitle($0) }
        for item in items where videos && Self.isSubtitle(item) && relocated[item.id] != nil {
            relocated[item.id] = nil
            try? await host.client.delete(item.id, withFiles: false)
        }
        saveRelocated()
        await poll()
        return result
    }

    /// 以前的版本把片子留在中转目录：启动时整理一次，并清掉没用的空目录。没在进行的任务才动
    private func migrateOldHandoffFolders() async {
        let inUse = Set(cloudJobs.map { URL(fileURLWithPath: $0.dir).standardizedFileURL.path })
            .union(thunderJobs.filter { !$0.done }.map { URL(fileURLWithPath: $0.dir).standardizedFileURL.path })
        var groups: [URL: [Item]] = [:]
        for item in engineItems where item.status == .done && relocated[item.id] == nil {
            guard let file = item.file, FileManager.default.fileExists(atPath: file.path) else { continue }
            let directory = file.deletingLastPathComponent().standardizedFileURL
            if HandoffFiles.cloudBase(of: directory) != nil, !inUse.contains(directory.path) { groups[directory, default: []].append(item) }
        }
        var migratedBases: [URL] = []
        for (directory, items) in groups {
            if let base = HandoffFiles.cloudBase(of: directory) { migratedBases.append(base) }
            let main = items.first { !Self.isSubtitle($0) } ?? items[0]
            await moveCloudFilesHome(items, directory: directory, title: main.title, partial: nil)
        }
        // 只清理实际出现过中转任务的根目录，不再每次启动盲扫默认「下载」目录触发系统隐私授权弹窗
        let roots = HandoffFiles.handoffCleanupRoots(
            cloudDirs: cloudJobs.map { URL(fileURLWithPath: $0.dir) },
            thunderDirs: thunderJobs.map { URL(fileURLWithPath: $0.dir) },
            migratedCloudBases: migratedBases
        )
        let fm = FileManager.default
        for root in roots {
            for name in ["PikPak 下载", HandoffFiles.hiddenCloudFolder, "迅雷下载"] {
                let holder = root.appendingPathComponent(name)
                guard fm.fileExists(atPath: holder.path) else { continue }
                for child in (try? fm.contentsOfDirectory(at: holder, includingPropertiesForKeys: nil)) ?? []
                where !inUse.contains(child.standardizedFileURL.path) {
                    HandoffFiles.removeIfEmpty(child)
                }
                HandoffFiles.removeIfEmpty(holder)
            }
        }
    }

    /// 空间不足：先清离线任务留下的回收站，不够则彻底清空回收站，再重交一次
    private func retryAfterEmptyingTrash(_ job: CloudJob) async -> Bool {
        guard let index = cloudJobs.firstIndex(where: { $0.id == job.id }) else { return false }
        cloudJobs[index].spaceRetried = true
        saveCloud()
        var removed = (try? await PikPak.shared.emptyOfflineTrash()) ?? 0
        if removed == 0 {
            removed = (try? await PikPak.shared.emptyAllTrash()) ?? 0
        }
        guard removed > 0,
              let retried = try? await PikPak.shared.offline(job.link),
              let k = cloudJobs.firstIndex(where: { $0.id == job.id }) else { return false }
        cloudJobs[k].taskID = retried.id; cloudJobs[k].fileID = retried.fileID; cloudJobs[k].progress = retried.progress
        saveCloud()
        notice = String(localized: "已清理 PikPak 回收站，重新离线「\(job.title)」")
        return true
    }

    /// 拉回完成后清理云端副本。任何一项核对不过或请求失败都保留云端文件，可在提示或设置里重试
    private func cleanCloudCopy(_ job: CloudJob) async {
        let files = job.localCopies
        func keep(_ text: String) {
            noticeAction = NoticeAction(title: "管理云盘空间", forText: text, run: { [weak self] in self?.manageCloudCopies() })
            notice = text
        }
        guard Self.cloudCleanupAllowed(account: job.cleanupAccount, currentAccount: PikPak.loggedInUser, files: files) else {
            keep(String(localized: "「\(job.title)」的账号或本地文件已变化，云端副本已保留")); return
        }
        do {
            guard try await PikPak.shared.holds(job.fileID, sizes: files.map(\.size)) else {
                keep(String(localized: "「\(job.title)」云端内容和本地文件对不上，云端副本已保留")); return
            }
            let size = files.reduce(Int64(0)) { $0 + $1.size }
            let result = try await PikPak.shared.reclaim(job.fileID, size: size)
            cloudJobs.removeAll { $0.id == job.id }
            saveCloud()
            switch result {
            case .freed(let bytes): notice = String(localized: "「\(job.title)」已下载到本机，已清理云端副本，释放 \(bytes.bytesText)。\(countRescue())")
            case .unconfirmed: notice = String(localized: "「\(job.title)」已下载到本机，已清理云端副本。\(countRescue())")
            }
        } catch {
            keep(String(localized: "「\(job.title)」已下载到本机，云端副本清理失败：\(error.localizedDescription)"))
        }
    }

    private func recoverCloudPreparation(_ job: CloudJob, message: String) async {
        guard let tasks = try? await host.client.tasks() else { return }
        let existing = Set(tasks.map(\.id))
        let unrecorded = Self.unrecordedCloudPulls(job, tasks: tasks)
        do {
            for task in tasks where unrecorded.contains(task.id) && ["running", "ready", "wait"].contains(task.status) {
                try await host.client.pause(task.id)
            }
            try await Self.rollbackCloudPulls(job.pulling ?? [], existing: existing) { id in
                try await self.host.client.delete(id, withFiles: false)
            }
        } catch { notice = L("云盘任务恢复暂未完成，请检查下载引擎连接"); return }
        cloudFailed(job.id, unrecorded.isEmpty ? message : String(localized: "\(message)；发现未记录的拉回任务，已保留并暂停进行中的任务，请检查任务列表"))
    }

    /// 每 5 秒查一次云端进度；下好后取直链交给内核，删掉原来的 BT 任务和它下的那一点
    private func pollCloud() {
        guard !cloudPolling else { return }
        cloudPolling = true
        Task {
            defer { cloudPolling = false }
            while cloudJobs.contains(where: { $0.cleanupReady != true }) {
                for job in cloudJobs where job.preparingPulls == true {
                    await recoverCloudPreparation(job, message: L("云盘拉回任务创建中断"))
                }
                // 拉回完成的：核对本地文件后清理云端副本、结束这个云盘任务
                for job in cloudJobs where job.pulling != nil && job.preparingPulls != true && job.cleanupReady != true {
                    let ids = job.pulling ?? []
                    let finished = !ids.isEmpty && ids.allSatisfy { id in engineItems.first { $0.id == id }?.status == .done }
                    // 取回任务都被移除了，这条记录永远等不到完成
                    if engineSeeded, !ids.isEmpty, !ids.contains(where: { id in engineItems.contains { $0.id == id } }) {
                        cloudJobs.removeAll { $0.id == job.id }; saveCloud()
                        continue
                    }
                    if finished {
                        let items = ids.compactMap { id in engineItems.first { $0.id == id } }
                            .filter { Self.cloudCopyCanBeRemoved(file: $0.file, expectedSize: $0.total) }
                        guard items.count == ids.count else {
                            cloudJobs.removeAll { $0.id == job.id }; saveCloud()
                            notice = String(localized: "「\(job.title)」本地文件和云端大小不一致，云端文件已保留")
                            continue
                        }
                        // 先移回保存目录、清半截文件，云端清理核对的是移动后的路径
                        let pulled = await moveCloudFilesHome(items, directory: URL(fileURLWithPath: job.dir), title: job.title,
                                                              partial: job.partial.map(URL.init(fileURLWithPath:)))
                        if let k = cloudJobs.firstIndex(where: { $0.id == job.id }) {
                            cloudJobs[k].pulling = items.filter { !Self.isSubtitle($0) }.map(\.id)
                        }
                        if !job.fileID.isEmpty, job.cleanupAccount != nil,
                           let index = cloudJobs.firstIndex(where: { $0.id == job.id }) {
                            cloudJobs[index].cleanupReady = true
                            cloudJobs[index].cleanupFiles = pulled
                            if saveCloud() {
                                if Prefs.autoCleanCloud {
                                    await cleanCloudCopy(cloudJobs[index])
                                } else {
                                    let text = String(localized: "「\(job.title)」已下载到本机，可清理云端副本")
                                    noticeAction = NoticeAction(title: "清理云端副本", forText: text, run: { [weak self] in self?.manageCloudCopies() })
                                    notice = text
                                }
                            } else {
                                cloudJobs[index].cleanupReady = nil
                                cloudJobs[index].cleanupFiles = nil
                                notice = L("无法保存云端清理记录，云端文件已保留")
                            }
                        } else {
                            cloudJobs.removeAll { $0.id == job.id }; saveCloud()
                        }
                    }
                }
                for job in cloudJobs where !job.taskID.isEmpty && job.pulling == nil {
                    let t: PikPak.Task
                    do {
                        t = try await PikPak.shared.status(job.taskID, fileID: job.fileID)
                        cloudUnreachableNoticed = false
                    } catch {
                        // 登录失效立即中止并恢复原任务，不再无声轮询
                        if case PikPak.PikPakError.sessionExpired = error {
                            cloudFailed(job.id, error.localizedDescription)
                            continue
                        }
                        if case PikPak.PikPakError.notLoggedIn = error {
                            cloudFailed(job.id, error.localizedDescription)
                            continue
                        }
                        // 云盘任务查不到进度时列表一动不动，要说清原因；断网期间只说一次，别每轮都弹
                        if case PikPak.PikPakError.unreachable = error, !cloudUnreachableNoticed {
                            cloudUnreachableNoticed = true
                            notice = error.localizedDescription
                        }
                        continue
                    }
                    if t.phase == "PHASE_TYPE_ERROR" {
                        if t.message?.contains("空间") == true, job.spaceRetried != true, await retryAfterEmptyingTrash(job) { continue }
                        cloudFailed(job.id, t.message ?? L("云端下载出错"))
                        continue
                    }
                    if let k = cloudJobs.firstIndex(where: { $0.id == job.id }) {
                        if t.progress > cloudJobs[k].progress {
                            cloudJobs[k].lastProgressAt = Date()
                            cloudStallNoticed.remove(job.id)
                        }
                        cloudJobs[k].progress = t.progress
                        let stalled = Self.isCloudStalled(progress: t.progress, lastProgressAt: cloudJobs[k].lastProgressAt ?? cloudJobs[k].createdAt)
                        if stalled, cloudStallNoticed.insert(job.id).inserted {
                            let isFake = Self.isSuspiciousFakeMovieExe(job.title)
                            let text = isFake
                                ? String(localized: "「\(job.title)」疑似伪装成电影的 .exe 假种且云端无进度，建议取消")
                                : String(localized: "「\(job.title)」云端已长时间 0% 无进度，可能无源或冷门，可取消或改用迅雷")
                            noticeAction = NoticeAction(title: L("取消云端任务"), forText: text, run: { [weak self] in
                                guard let self, let current = self.items.first(where: { $0.id == job.id }) else { return }
                                self.remove(current, moveFiles: false)
                            }, keepVisible: true)
                            notice = text
                        }
                    }
                    guard t.phase == "PHASE_TYPE_COMPLETE" else { continue }
                    do {
                        let selection = try await PikPak.shared.files(of: t.fileID.isEmpty ? job.fileID : t.fileID)
                        let files = selection.files
                        guard !files.isEmpty else { cloudFailed(job.id, L("云端没有可下载的文件")); continue }
                        let currentDir = URL(fileURLWithPath: job.dir)
                        let pullDir = currentDir.lastPathComponent == job.id ? currentDir : currentDir.appendingPathComponent(HandoffFiles.hiddenCloudFolder).appendingPathComponent(job.id)
                        try FileManager.default.createDirectory(at: pullDir, withIntermediateDirectories: true)
                        guard let initial = cloudJobs.firstIndex(where: { $0.id == job.id }) else { continue }
                        cloudJobs[initial].pulling = []
                        cloudJobs[initial].preparingPulls = true
                        cloudJobs[initial].dir = pullDir.path
                        cloudJobs[initial].includesAllCloudFiles = selection.includesAll
                        if !t.fileID.isEmpty { cloudJobs[initial].fileID = t.fileID }
                        guard saveCloud() else {
                            cloudJobs[initial].pulling = nil
                            cloudJobs[initial].preparingPulls = nil
                            cloudFailed(job.id, L("无法保存云盘任务状态"))
                            continue
                        }
                        let created = try await Self.createCloudPulls(files, create: { f in
                            let id = try await self.host.client.create(url: f.url, directory: pullDir.path, name: f.name)
                            guard let index = self.cloudJobs.firstIndex(where: { $0.id == job.id }) else {
                                try? await self.host.client.delete(id, withFiles: false)
                                throw EngineError.server(L("云盘任务已移除"))
                            }
                            self.cloudJobs[index].pulling?.append(id)
                            guard self.saveCloud() else {
                                try? await self.host.client.delete(id, withFiles: false)
                                throw EngineError.server(L("无法保存云盘任务状态"))
                            }
                            return id
                        }, rollback: { id in
                            try? await self.host.client.delete(id, withFiles: false)
                        })
                        guard let k = cloudJobs.firstIndex(where: { $0.id == job.id }) else {
                            for id in created { try? await host.client.delete(id, withFiles: false) }
                            continue
                        }
                        cloudJobs[k].pulling = created
                        cloudJobs[k].preparingPulls = false
                        guard saveCloud() else {
                            cloudJobs[k].preparingPulls = true
                            await recoverCloudPreparation(cloudJobs[k], message: L("无法保存云盘任务状态"))
                            continue
                        }
                        if let e = job.engineID { try? await host.client.delete(e, withFiles: false) }
                        if let index = files.indices.max(by: { files[$0].size < files[$1].size }) { selectedID = created[index] }
                        notice = String(localized: "「\(job.title)」云端已下好，正在取回本机，取完自动清理云端")
                        await poll()
                    } catch {
                        if let current = cloudJobs.first(where: { $0.id == job.id }), current.preparingPulls == true {
                            await recoverCloudPreparation(current, message: error.localizedDescription)
                        } else if !(error is URLError) {   // 网络抖动（11-04 实测 TLS 错误）下一轮重试，别丢任务、把文件留在云盘占空间
                            cloudFailed(job.id, error.localizedDescription)
                        }
                    }
                }
                saveCloud(); rebuild()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// 交给迅雷（见 ThunderBridge）：我们这边的任务删掉、已下的一点点移到废纸篓（同名文件会和迅雷打架），
    /// 换成一条「迅雷」任务，进度从迅雷写的文件里量。
    /// promptIfMissing：用户主动点的时候没装迅雷要说清楚并给官网；自动接管时静默留在本地下，别弹窗打断下载
    func handToThunder(_ item: Item, promptIfMissing: Bool = true) {
        guard !item.link.isEmpty else { notice = L("这条任务没留下链接，交不了"); return }
        guard ThunderBridge.installed else {
            if promptIfMissing { promptInstallThunder() }
            else { notice = String(localized: "没找到迅雷，「\(item.title)」继续由闪电全能下载下（设置里可关掉「自动交给迅雷」）") }
            return
        }
        let dir = (item.location != nil && item.location != item.file ? item.location?.deletingLastPathComponent() : item.file?.deletingLastPathComponent())?.path
            ?? (pendingRecords[item.id]?.dir ?? Prefs.lastDir(.magnet)?.path ?? Folders.movies.path)
        let sourceID: String?
        let pendingRecord: PendingRecord?
        switch item.source {
        case .engine(let id): sourceID = id; pendingRecord = nil
        case .pending:
            guard let record = pendingRecords[item.id] else { return }
            sourceID = nil; pendingRecord = record
        default: return
        }
        let jobID = "thunder-" + UUID().uuidString
        let hash = ThunderBridge.infoHash(item.link)
        let candidate = ThunderJob(id: jobID, title: item.title, link: item.link, dir: dir,
                                   hash: hash, total: item.total, createdAt: Date())
        let existingFolder = ThunderBridge.locateNow(candidate)
        var useExisting = false
        // 收回时文件夹已被移回保存目录，迅雷的旧任务指不到它了，关联不上，只能重新提交
        if existingFolder != nil, !item.fromThunder {
            guard promptIfMissing else {
                notice = L("发现迅雷已有下载文件，请手动选择是否关联迅雷任务")
                return
            }
            let alert = NSAlert()
            alert.messageText = L("发现迅雷已有下载文件")
            alert.informativeText = L("如果迅雷里仍有这条任务，可关联已有文件，再到迅雷中继续下载；如果任务已从迅雷移除，可以重新提交。")
            alert.addButton(withTitle: L("关联已有任务"))
            alert.addButton(withTitle: L("重新提交"))
            alert.addButton(withTitle: L("取消"))
            NSApp.activate(ignoringOtherApps: true)
            let answer = alert.runModal()
            guard answer == .alertFirstButtonReturn || answer == .alertSecondButtonReturn else { return }
            useExisting = answer == .alertFirstButtonReturn
        }
        let safeDir = ThunderBridge.handoffBase(URL(fileURLWithPath: dir)).appendingPathComponent("迅雷下载", isDirectory: true)
            .appendingPathComponent(jobID, isDirectory: true).path
        Task {
            // 收回过的任务：迅雷里的旧任务还在就接着用它，重新提交只会被判重
            if item.fromThunder, let hash, let existingFolder, let original = thunderFolders[hash],
               await ThunderBridge.taskExists(folderName: URL(fileURLWithPath: original).lastPathComponent, name: item.rawTitle) {
                do {
                    if let sourceID { try await host.client.pause(sourceID) }
                    try HandoffFiles.moveBackForThunder(URL(fileURLWithPath: existingFolder), to: URL(fileURLWithPath: original))
                } catch {
                    if let sourceID { try? await host.client.resume(sourceID) }
                    notice = String(localized: "无法交给迅雷：\(error.localizedDescription)，原任务仍保留")
                    return
                }
                let job = ThunderJob(id: jobID, title: item.title, link: item.link, dir: URL(fileURLWithPath: original).deletingLastPathComponent().path,
                                     folder: original, hash: hash, name: item.rawTitle, total: item.total,
                                     createdAt: Date(), sourceEngineID: sourceID, sourcePending: pendingRecord)
                thunderJobs.append(job); ThunderBridge.save(thunderJobs)
                if pendingRecord != nil { dropPending(item.id) }
                selectedID = job.id; rebuild()
                notice = String(localized: "已交回迅雷接着下「\(item.title)」")
                startThunderIfPaused(jobID)
                return
            }
            do {
                if !useExisting { try FileManager.default.createDirectory(atPath: safeDir, withIntermediateDirectories: true) }
                if let sourceID { try await host.client.pause(sourceID) }
            } catch {
                notice = String(localized: "无法交给迅雷：\(error.localizedDescription)，原任务仍保留")
                return
            }
            let job = ThunderJob(id: jobID, title: item.title, link: item.link, dir: useExisting ? dir : safeDir,
                                 folder: useExisting ? existingFolder : nil, hash: hash, name: item.rawTitle, total: item.total,
                                 createdAt: Date(), sourceEngineID: sourceID, sourcePending: pendingRecord)
            thunderJobs.append(job); ThunderBridge.save(thunderJobs)
            if pendingRecord != nil { dropPending(item.id) }
            selectedID = job.id; rebuild()
            if useExisting {
                notice = L("已关联迅雷下载文件；请在迅雷中确认任务并继续下载")
                openThunder()
                startThunderIfPaused(jobID)
                return
            }
            ThunderBridge.open(link: item.link, saveDir: safeDir) { [weak self] result in
                self?.handleThunderSubmit(result, jobID: jobID, title: item.title, manual: promptIfMissing)
            }
        }
    }

    /// 刚交出去时迅雷里这条停着就让它开始。只在交接后查一小会儿，之后用户在迅雷里暂停不跟他抢；
    /// 迅雷没有单条开始的按钮（要悬停才出现），只能按「全部开始」，其他暂停的任务也会开始，所以提示里说清
    private func startThunderIfPaused(_ jobID: String) {
        Task {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard thunderHeldAt == nil, let job = thunderJobs.first(where: { $0.id == jobID }), !job.done, job.speed == 0 else { return }
                if await ThunderBridge.resumeJobsAfterLaunch([job]) {
                    notice = L("已让迅雷开始这条（其他暂停的也会一起开始）")
                    return
                }
            }
        }
    }

    /// 迅雷说任务已存在：撤销这次转交、原任务接着下，并说清楚要去迅雷删哪里。我们删不了迅雷的任务
    private func thunderRefusedDuplicate(jobID: String, safeDir: String, title: String, manual: Bool) {
        guard let job = thunderJobs.first(where: { $0.id == jobID }) else { return }
        thunderJobs.removeAll { $0.id == jobID }; ThunderBridge.save(thunderJobs)
        HandoffFiles.removeIfEmpty(URL(fileURLWithPath: safeDir))
        ThunderBridge.removeEmptyHolders(from: URL(fileURLWithPath: safeDir))
        if let engineID = job.sourceEngineID {
            Task { try? await host.client.resume(engineID); await poll() }
        } else if let record = job.sourcePending {
            start(link: record.link, headers: record.headers, name: record.name, dir: URL(fileURLWithPath: record.dir),
                  selectFiles: record.selectFiles, originLink: record.originLink)
        }
        rebuild()
        guard manual else {
            notice = String(localized: "「\(title)」没交给迅雷：迅雷里已有同一个任务，继续由闪电下载")
            return
        }
        let alert = NSAlert()
        alert.messageText = L("迅雷里已有这条任务")
        alert.informativeText = L("迅雷不允许重复添加同一个任务，放进回收站的也算。任务已继续由闪电下载。\n\n如果还想交给迅雷，请先到迅雷把这条任务彻底删除（回收站里也要删），再点一次「用迅雷下载」。")
        alert.addButton(withTitle: L("打开迅雷"))
        alert.addButton(withTitle: L("知道了"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { openThunder() }
    }

    /// 收回：不再让迅雷下，改由闪电全能下载接着下。用迅雷文件夹里它自己存的种子建任务、目录指回原处，
    /// 内核会校验已下好的数据、只补没下的部分。
    /// 迅雷的暂停按钮我们点不到，所以先确认它确实没在写：还在写就只提醒一句，不收——
    /// 建个暂停的任务等用户去停，用户看到的是「暂停 + 进度 0」，像从头重下（11-01 用户反馈）
    func reclaimFromThunder(_ item: Item) {
        guard Self.currentUnfinishedRouteItem(item, in: items) != nil,
              case .thunder(let id) = item.source,
              let job = thunderJobs.first(where: { $0.id == id && !$0.done }) else { return }
        notice = L("正在确认迅雷已经停下…")
        Task {
            guard Self.currentUnfinishedRouteItem(item, in: items) != nil else {
                notice = nil
                return
            }
            // 先尽量把迅雷的任务文件夹找到，否则判不了它停没停
            var probe = job
            if probe.folder == nil, let found = ThunderBridge.locateNow(probe) {
                probe.folder = found
                if let i = thunderJobs.firstIndex(where: { $0.id == id }) {
                    thunderJobs[i].folder = found; ThunderBridge.save(thunderJobs); rebuild()
                }
            }
            let state = await ThunderBridge.stopForReclaim(probe)
            if state != .idle {
                notice = nil
                if state == .cancelled { return }
                NSApp.activate(ignoringOtherApps: true)
                let answer = ThunderBridge.reclaimAlert(state).runModal()
                if answer == .alertThirdButtonReturn { ThunderBridge.openAccessibilitySettings(); return }
                // 在写：只能等用户去暂停；找不到文件夹：默认再等等，用户坚持才往下走
                if state == .writing || answer != .alertFirstButtonReturn { return }
            }
            guard Self.currentUnfinishedRouteItem(item, in: items) != nil,
                  var job = thunderJobs.first(where: { $0.id == id && !$0.done }) else {
                notice = nil
                return
            }
            let torrent = job.folder.flatMap { folder -> String? in
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
                guard let hash = job.hash else { return nil }
                return names.filter { $0.hasPrefix(".magent_") && $0.hasSuffix(".torrent") }
                    .map { URL(fileURLWithPath: folder).appendingPathComponent($0) }
                    .first { url in
                        guard let data = try? Data(contentsOf: url) else { return false }
                        return TorrentMetadata.totalSize(data: data, expectedHash: hash) != nil
                    }?.path
            }
            var link = torrent ?? job.link
            guard !link.isEmpty else { notice = L("这条任务没留下链接，收不回来"); return }
            // 迅雷记的已下量先填上，解析和校验期间列表里就显示真实进度，不会跳回 0；
            // 原始磁力一起带过去，收回后右键里的「交给云盘离线」「用迅雷下载」还在
            let origin = job.link.isEmpty ? nil : job.link
            // 复用旧迅雷任务时，已下载文件在定位出的目录，而非本次预设的新目录。
            // 接着下之前先把文件夹移回保存目录，之后内核就在正常位置继续；同名的东西清不掉就留在原处
            if let path = job.folder, let home = ThunderBridge.homeFolder(of: URL(fileURLWithPath: path)),
               let index = thunderJobs.firstIndex(where: { $0.id == id }) {
                let partial = job.sourceEngineID.flatMap { source in engineItems.first { $0.id == source } }.flatMap { $0.location ?? $0.file }
                if let moved = try? HandoffFiles.moveThunderFolder(URL(fileURLWithPath: path), to: home, partial: partial, keepName: true) {
                    thunderJobs[index].folder = moved.path
                    thunderJobs[index].dir = moved.deletingLastPathComponent().path
                    ThunderBridge.save(thunderJobs)
                    ThunderBridge.removeEmptyHolders(from: URL(fileURLWithPath: path))
                    job = thunderJobs[index]
                    // 种子跟着文件夹搬了，旧路径已经读不到，不改的话下面建任务会静默失败（11-05 用户：一直「请查看迅雷」）
                    if torrent != nil { link = ThunderBridge.pathAfterMove(link, from: path, to: moved.path) }
                    if let hash = job.hash { thunderFolders[hash] = path; saveThunderFolders() }
                }
            }
            guard LinkKind.of(link) != nil else { notice = L("没能收回：找不到迅雷留下的种子文件，任务仍保留"); return }
            let downloadDir = job.folder.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                ?? URL(fileURLWithPath: job.dir)
            start(link: link, dir: downloadDir,
                  carry: (job.checked ?? 0, job.dlSize ?? job.total), title: item.title,
                  originLink: origin, verifyExisting: true, replacingThunderID: id)
            notice = String(localized: "正在取回迅雷素材「\(item.title)」，取完后自动继续下载")
        }
    }

    /// 重新校验：让内核把磁盘上已经下好的数据对一遍。换内核后进度归零、或者想确认文件完整时用
    func reverify(_ item: Item) {
        guard case .engine(let id) = item.source else { return }
        guard !item.checking else { return }
        guard relocated[item.id] == nil else { notice = L("这条已下完并整理到保存目录，不需要重新校验"); return }
        notice = String(localized: "正在重新校验「\(item.title)」已下的数据…")
        Task {
            do { try await host.client.verifyExisting(id: id) }
            catch { notice = String(localized: "校验请求没成功：\(error.localizedDescription)") }
            await poll()
        }
    }

    /// 迅雷任务边下边播：迅雷大体按顺序写文件，直接用播放器打开正在写的文件
    func playThunderFile(_ item: Item) {
        guard let f = item.file else { return }
        guard let player = Self.streamPlayer else { notice = L("边下边播需要 IINA 或 VLC 播放器"); return }
        NSWorkspace.shared.open([f], withApplicationAt: player, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    func restoreOriginalFromThunder(_ item: Item) {
        guard Self.currentUnfinishedRouteItem(item, in: items) != nil,
              case .thunder(let id) = item.source,
              let job = thunderJobs.first(where: { $0.id == id && !$0.done }) else { return }
        // 这条是搬回迅雷位置的：原任务的文件在保存目录，要先搬回去
        if let hash = job.hash, let folder = job.folder, thunderFolders[hash] == folder,
           let home = ThunderBridge.homeFolder(of: URL(fileURLWithPath: folder)) {
            _ = try? HandoffFiles.moveThunderFolder(URL(fileURLWithPath: folder), to: home, partial: nil, keepName: true)
            ThunderBridge.removeEmptyHolders(from: URL(fileURLWithPath: folder))
        }
        if let engineID = job.sourceEngineID {
            Task {
                do {
                    try await host.client.resume(engineID)
                    thunderJobs.removeAll { $0.id == id }; ThunderBridge.save(thunderJobs)
                    notice = L("已改回闪电原来的下载，迅雷已下的部分不会用上；请到迅雷暂停这条任务")
                    await poll()
                } catch { notice = String(localized: "恢复原下载失败：\(error.localizedDescription)，任务仍保留") }
            }
        } else if let record = job.sourcePending {
            thunderJobs.removeAll { $0.id == id }; ThunderBridge.save(thunderJobs); rebuild()
            start(link: record.link, headers: record.headers, name: record.name,
                  dir: URL(fileURLWithPath: record.dir), selectFiles: record.selectFiles, originLink: record.originLink)
            notice = L("已改回闪电原来的下载，迅雷已下的部分不会用上；请到迅雷暂停这条任务")
        } else { notice = L("没有可恢复的原任务，请使用收回功能") }
    }

    func forgetThunder(_ id: String) {
        thunderJobs.removeAll { $0.id == id }; ThunderBridge.save(thunderJobs); rebuild()
    }

    /// 能边下边播的播放器（能播正在写入的文件）；QuickTime 不行
    static var streamPlayer: URL? {
        ["/Applications/IINA.app", "/Applications/VLC.app"].map(URL.init(fileURLWithPath:))
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 正在缓冲、等着打开播放器的任务（防止连点开出好几个播放器）
    @Published private(set) var buffering = Set<String>()
    /// 缓冲进度（片头已下到的比例），显示在任务行上
    @Published private(set) var bufferProgress: [String: Double] = [:]

    /// 边下边播（参照迅雷）：播放器直接连内核的播放地址，要哪段内核先下哪段再送过去，
    /// 不用先等片头，拖进度条也能直接跳；同时让内核按顺序往后下，播着不卡
    func playWhileDownloading(_ item: Item) {
        guard case .engine(let id) = item.source, let f = item.file else { return }
        guard !buffering.contains(item.id) else { return }   // 连点不重复开
        guard let player = Self.streamPlayer else { notice = L("边下边播需要 IINA 或 VLC 播放器"); return }
        buffering.insert(item.id)
        bufferProgress[item.id] = 0
        selectedID = item.id
        Task {
            defer { buffering.remove(item.id); bufferProgress[item.id] = nil }
            if item.status == .paused { try? await host.client.resume(id) }
            do { try await host.client.stream(id) } catch { notice = L("这个任务暂不支持边下边播"); return }
            guard let url = host.client.playURL(id: id, fileName: f.lastPathComponent) else { return }
            NSWorkspace.shared.open([url], withApplicationAt: player, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            try? await Task.sleep(nanoseconds: 2_000_000_000)   // 按钮上的「正在打开」留一会儿
        }
    }

    /// 文件开头 4 MB 已下到的比例（按 256 KB 一段抽查；BT 没下到的地方读出来是 0）
    nonisolated static func headProgress(_ f: URL) -> Double {
        guard let h = try? FileHandle(forReadingFrom: f) else { return 0 }
        defer { try? h.close() }
        var got = 0
        for block in 0..<16 {
            try? h.seek(toOffset: UInt64(block) << 18)
            guard let d = try? h.read(upToCount: 4096), !d.isEmpty else { break }
            if !d.allSatisfy({ $0 == 0 }) { got += 1 }
        }
        return Double(got) / 16
    }

    func reveal(_ item: Item) {
        guard let f = item.file ?? item.location else { return }
        if FileManager.default.fileExists(atPath: f.path) { NSWorkspace.shared.activateFileViewerSelecting([f]) }
        else { NSWorkspace.shared.open(f.deletingLastPathComponent()) }
    }

    private var recentOpenAt: [String: Date] = [:]

    func open(_ item: Item) {
        if item.fileGone {
            showNotice(L("文件不在原位置，可能已被移动或删除"), kind: .warning)
            return
        }
        guard let f = item.file ?? item.location, FileManager.default.fileExists(atPath: f.path) else {
            showNotice(L("文件不在原位置，可能已被移动或删除"), kind: .warning)
            return
        }

        let mode = CompletedFileAction.mode(for: f)
        switch mode {
        case .revealInFinder:
            reveal(item)
        case .openFolder:
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(f, configuration: config) { [weak self] _, error in
                guard error != nil else { return }
                Task { @MainActor in self?.reveal(item) }
            }
        case .openInstaller:
            let now = Date()
            if let last = recentOpenAt[item.id], now.timeIntervalSince(last) < 1.5 { return }
            recentOpenAt[item.id] = now
            let openingText = String(format: L("正在打开 %@…"), f.lastPathComponent)
            showNotice(openingText, kind: .progress)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(f, configuration: config) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if error != nil {
                        self.reveal(item)
                        self.showNotice(L("未能直接打开，已在访达中显示"), kind: .warning)
                    } else {
                        try? await Task.sleep(for: .seconds(1.5))
                        if self.notice == openingText { self.notice = nil }
                    }
                }
            }
        case .openDefault:
            let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: f)
            let preferredSubtitle = SubtitlePolisher.preferredPlaybackSubtitle(for: f)
            if let plan = CompletedFileAction.preferredIINALaunch(for: f, defaultApp: defaultApp, preferredSubtitle: preferredSubtitle) {
                Task.detached(priority: .userInitiated) { [weak self] in
                    let ok: Bool = {
                        let proc = Process()
                        proc.executableURL = plan.cli
                        proc.arguments = plan.arguments
                        proc.standardInput = FileHandle.nullDevice
                        proc.standardOutput = FileHandle.nullDevice
                        proc.standardError = FileHandle.nullDevice
                        do {
                            try proc.run()
                            proc.waitUntilExit()
                            return proc.terminationStatus == 0
                        } catch {
                            return false
                        }
                    }()
                    guard !ok else { return }
                    await MainActor.run { [weak self] in
                        let config = NSWorkspace.OpenConfiguration()
                        config.activates = true
                        NSWorkspace.shared.open(f, configuration: config) { [weak self] _, error in
                            guard error != nil else { return }
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.reveal(item)
                                self.showNotice(L("没有默认应用可打开，已在访达中显示"), kind: .info)
                            }
                        }
                    }
                }
                return
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open(f, configuration: config) { [weak self] _, error in
                guard error != nil else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reveal(item)
                    self.showNotice(L("没有默认应用可打开，已在访达中显示"), kind: .info)
                }
            }
        }
    }

    // MARK: 剪贴板

    func checkClipboard() {
        guard ClipboardWatcher.enabled, let s = NSPasteboard.general.string(forType: .string) else { return }
        let links = newClipboardLinks(in: s).filter(LinkKind.worthPopup)
        guard !links.isEmpty else { return }
        markSeen(links)
        clipboardLinks = links
    }

    /// 一段文字里还没提示过、也不在列表中的链接；freshCopy=true 表示用户刚刚重新按了 ⌘C，多文件网盘分享链接允许再次弹出
    func newClipboardLinks(in text: String, freshCopy: Bool = false) -> [String] {
        guard text.count < 20000 else { return [] }
        return LinkKind.pastedLinks(from: text).filter { link in
            if !freshCopy && seenClipboard.contains(link) { return false }
            if let share = WeChatHandoff.canonicalShare(link) {
                return existingWeChatItem(share) == nil && !weChatParsingShares.contains(share)
            }
            let isMultiFileShare = LinkKind.baiduShareURL(link) != nil
                || LinkKind.quarkShareURL(link) != nil
                || LinkKind.alipanShareURL(link) != nil
            return isMultiFileShare || !items.contains { $0.linkKey == Self.linkKey(link) }
        }
    }

    func markSeen(_ links: [String]) { links.forEach { seenClipboard.insert($0) } }

    static var douyinBrowserHelp: String {
        L("在浏览器打开抖音视频，网页提示时登录，再点扩展里的「下载这个视频」。")
    }

    private func showDouyinBrowserNotice(_ links: [String]) {
        let message = Self.douyinBrowserHelp
        noticeAction = NoticeAction(title: L("在浏览器打开"), forText: message, run: {
            Self.openDouyinLinks(links)
        }, keepVisible: true)
        notice = message
    }

    /// 单条直接打开；多条交给浏览器批次选择，仍不创建下载任务。
    static func openDouyinLinks(_ links: [String]) {
        DouyinBrowserBatchPanel.shared.present(links)
    }

    /// 剪贴板浮窗点「下载」
    func addFromPopup(_ links: [String]) {
        request(links)
        section = .active
    }

    func acceptClipboard() {
        if let l = clipboardLinks { request(l) }
        clipboardLinks = nil
        section = .active
    }

    // MARK: 完成通知

    nonisolated static let doneCategory = "done"

    /// 通知上带「打开」「在访达中显示」两个按钮（AppDelegate 里处理点击）
    static func registerNotificationActions() {
        let open = UNNotificationAction(identifier: "open", title: L("打开"), options: [])
        let reveal = UNNotificationAction(identifier: "reveal", title: L("在访达中显示"), options: [])
        UNUserNotificationCenter.current().setNotificationCategories(
            [UNNotificationCategory(identifier: doneCategory, actions: [open, reveal], intentIdentifiers: [])])
    }

    private func didFinish(_ item: Item) {
        CloudPanManager.shared.markTaskFinished(linkKey: item.linkKey)
        if case .thunder = item.source { notice = String(localized: "「\(item.title)」迅雷已下完。\(countRescue())") }
        if let f = item.location ?? item.file { Self.markQuarantine(f, source: item.link) }
        if Prefs.doneSound, !batchChime.contains(item.id) {
            let hold: Bool
            if case .engine = item.source { hold = receiptGate.holdChime(for: item.id) }
            else { hold = false }
            if !hold { Self.playDoneSound() }
        }
        guard Prefs.notify else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let c = UNMutableNotificationContent()
            c.title = L("下载完成")
            c.body = item.title
            c.sound = nil   // 提示音由 App 自己放（不受通知权限影响），这里再响就重了
            c.categoryIdentifier = Self.doneCategory
            var info: [AnyHashable: Any] = ["itemID": item.id]
            if let f = item.file { info["path"] = f.path }
            c.userInfo = info
            center.add(UNNotificationRequest(identifier: item.id, content: c, trigger: nil))
        }
    }

    private func notifyExportDone(file: URL) {
        guard Prefs.notify, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let c = UNMutableNotificationContent()
            c.title = L("带字幕视频已导出")
            c.body = file.lastPathComponent
            c.sound = nil
            c.categoryIdentifier = Self.doneCategory
            c.userInfo = ["path": file.path]
            center.add(UNNotificationRequest(identifier: "export-" + UUID().uuidString, content: c, trigger: nil))
        }
    }

    private func notifySubtitleDone(title: String, itemID: String? = nil, path: String? = nil) {
        guard Prefs.notify, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let c = UNMutableNotificationContent()
            c.title = L("字幕翻译完成")
            c.body = title
            c.sound = nil
            c.categoryIdentifier = Self.doneCategory
            var info: [AnyHashable: Any] = [:]
            if let itemID { info["itemID"] = itemID }
            if let path { info["path"] = path }
            c.userInfo = info
            center.add(UNNotificationRequest(identifier: "subtitle-" + UUID().uuidString, content: c, trigger: nil))
        }
    }

    /// 下载完成提示音；同一秒内多个任务完成只响一次。
    private static var lastSound = Date.distantPast
    private static let doneSound = Bundle.main.url(forResource: "done", withExtension: "wav").flatMap { NSSound(contentsOf: $0, byReference: true) }
    private static func playDoneSound() {
        guard Date().timeIntervalSince(lastSound) > 1, let s = doneSound else { return }
        lastSound = Date()
        s.stop(); s.play()
    }

    private static var lastProcessingSound = Date.distantPast
    private static let processingSound = Bundle.main.url(forResource: "subtitle-done", withExtension: "wav").flatMap { NSSound(contentsOf: $0, byReference: true) }

    private static func playProcessingSound() {
        guard Prefs.processingSound, Date().timeIntervalSince(lastProcessingSound) > 1,
              let sound = processingSound else { return }
        let delay = max(0, (doneSound?.duration ?? 0) - Date().timeIntervalSince(lastSound))
        lastProcessingSound = Date().addingTimeInterval(delay)
        if delay == 0 {
            sound.play()
        } else {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                if Prefs.processingSound { sound.play() }
            }
        }
    }

    /// 跟浏览器一样给下载的文件打上「来自互联网」标记（com.apple.quarantine），下来的 App / 安装包打开时照常经过系统安全检查。
    /// 文件夹（BT）里逐个标，.app 只标包本身
    static func markQuarantine(_ url: URL, source: String) {
        var props: [String: Any] = [kLSQuarantineAgentNameKey as String: L("闪电全能下载"),
                                    kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        if source.lowercased().hasPrefix("http"), let u = URL(string: source) { props[kLSQuarantineDataURLKey as String] = u }
        func mark(_ f: URL) {
            var f = f
            var v = URLResourceValues(); v.quarantineProperties = props
            try? f.setResourceValues(v)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        mark(url)
        guard isDir.boolValue, url.pathExtension != "app",
              let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return }
        for case let f as URL in e {
            if f.pathExtension == "app" { e.skipDescendants() }
            mark(f)
        }
    }

    // MARK: 视频站记录

    private func handleWeChatShares(in links: [String]) -> [String] {
        let shares = links.filter(LinkKind.isWeChatChannelShare)
        if let share = shares.first {
            seenClipboard.insert(share)
            requestWeChatDownload(share)
            if shares.count > 1 { notice = L("视频号链接请逐个下载") }
        }
        return links.filter { !LinkKind.isWeChatChannelShare($0) }
    }

    private func existingWeChatItem(_ share: String) -> Item? {
        guard let job = videoJobs.first(where: {
            $0.state != .failed && WeChatHandoff.canonicalShare($0.url) == share
        }) else { return nil }
        return items.first { $0.source == .video(job.id) }
    }

    private func requestWeChatDownload(_ raw: String) {
        guard let share = WeChatHandoff.canonicalShare(raw) else {
            notice = L("视频号分享链接无效")
            return
        }
        if let existing = existingWeChatItem(share) {
            presentActiveWindow()
            reveal(existing: existing)
            return
        }
        guard weChatParsingShares.insert(share).inserted else { return }
        noticeAction = nil

        let openLogin: () -> Void = { [weak self] in
            guard let self else { return }
            self.notice = L("请登录一次腾讯元宝，之后视频号将直接静默下载")
            YuanbaoLoginPanel.shared.present(share: share, onSuccess: { [weak self] playable, title in
                guard let self else { return }
                self.weChatParsingShares.remove(share)
                self.notice = nil
                self.noticeAction = nil
                self.startWeChat(share: share, playable: playable, title: title)
            }, onCancel: { [weak self] in
                guard let self else { return }
                self.weChatParsingShares.remove(share)
                self.showWeChatRetry(share, message: L("登录后即可直接下载视频号"), showWindow: false)
            })
        }

        notice = L("正在解析视频号…")
        Task { [weak self] in
            let hadAuth = YuanbaoSession.shared.hasAuthenticatedSession
            if !YuanbaoSession.shared.hasSession {
                _ = await YuanbaoSession.shared.bootstrapGuestSession()
            }
            guard let self else { return }
            guard YuanbaoSession.shared.hasSession else {
                openLogin()
                return
            }
            let result = await YuanbaoSession.shared.parse(share: share)
            switch result {
            case .parsed(let playable, let title):
                self.weChatParsingShares.remove(share)
                self.notice = nil
                self.noticeAction = nil
                self.startWeChat(share: share, playable: playable, title: title)
            case .needsLogin:
                YuanbaoSession.shared.clear()
                openLogin()
            case .failed:
                if !hadAuth {
                    YuanbaoSession.shared.clear()
                    openLogin()
                } else {
                    self.weChatParsingShares.remove(share)
                    self.showWeChatRetry(share, message: L("腾讯元宝暂时未能解析此视频，可继续下载重试。"), showWindow: true)
                }
            }
        }
    }

    private func weChatBrowserUnavailable(_ ticket: UUID) {
        guard let share = weChatHandoff.abandonWaiting(ticket) else { return }
        showWeChatRetry(share, message: L("未连接到闪电完整版扩展。请在 Edge 或 Chrome 启用或重新加载扩展。"), showWindow: true)
    }

    private func showWeChatRetry(_ share: String, message: String, showWindow: Bool) {
        noticeAction = NoticeAction(title: L("继续下载视频号"), forText: message, run: { [weak self] in
            self?.requestWeChatDownload(share)
        }, keepVisible: true)
        notice = message
        if showWindow { presentActiveWindow() }
    }

    func claimWeChatHandoff(_ ticket: UUID) -> String? {
        guard let share = weChatHandoff.claim(ticket) else { return nil }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(35))
            guard let self, let expired = self.weChatHandoff.expiredParsing(ticket) else { return }
            self.showWeChatRetry(expired, message: L("视频号解析超时，可继续下载重试。"), showWindow: true)
        }
        return share
    }

    func retryWeChatHandoff(_ ticket: UUID, needsLogin: Bool) -> Bool {
        guard let share = weChatHandoff.allowRetry(ticket) else { return false }
        let message = needsLogin
            ? L("请登录腾讯元宝，再点击「继续下载视频号」。")
            : L("腾讯元宝暂时未能解析此视频，可继续下载重试。")
        showWeChatRetry(share, message: message, showWindow: false)
        return true
    }

    func acceptWeChatHandoff(_ ticket: UUID, share: String, playable: String, title: String) -> Bool {
        guard permitsTrackedVideoDownload(), weChatHandoff.complete(ticket, share: share) else { return false }
        notice = nil
        noticeAction = nil
        startWeChat(share: share, playable: playable, title: title)
        return true
    }

    func startWeChat(share: String, playable: String, title: String) {
        guard permitsTrackedVideoDownload(), let share = WeChatHandoff.canonicalShare(share) else { return }
        if let existing = existingWeChatItem(share) {
            reveal(existing: existing); return
        }
        let priorJobs = videoJobs
        if let index = videoJobs.firstIndex(where: { $0.state == .failed && WeChatHandoff.canonicalShare($0.url) == share }) {
            videoJobs.remove(at: index)
        }
        var job = VideoJob(url: share, title: title.isEmpty ? L("微信视频号") : title, site: "微信视频号")
        job.stage = .preparing
        videoJobs.append(job)
        guard saveVideos() else { videoJobs = priorJobs; return }
        rebuild(); selectedID = job.id.uuidString
        presentActiveWindow()
        let initial = job
        weChatTasks[job.id] = Task { [weak self] in
            var result = initial
            do {
                let file = try await WeChatChannels.download(playable: playable, title: initial.title, directory: Folders.videos) { [weak self] prog in
                    Task { @MainActor [weak self] in
                        guard let self, let idx = self.videoJobs.firstIndex(where: { $0.id == initial.id }),
                              self.videoJobs[idx].state == .running else { return }
                        var live = self.videoJobs[idx]
                        if let t = prog.title, !t.isEmpty { live.title = t }
                        if let thumb = prog.thumbnailURL, !thumb.isEmpty { live.thumbnailURL = thumb }
                        live.stage = .video
                        live.downloaded = prog.downloaded
                        live.total = prog.total
                        live.progress = prog.total > 0 ? min(1, Double(prog.downloaded) / Double(prog.total)) : nil
                        live.speed = prog.speed
                        self.updateVideo(live)
                    }
                }
                if let existingThumb = self?.videoJobs.first(where: { $0.id == initial.id })?.thumbnailURL {
                    result.thumbnailURL = existingThumb
                }
                result.filePath = file.path; result.state = .done; result.stage = nil; result.speed = 0; result.progress = 1
                let resolvedName = file.deletingPathExtension().lastPathComponent
                if !resolvedName.isEmpty { result.title = resolvedName }
                result.total = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
                result.downloaded = result.total
            } catch {
                result.state = .failed
                result.speed = 0
                result.error = (error as? WeChatChannels.Failure)?.localizedDescription ?? L("视频下载失败，请重试")
            }
            self?.weChatTasks.removeValue(forKey: initial.id)
            self?.updateVideo(result)
        }
    }

    private func updateVideo(_ job: VideoJob, announcesSubtitleResult: Bool = true) {
        guard let i = videoJobs.firstIndex(where: { $0.id == job.id }) else { return }
        let previous = videoJobs[i]
        if job.state == .running && previous.state != .running { return }
        if job.subtitleProcessing == true, previous.subtitleResultStatus != nil { return }
        let subtitleProgress = job.subtitleProcessing == true && previous.subtitleProcessing == true
        let inBatch = batchChime.contains(job.id.uuidString)
        videoJobs[i] = Diagnostics.Context.recording(job, after: previous)
        if job.state != .running && !subtitleProgress { saveVideos() }
        rebuild()
        if Self.completedFacebookTransfer(previous: previous, current: job),
           FileManager.default.fileExists(atPath: job.filePath ?? "") {
            showNotice(L("Facebook 视频已完成 · 100%"), kind: .success, transferComplete: true)
        }
        guard announcesSubtitleResult, !subtitleProgress, let summary = job.subtitleNotice,
              summary != previous.subtitleNotice || job.subtitleResultStatus != previous.subtitleResultStatus else { return }
        if let status = job.subtitleResultStatus {
            showSubtitleResult(summary, status: status,
                               playsTranslationSound: !inBatch && job.subtitleDidTranslate == true,
                               notifyTitle: job.title,
                               notifyItemID: job.id.uuidString,
                               notifyPath: job.filePath)
            if let id = mcpSubtitleJobs.first(where: { $0.value.videoID == job.id })?.key {
                showMCPResult(mcpSubtitleStatus(id))
            }
        } else {
            showNotice(summary, kind: job.subtitleProcessing == true ? .progress : nil)
        }
    }

    private func loadVideos() {
        let list: [VideoJob]
        do { list = try videoRecordFile.load(VideoJob.self) }
        catch { showVideoRecordReadError(); return }
        // 上次没下完的进程已经不在了，标成失败让用户重试
        videoJobs = list.map { saved in
            var job = saved
            if job.state == .running {
                job.state = .failed
                job.error = L("上次未完成")
                job.speed = 0
            }
            if job.subtitleProcessing == true {
                job.subtitleProcessing = nil
                job.subtitleNotice = L("字幕处理未完成，可右键重试")
                job.subtitleResultStatus = nil
            }
            return job
        }
        Diagnostics.Context.prune(&videoJobs)
        // 仅检查实际记录过视频任务的目录，避免启动时主动扫描默认下载目录触发系统文件夹访问授权弹窗。
        let activeIDs = Set(videoJobs.filter { $0.state != .done }.map(\.id))
        let candidateDirs = videoJobs.compactMap { $0.outputDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } }
        if !candidateDirs.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                VideoSiteRunner.pruneOrphanTempDirectories(in: candidateDirs, keeping: activeIDs)
            }
        }
    }

    @discardableResult private func saveVideos() -> Bool {
        Diagnostics.Context.prune(&videoJobs)
        guard (try? videoRecordFile.save(videoJobs)) == true else {
            notice = L("视频任务记录无法保存，已保留原文件。")
            return false
        }
        return true
    }

    private func showVideoRecordReadError() {
        showNotice(L("无法读取视频下载记录，原记录已保留。普通下载不受影响。"), kind: .warning)
    }

    private func permitsTrackedVideoDownload() -> Bool {
        guard videoRecordFile.canWrite else { showVideoRecordReadError(); return false }
        return true
    }

    func retry(_ item: Item) {
        if let url = LinkKind.douyinBrowserURL(item.link) { NSWorkspace.shared.open(url); return }
        if LinkKind.baiduShareURL(item.link) != nil || LinkKind.quarkShareURL(item.link) != nil || LinkKind.alipanShareURL(item.link) != nil {
            request([item.link]); return
        }
        switch item.source {
        case .archive(let id): archives.resume(id)
        case .baidu(let id): baiduDownloads.retry(id)
        case .video(let id):
            // 原地重新开始；先删再 add 会被去重挡掉，任务直接消失
            guard let original = videoJobs.first(where: { $0.id == id }),
                  original.state != .running, original.subtitleProcessing != true else { return }
            if LinkKind.isWeChatChannelShare(original.url) { requestWeChatDownload(original.url); return }
            let config = SubtitlePolishConfig.current
            var confirmedAI = false
            if original.options?.subtitleMode?.isAI == true {
                let ask = NSAlert()
                ask.messageText = L("重试时如何处理字幕？")
                ask.informativeText = config.isConfiguredForAI
                    ? config.menuServiceLabel + " · " + config.usageNotice
                    : L("当前 AI 服务未配置。可以先下载，稍后再翻译。")
                ask.addButton(withTitle: original.options?.subtitles == true ? L("仅下载原字幕") : L("仅下载媒体"))
                if config.isConfiguredForAI { ask.addButton(withTitle: L("继续 AI 翻译") + " · " + config.menuServiceLabel) }
                ask.addButton(withTitle: L("取消")).keyEquivalent = "\u{1b}"
                let response = ask.runModal()
                if response == .alertSecondButtonReturn, config.isConfiguredForAI { confirmedAI = true }
                else if response != .alertFirstButtonReturn { return }
            }
            // Re-find by ID after the modal run loop; never start a row that was removed in the meantime.
            guard let i = videoJobs.firstIndex(where: { $0.id == id && $0.state != .running }) else { return }
            var job = original
            job.options = original.options?.forRetry(confirmedAI: confirmedAI)
            job.state = .running; job.error = nil
            job.downloaded = 0; job.total = 0; job.speed = 0
            job.subtitleNotice = nil; job.subtitleResultStatus = nil; job.subtitleDidTranslate = nil
            let dir = job.outputDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Folders.videos
            videoJobs[i] = job
            guard saveVideos() else { videoJobs[i] = original; return }
            var retryConfig = config
            if retryConfig.usesLocalEndpoint {
                retryConfig.allowsDeepSeekSubtitleReview = false
                retryConfig.verifiesPublicSubtitleTerms = false
            }
            enqueueVideo(job, into: dir, headers: [:], config: retryConfig)
            rebuild()
        case .engine(let id):
            mirrorExhausted.remove(id)
            togglePause(item)
        case .thunder(let id):
            // 迅雷里任务被删了：重新交一次，别让这条一直停在「失败」
            resubmitToThunder(id)
        case .pending, .cloud: break
        }
    }

    private func checkMirrorFallback(_ tasks: [EngineTask]) {
        for t in tasks where t.status == "error" {
            let currentURL = t.meta.req.url
            let origURL = GitHubMirror.original(currentURL)
            guard GitHubMirror.isSupported(origURL),
                  !mirrorSwitching.contains(t.id),
                  !mirrorExhausted.contains(t.id) else { continue }
            var tried = mirrorTried[t.id] ?? []
            tried.insert(currentURL)
            // 最多自动换站 GitHubMirror.maxSwitches 次（初始 1 次 + 最多换 3 次）
            guard tried.count <= GitHubMirror.maxSwitches else {
                mirrorExhausted.insert(t.id)
                continue
            }
            mirrorTried[t.id] = tried
            mirrorSwitching.insert(t.id)
            let wantSize = t.meta.res?.size ?? 0
            let origHeaders = mirrorOriginalHeaders[t.id] ?? [:]
            let taskID = t.id
            Task {
                defer { mirrorSwitching.remove(taskID) }
                guard let nextURL = await GitHubMirror.pick(original: origURL, headers: origHeaders, skip: tried, wantSize: wantSize) else {
                    mirrorExhausted.insert(taskID)
                    return
                }
                mirrorTried[taskID, default: []].insert(nextURL)
                let nextHeaders = GitHubMirror.split(nextURL) != nil ? GitHubMirror.mirrorHeaders(origHeaders) : origHeaders
                do {
                    try await host.client.patchRequest(id: taskID, url: nextURL, headers: nextHeaders)
                    try await host.client.resume(taskID)
                    notice = L("已切换加速站继续下载")
                    await poll()
                } catch {
                    mirrorExhausted.insert(taskID)
                }
            }
        }
    }

    // MARK: 映射

    static func item(from t: EngineTask) -> Item {
        let rawURL = t.meta.req.url
        let url = GitHubMirror.original(rawURL)
        let dir = URL(fileURLWithPath: t.meta.opts?.path ?? Folders.downloads.path)
        let files = t.meta.res?.files ?? []
        let selected = (t.meta.opts?.selectFiles?.isEmpty == false ? t.meta.opts!.selectFiles! : Array(files.indices)).filter { $0 < files.count }
        let total = selected.isEmpty ? (t.meta.res?.size ?? 0) : selected.reduce(Int64(0)) { $0 + files[$1].size }
        let resName = t.meta.res?.name ?? ""

        // 主文件：选中文件里最大的那个
        var main: URL?
        if let idx = selected.max(by: { files[$0].size < files[$1].size }) {
            let f = files[idx]
            let rel = [f.path ?? "", f.name].filter { !$0.isEmpty }.joined(separator: "/")
            let candidates = EngineFilePaths.candidates(directory: dir, responseName: resName, relativeFile: rel,
                                                        overrideName: t.meta.opts?.name, singleHTTP: files.count == 1 && ["http", "https"].contains(URL(string: url)?.scheme?.lowercased() ?? ""))
            let renamedHTTP = files.count == 1 && ["http", "https"].contains(URL(string: url)?.scheme?.lowercased() ?? "") && !(t.meta.opts?.name ?? "").isEmpty
            main = candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? (files.count > 1 || renamedHTTP ? candidates[0] : candidates.last)
        } else if !resName.isEmpty { main = dir.appendingPathComponent(resName) }
        let location = files.count > 1 && !resName.isEmpty ? dir.appendingPathComponent(resName) : main

        let lower = url.lowercased()
        let host = URL(string: url)?.host?.lowercased() ?? ""
        let pan = lower.hasPrefix("http") ? panHosts.first { host.contains($0.0) }?.1 : nil
        let origin: String = host.hasSuffix("mypikpak.com") || host.contains("pikpak") ? "PikPak 云盘"
            : lower.hasPrefix("magnet:") ? "磁力" : lower.hasPrefix("data:") ? "种子文件"
            : lower.hasPrefix("ed2k:") ? "ed2k" : pan ?? host
        let category = MediaLibraryCategory.fromFile(main: main?.lastPathComponent,
            labels: [t.name, resName.isEmpty ? nil : resName].compactMap { $0 }, hostedOnCloud: pan != nil || origin == "PikPak 云盘")

        let status: Item.Status = switch t.status {
        case "running": .running
        case "pause": .paused
        case "done": .done
        case "error": .failed(t.isConnectionFailure && LocalProxy.isOverseas(url) ? L("连不上服务器，可能需要科学上网") : t.failureText)
        default: .waiting
        }
        let created = ISO8601DateFormatter.flexible.date(from: t.createdAt ?? "") ?? .distantPast
        let rawTitle = t.name?.isEmpty == false ? t.name! : resName.isEmpty ? displayName(url) : resName
        // 片名整理只给电影；普通文件保留原文件名（整理会把 . _ 换成空格、去掉后缀）
        // HTTP responses can acquire an empty resource hash once the engine resolves them.
        // Preserve the URL identity that the browser receipt was issued for.
        let torrentHash = t.protocol == "bt" ? t.meta.res?.hash : nil
        let identity = if !lower.hasPrefix("magnet:"), let torrentHash, !torrentHash.isEmpty {
            "btih:" + torrentHash
        } else {
            url
        }
        var it = Item(id: t.id, source: .engine(t.id), title: category == .movie ? PrettyTitle.clean(rawTitle) : rawTitle, rawTitle: rawTitle,
                    origin: origin, category: category, status: status, downloaded: min(t.progress.downloaded, max(total, t.progress.downloaded)),
                    total: total, speed: status == .running ? t.progress.speed : 0, file: main, createdAt: created, thumbRemote: nil,
                    linkKey: linkKey(identity),
                    location: location)
        it.checking = t.shandianVerification == "checking"
        it.verificationFailed = t.shandianVerification == "failed"
        it.verificationFinished = t.shandianVerification == "complete"
        if it.checking || it.verificationFailed { it.speed = 0 }
        // 迅雷只认磁力和网页链接；本地种子交给内核时是 data: 地址，交不了
        if lower.hasPrefix("magnet:") || lower.hasPrefix("http") { it.link = url }
        return it
    }

    private static func item(from j: CloudJob) -> Item {
        var it = Item(id: j.id, source: .cloud(j.id), title: j.title, rawTitle: j.title, origin: "PikPak 中转 · 云端下载", category: .cloud,
                      status: .running, downloaded: Int64(Double(j.total) * Double(j.progress) / 100), total: j.total, speed: 0,
                      file: nil, createdAt: j.createdAt, thumbRemote: nil, linkKey: linkKey(j.link), location: nil)
        it.link = j.link
        it.cloudProgress = j.progress
        it.cloudStalled = Self.isCloudStalled(progress: j.progress, lastProgressAt: j.lastProgressAt ?? j.createdAt)
        it.cloudSuspiciousFake = Self.isSuspiciousFakeMovieExe(j.title)
        return it
    }

    private static func item(from j: ThunderJob) -> Item {
        let folder = j.folder.map(URL.init(fileURLWithPath:))
        // 迅雷里这条出了状况（被删掉 / 根本没建成）：标签上写短词，整句说明放悬停提示里，别在行里重复两遍
        let gone: ThunderGone? = j.goneAt == nil ? nil : (j.neverStarted == true ? .cancelled : .deleted)
        // 迅雷 `.js` 里记的大小最准；没有就退回种子解析值、再退回文件占用（占用含 4K 对齐，会略大）
        let total = max(j.verifiedTotal ?? 0, j.dlSize ?? 0, j.total)
        let diskEstimate = !j.done && j.folder != nil && j.written == nil && j.bytes > (j.checked ?? 0) + (1 << 20)
        var got = diskEstimate ? j.bytes : max(j.checked ?? 0, j.written ?? 0)
        if total > 0 { got = min(got, total) }
        if j.done { got = total }
        let main = ThunderBridge.mainFile(j)
        let category = MediaLibraryCategory.fromThunder(main: main?.lastPathComponent, name: j.name,
            folder: folder?.lastPathComponent, title: j.title, done: j.done)
        var it = Item(id: j.id, source: .thunder(j.id), title: j.title, rawTitle: j.title, origin: "迅雷", category: category,
                      status: j.done ? .done : (gone != nil ? .failed("") : .running),
                      downloaded: got, total: total,
                      speed: j.done ? 0 : j.speed, file: main, createdAt: j.createdAt, thumbRemote: nil,
                      linkKey: linkKey(j.link), location: folder)
        it.link = j.link
        it.thunderHasOriginal = j.sourceEngineID != nil || j.sourcePending != nil
        it.thunderDiskEstimate = diskEstimate
        it.thunderLocated = j.folder != nil
        it.thunderGone = gone
        return it
    }

    static func item(from j: VideoJob) -> Item {
        item(from: j, facebookTitles: [:])
    }

    private static func item(from j: VideoJob, facebookTitles: [String: String]) -> Item {
        let status: Item.Status = switch j.state {
        case .running: .running
        case .done: .done
        case .failed:
            // 历史版本把多个原因合成了“换代理”，只修正显示，不推测真实原因或改写旧记录。
            if j.site == "YouTube", let error = j.error, VideoRestriction.match(error) == .verification {
                .failed(VideoRestriction.verification.message)
            } else {
                .failed(j.error ?? L("下载失败"))
            }
        }
        // Earlier versions could associate unrelated records with the same "Facebook.mp4".
        // Leave those records/files alone, but do not let them suppress a verified new download.
        let videoLinkKey: String
        if j.state == .done, j.site == "Facebook", let id = LinkKind.facebookVideoID(j.url) {
            let stem = j.filePath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? ""
            videoLinkKey = VideoSmartNamer.facebookFileMatches(stem, id: id) ? linkKey(j.url) : "facebook-unverified:" + j.id.uuidString
        } else {
            videoLinkKey = linkKey(j.url)
        }
        let displayTitle = j.site == "Facebook"
            ? VideoSmartNamer.facebookListTitle(j, verifiedTitles: facebookTitles)
            : j.title != j.url ? j.title : j.state == .running ? L("正在读取视频信息") : displayName(j.url)
        var it = Item(id: j.id.uuidString, source: .video(j.id), title: displayTitle, rawTitle: j.title,
                    origin: j.site, category: MediaLibraryCategory.screenWork(j.title) && j.options?.audioOnly != true ? .movie : .video,
                    status: status, downloaded: j.downloaded, total: j.total, speed: j.speed,
                    file: j.filePath.map { URL(fileURLWithPath: $0) }, createdAt: j.createdAt, thumbRemote: j.thumbnailURL,
                    linkKey: videoLinkKey, subtitleNotice: j.subtitleNotice.map(SubtitleExportCaution.compactDisplay), subtitleResultStatus: j.subtitleResultStatus, videoStage: j.state == .running ? (j.stage ?? .preparing) : nil,
                    mediaItemIndex: j.mediaItemIndex, mediaItemCount: j.mediaItemCount,
                    isLive: j.isLive == true, progressOverride: j.progress)
        if j.state == .failed { it.failureContext = j.failureContext }
        it.link = j.url
        it.isAudioOnly = j.options?.audioOnly == true
        if j.state == .done, j.subtitleProcessing == true {
            let label = j.stage == .transcribing ? L("正在转写语音") : L("正在翻译字幕")
            it.localProcessing = Item.LocalProcessing(label: label, detail: j.subtitleNotice, progress: max(0.05, min(0.99, j.progress ?? 0.05)), isTranscribing: j.stage == .transcribing)
        }
        return it
    }

    nonisolated static func completedFacebookTransfer(previous: VideoJob, current: VideoJob) -> Bool {
        previous.id == current.id && previous.state == .running && current.state == .done
            && current.site == "Facebook" && current.filePath != nil
    }

    /// 磁力按 hash 去重，Facebook、YouTube 单条视频按编号去重。YouTube 编号区分大小写。
    /// 豆瓣预告片按编号去重：带不带 #content、查询参数、末尾斜杠都算同一个。
    static func doubanTrailerID(_ link: String) -> String? {
        guard let url = URL(string: link), url.host?.lowercased() == "movie.douban.com" else { return nil }
        let path = url.path.split(separator: "/")
        guard path.count == 2, path[0].lowercased() == "trailer", !path[1].isEmpty,
              path[1].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return String(path[1])
    }

    static func linkKey(_ link: String) -> String {
        if let id = LinkKind.facebookVideoID(link) { return "facebook-video:" + id }
        if let video = YouTubeVideoLink(link) { return "youtube-video:" + video.id }
        if let id = Self.doubanTrailerID(link) { return "douban-trailer:" + id }
        let l = link.lowercased()
        if let r = l.range(of: "btih:") { return "btih:" + l[r.upperBound...].prefix(40) }
        return l
    }

    static func displayName(_ link: String) -> String {
        if LinkKind.douyinBrowserURL(link) != nil { return L("抖音视频") }
        if YouTubeVideoLink(link) != nil { return L("YouTube 视频") }
        if VideoSiteRunner.siteName(link) == "豆瓣" { return L("豆瓣预告片") }
        // 磁力 dn 里的空格常写成 +（表单编码），URLComponents 不会转
        if let comps = URLComponents(string: link), let dn = comps.queryItems?.first(where: { $0.name == "dn" })?.value, !dn.isEmpty {
            return dn.replacingOccurrences(of: "+", with: " ")
        }
        if link.lowercased().hasSuffix(".torrent") { return (link as NSString).lastPathComponent.replacingOccurrences(of: ".torrent", with: "") }
        if let tweetID = LinkKind.xStatusID(link) {
            if let cached = VideoSiteRunner.cachedXTitle(for: tweetID), !cached.isEmpty { return cached }
            if let handle = LinkKind.xHandle(link) { return "X 视频 · @\(handle)" }
            return "X 视频"
        }
        if LinkKind.of(link) == .videoSite {
            switch VideoSiteRunner.siteName(link) {
            case "Vimeo": return L("Vimeo 视频")
            case "新片场": return L("新片场视频")
            case "B 站": return L("B 站视频")
            case "抖音": return L("抖音视频")
            case "小红书": return L("小红书视频")
            case "快手": return L("快手视频")
            case "微博": return L("微博视频")
            case "西瓜视频": return L("西瓜视频")
            case "Facebook": return L("Facebook 视频")
            case "Instagram": return L("Instagram 视频")
            default: break
            }
        }
        if let url = URL(string: link) {
            let last = (url.lastPathComponent.removingPercentEncoding ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !last.isEmpty && last != "/" { return last }
            if let host = url.host, !host.isEmpty { return host }
        }
        return link
    }

    /// 取回网页上的种子文件；海外站点走代理（常被墙），国内站直连
    static func fetchTorrent(_ link: String) async -> Data? {
        guard let u = URL(string: link) else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary(for: link)
        cfg.timeoutIntervalForRequest = 30
        guard let (data, resp) = try? await URLSession(configuration: cfg).data(from: u),
              (resp as? HTTPURLResponse)?.statusCode == 200, data.first == UInt8(ascii: "d") else { return nil }  // 种子是 bencode 字典，以 d 开头
        return data
    }

    static func torrentDataURL(_ path: String) -> String? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return "data:application/x-bittorrent;base64," + d.base64EncodedString()
    }

    /// 判断视频文件是否位于字幕独立子文件夹内（父目录名与视频文件去扩展名一致，且不是下载根目录）；
    /// 若是，移到废纸篓时整夹移走，避免残留装满 .srt 的空壳目录。
    nonisolated static func videoTrashTarget(for videoURL: URL, rootDownloadDir: URL = Folders.videos) -> URL {
        let parent = videoURL.deletingLastPathComponent().standardizedFileURL
        let root = rootDownloadDir.standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let videoStem = videoURL.deletingPathExtension().lastPathComponent
        guard !videoStem.isEmpty,
              parent.lastPathComponent == videoStem,
              parent.path != root.path,
              parent.path != home.path,
              parent.pathComponents.count > 2 else {
            return videoURL
        }
        return parent
    }

}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let flexible: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// 单文件 HTTP 任务可由用户指定文件名，磁盘上的名字以下载选项为准。
enum EngineFilePaths {
    static func candidates(directory: URL, responseName: String, relativeFile: String, overrideName: String?, singleHTTP: Bool) -> [URL] {
        var paths = [directory.appendingPathComponent(responseName).appendingPathComponent(relativeFile),
                     directory.appendingPathComponent(relativeFile)]
        if singleHTTP, let name = overrideName, !name.isEmpty {
            paths.insert(directory.appendingPathComponent(name), at: 0)
        }
        return paths
    }
}

@MainActor
extension DownloadStore {
    private func mcpSubtitleReadiness(_ config: SubtitlePolishConfig) async -> MCPSubtitleReply {
        if config.isConfiguredForAI && config.provider == .ollama {
            let probe = await OllamaModelManager.fetchInstalledModels()
            return MCPSubtitlePolicy.configState(config, localModels: probe.reachable ? probe.models : nil)
        }
        return MCPSubtitlePolicy.configState(config)
    }

    func handleMCPSubtitles(_ request: MCPSubtitleRequest, config configured: SubtitlePolishConfig = .current) async -> MCPSubtitleReply {
        switch request.action {
        case "setup":
            if request.url != nil || request.file != nil || request.id != nil { return .init(status: "invalid") }
            SettingsNavigation.shared.open(.subtitles)
            return .init(status: "settings_opened", settings: MCPSubtitlePolicy.settings)
        case "check":
            return await mcpSubtitleReadiness(configured)
        case "list":
            let summaries = videoJobs.suffix(30).reversed().map { job in
                MCPVideoSummary(id: job.id, title: job.title, videoStatus: job.state.rawValue,
                                stage: job.stage?.rawValue, progress: job.progress,
                                subtitleStatus: job.subtitleProcessing == true ? "running" : job.subtitleResultStatus?.rawValue,
                                message: job.error ?? job.subtitleNotice)
            }
            return .init(status: "ok", videos: summaries)
        case "status":
            guard let id = request.id else { return .init(status: "invalid", message: "缺少任务编号。") }
            return mcpSubtitleStatus(id)
        case "translate":
            break
        default:
            return .init(status: "invalid", message: "不支持的字幕操作。")
        }

        guard let id = request.id, (request.url == nil) != (request.file == nil) else {
            return .init(status: "invalid", message: "请选择一个视频链接或本机视频文件。")
        }
        let input = request.url ?? request.file ?? ""
        if let existing = mcpSubtitleJobs[id] {
            return existing.input == input ? mcpSubtitleStatus(id)
                : .init(status: "conflict", message: "任务编号已用于另一条请求。")
        }
        var config = configured
        let readiness = await mcpSubtitleReadiness(config)
        guard readiness.status == "configured" else { return readiness }
        if let existing = mcpSubtitleJobs[id] {
            return existing.input == input ? mcpSubtitleStatus(id)
                : .init(status: "conflict", message: "任务编号已用于另一条请求。")
        }
        config.bilingual = true

        let local: URL
        if let raw = request.file {
            guard let videoURL = MCPSubtitlePolicy.localVideo(raw) else {
                return .init(status: "invalid", message: "找不到可读取的本机视频。请提供视频的完整路径。")
            }
            local = videoURL
        } else if let raw = request.url, let link = MCPSubtitlePolicy.videoLink(raw) {
            let key = Self.linkKey(link)
            if let existing = videoJobs.last(where: { Self.linkKey($0.url) == key }), existing.state != .failed {
                if existing.subtitleProcessing == true || (existing.state == .running && existing.options?.subtitleMode == .translate) {
                    if let receipt = mcpSubtitleJobs.first(where: { $0.value.videoID == existing.id })?.key {
                        return mcpSubtitleStatus(receipt)
                    }
                    mcpSubtitleJobs[id] = .init(input: input, videoID: existing.id)
                    return mcpSubtitleStatus(id)
                }
                if existing.state == .running {
                    return .init(status: "waiting_for_video", message: "这个视频正在下载。下载完成后可直接翻译，不会重复下载。")
                }
                guard let path = existing.filePath, let videoURL = MCPSubtitlePolicy.localVideo(path) else {
                    return .init(status: "file_missing", message: "已有下载记录，但视频文件已不可用。请重新下载后再翻译。")
                }
                local = videoURL
            } else {
                if LinkKind.douyinBrowserURL(link) != nil {
                    return .init(status: "browser_required", message: Self.douyinBrowserHelp + L(" 下载后可提供本机文件继续翻译。"))
                }
                var opts = VideoOptions.current
                opts.audioOnly = false
                opts.subtitles = true
                opts.subtitleMode = .translate
                opts.transcribeForBilingual = SubtitleTranscriber.configuredTools != nil
                let sourceID = UUID()
                start(link: link, showWindow: false, videoOptions: opts, subtitleConfig: config,
                      forceNew: videoJobs.contains { Self.linkKey($0.url) == key && $0.state == .failed }, mcpVideoID: sourceID)
                guard videoJobs.contains(where: { $0.id == sourceID }) else {
                    return .init(status: "not_accepted", message: "闪电没有创建视频任务。请检查是否有其他任务正在处理该链接。")
                }
                mcpSubtitleJobs[id] = .init(input: input, videoID: sourceID)
                return mcpSubtitleStatus(id)
            }
        } else {
            return .init(status: "invalid", message: "请提供闪电支持的视频网站链接，或已下载视频的完整路径。")
        }

        if let existing = mcpSubtitleJobs.first(where: { $0.value.localVideo == local && $0.value.localResult == nil })?.key {
            return mcpSubtitleStatus(existing)
        }
        if localProcessingByPath[local.path] != nil || videoJobs.contains(where: { $0.filePath == local.path && $0.subtitleProcessing == true }) {
            return .init(status: "already_processing", message: "这个视频的字幕正在处理，不会重复翻译。")
        }
        mcpSubtitleJobs[id] = .init(input: input, localVideo: local)
        polishSubtitles(for: local, mode: .translate, config: config) { [weak self] result in
            guard let self else { return }
            self.mcpSubtitleJobs[id]?.localResult = result
            self.showMCPResult(self.mcpSubtitleStatus(id))
        }
        return mcpSubtitleStatus(id)
    }

    private func mcpSubtitleStatus(_ id: UUID) -> MCPSubtitleReply {
        guard let receipt = mcpSubtitleJobs[id] else {
            return .init(status: "not_found", message: "没找到这条任务回执。若闪电刚重启，请在 App 核对，不要直接重复提交。")
        }
        if let url = receipt.localVideo {
            if let result = receipt.localResult { return MCPSubtitlePolicy.outcome(id: id, video: url.path, result: result) }
            let progress = localProcessingByPath[url.path]
            let stage = progress?.isTranscribing == true ? "transcribing" : "translating"
            return .init(status: "running", id: id, stage: stage, progress: progress?.progress,
                         videoStatus: "done", videoPath: url.path, subtitleStatus: "running", message: progress?.detail)
        }
        guard let job = videoJobs.first(where: { $0.id == receipt.videoID }) else {
            return .init(status: "not_found", id: id, message: "视频任务已不在闪电列表。")
        }
        if job.state == .failed {
            return .init(status: "finished", id: id, videoStatus: "failed", subtitleStatus: "not_started", message: job.error)
        }
        if job.state == .running || job.subtitleProcessing == true {
            return .init(status: "running", id: id, stage: job.stage?.rawValue ?? "preparing",
                         progress: job.progress, videoStatus: job.state == .done ? "done" : "running",
                         videoPath: job.state == .done ? job.filePath : nil,
                         subtitleStatus: job.subtitleProcessing == true ? "running" : "waiting",
                         message: job.subtitleNotice)
        }
        guard let mediaPath = job.filePath, FileManager.default.isReadableFile(atPath: mediaPath) else {
            return .init(status: "finished", id: id, videoStatus: "file_missing", subtitleStatus: "not_produced",
                         message: "闪电没有找到可读取的成品视频。")
        }
        if let state = job.subtitleResultStatus {
            let result = SubtitlePolisher.ProcessingResult(job.subtitleNotice ?? "", state,
                            outputURL: job.subtitleOutputPath.map { URL(fileURLWithPath: $0) })
            return MCPSubtitlePolicy.outcome(id: id, video: job.filePath, result: result)
        }
        return .init(status: "finished", id: id, videoStatus: "done", videoPath: job.filePath,
                     subtitleStatus: "not_produced", message: job.subtitleNotice ?? "视频已下载，未生成双语字幕。")
    }
}
