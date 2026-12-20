import AppKit
import UniformTypeIdentifiers

/// 导出只使用固定字段；不拼接原始错误、引擎日志、任务标题、网址或设备标识。
enum Diagnostics {

    /// 日志里可能带本机路径（含片名）、下载链接和令牌
    static func sanitize(_ text: String, secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "<令牌>")
        }
        let rules: [(String, String)] = [
            (#"magnet:\?[^\s"']+"#, "<磁力链接>"),
            (#"ed2k://[^\s"']+"#, "<ed2k 链接>"),
            (#"data:[a-zA-Z/+.\-]+;base64,[^\s"']+"#, "<种子数据>"),
            (#"(https?://[^/\s"']+)[^\s"']*"#, "$1/…"),
            // 路径可能带空格（盘名、片名），一直删到引号或行尾；宁可多删，不能漏片名
            (#"(?:file://|(?<![\w.])/(?:Users|Volumes|private|tmp)/)[^"'\n]*"#, "<路径>"),
            (#"(?i)(token|authorization|cookie|password|secret)(["']?\s*[:=]\s*["']?)[^\s"',}]+"#, "$1$2<已隐藏>"),
            (#"\b[0-9a-fA-F]{40}\b"#, "<infohash>"),
        ]
        for (pattern, template) in rules {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return result
    }

    static func lastLines(_ text: String, count: Int) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).suffix(count).joined(separator: "\n")
    }

    struct Components: Sendable {
        enum JS: String { case deno = "Deno 可用", node = "Node 可用", missing = "未检测到兼容版本" }
        let downloader: Bool
        var downloaderVersion: String? = nil
        let ffmpeg: Bool
        let js: JS
        var systemProxyEnabled: Bool? = nil

        static func current() -> Self {
            let runtime = MediaRuntime.jsRuntimeArgument
            return Self(downloader: YtDlp.isAvailable,
                        downloaderVersion: YtDlp.displayVersion,
                        ffmpeg: MediaRuntime.ffmpegPath != nil,
                        js: runtime?.hasPrefix("deno:") == true ? .deno : runtime?.hasPrefix("node:") == true ? .node : .missing,
                        systemProxyEnabled: LocalProxy.isSystemProxyEnabled)
        }
    }

    /// 只从有限类别中选一项，未识别的文本绝不回填原错误。
    enum Cause: String, CaseIterable, Sendable {
        case verification = "网站要求验证身份"
        case bot = "下载请求未通过人机验证"
        case login = "网站要求登录"
        case privateVideo = "私密视频"
        case members = "会员专享视频"
        case unavailable = "视频不可用，原因未明"
        case age = "年龄限制"
        case region = "地区限制"
        case permission = "需要登录或观看权限"
        case limited = "请求过于频繁"
        case rejected = "资源拒绝访问"
        case removed = "资源不存在或已失效"
        case protected = "受版权保护的内容"
        case connection = "网络连接中断或超时"
        case missingJS = "缺少兼容的 JavaScript 解析组件"
        case js = "JavaScript 解析失败"
        case ffmpeg = "缺少音视频合并组件"
        case extractor = "视频下载组件不可用"
        case noMedia = "未找到可下载的视频或格式"
        case disk = "存储空间不足"
        case interrupted = "上次下载未完成"
        case unknown = "未识别失败原因"

        /// 支持编号是固定白名单，不拼接 URL、错误原文或任务标识。对外文案可以改，编号不改。
        var code: String {
            switch self {
            case .verification: "VR-01"
            case .bot: "VR-02"
            case .login: "VR-03"
            case .privateVideo: "VR-04"
            case .members: "VR-05"
            case .unavailable: "VR-06"
            case .age: "VR-07"
            case .region: "VR-08"
            case .permission: "VR-09"
            case .limited: "NET-01"
            case .rejected: "NET-02"
            case .removed: "NET-03"
            case .protected: "VR-10"
            case .connection: "NET-04"
            case .missingJS: "TOOL-01"
            case .js: "TOOL-02"
            case .ffmpeg: "TOOL-03"
            case .extractor: "TOOL-04"
            case .noMedia: "MEDIA-01"
            case .disk: "SYS-01"
            case .interrupted: "JOB-01"
            case .unknown: "UNCLASSIFIED"
            }
        }

        static func knownCode(_ code: String?) -> Self? {
            guard let code else { return nil }
            return allCases.first { $0.code == code }
        }

        static func classify(_ message: String) -> Self {
            let text = message.lowercased()
            func any(_ terms: String...) -> Bool { terms.contains(where: text.contains) }
            switch VideoRestriction.match(text) {
            case .age: return .age
            case .privateVideo: return .privateVideo
            case .members: return .members
            case .region: return .region
            case .protected: return .protected
            case .limited: return .limited
            case .bot: return .bot
            case .login: return .login
            case .verification: return .verification
            case nil: break
            }
            if any("拒绝访问", "denied access", "http error 401", "http error 403", "forbidden", "access denied") { return .rejected }
            if any("暂时无法提供这个视频", "video unavailable", "this video is unavailable", "cannot provide this video") { return .unavailable }
            if any("需要登录", "观看权限", "私密", "sign-in", "viewing permission") { return .permission }
            if any("http error 404", "链接已过期", "not found on this server") { return .removed }
            if any("缺少 ffmpeg", "ffmpeg is required", "ffmpeg not found", "ffmpeg is not installed", "ffmpeg not installed") { return .ffmpeg }
            if any("未找到兼容的 youtube 解析组件", "缺少 youtube 解析组件", "no supported javascript runtime",
                   "no compatible youtube javascript runtime") { return .missingJS }
            if any("播放器校验失败", "未能解析 youtube 播放器", "youtube player parsing failed", "youtube player verification failed",
                   "javascript runtime", "challenge solving failed") { return .js }
            if any("视频下载组件不可用", "video download component", "video downloader is unavailable") { return .extractor }
            if any("没有可下载", "未生成可用", "format is not available", "no video formats", "no downloadable video", "no video could be found", "there is no video", "no video for", "did not produce a usable video file", "is not a video", "unsupported url") { return .noMedia }
            if any("空间不足", "no space left", "not enough disk space") { return .disk }
            if any("上次未完成", "previous download was interrupted", "not finished last time") { return .interrupted }
            if YtDlp.isConnectionError(text) || any("连不上", "网络连接", "连接 youtube 失败", "couldn’t connect to youtube", "超时", "timed out", "network connection") { return .connection }
            return .unknown
        }
    }

    // 一些旧下载器把取消也写为 failed。菜单、记录和导出始终使用同一套条件。
    static func isCancellation(_ message: String) -> Bool {
        let text = message.lowercased()
        return text.contains("已取消") || text.contains("用户取消") || text.contains("取消了下载")
            || text.contains("cancelled") || text.contains("canceled")
    }

    static func failureMessage(for item: Item) -> String? {
        guard case .failed(let message) = item.status, item.thunderGone == nil,
              !isCancellation(message) else { return nil }
        return message
    }

    /// “重试”本来就会按需自动准备组件。只有明确缺少可补齐的依赖，才标明会补齐。
    static func canRepair(_ message: String) -> Bool {
        switch Cause.classify(message) {
        case .missingJS, .ffmpeg: true
        default: false
        }
    }

    /// 与原视频任务一起存取，仅增加时刻、上一步与固定原因码；不另存报错、网址或第二套历史。
    struct Context: Codable, Equatable, Sendable {
        let at: Date
        let stage: VideoJob.Stage?
        var code: String? = nil  // 旧记录缺字段照常解码；导出时必须再过白名单。

        static func recording(_ job: VideoJob, after previous: VideoJob, now: Date = Date()) -> VideoJob {
            var updated = job
            guard job.state == .failed, !isCancellation(job.error ?? "") else {
                updated.failureContext = nil
                return updated
            }
            updated.failureContext = previous.state == .running
                ? Context(at: now, stage: previous.stage ?? .preparing, code: Cause.classify(job.error ?? "").code)
                : previous.failureContext
            return updated
        }

        static func prune(_ jobs: inout [VideoJob], now: Date = Date()) {
            let stamped = jobs.indices.filter { jobs[$0].failureContext != nil }
            let recent = stamped.filter { index in
                guard jobs[index].state == .failed, !isCancellation(jobs[index].error ?? ""),
                      let at = jobs[index].failureContext?.at else { return false }
                return (0..<Recent.lifetime).contains(now.timeIntervalSince(at))
            }.sorted { (jobs[$0].failureContext?.at ?? .distantPast) > (jobs[$1].failureContext?.at ?? .distantPast) }
            let keep = Set(recent.prefix(Recent.limit))
            for index in stamped where !keep.contains(index) { jobs[index].failureContext = nil }
        }
    }

    /// 仅从固定白名单提取安全技术特征标签（绝不回填原始错误文本、链接、文件名或账号）。
    static func technicalHint(from message: String) -> String? {
        let lower = message.lowercased()
        if lower.contains("is not a video") { return "所选媒体不是视频（可能是图片或文字帖）" }
        if lower.contains("unsupported url") { return "暂不支持该链接格式" }
        if lower.contains("format is not available") || lower.contains("requested format") { return "无匹配画质格式" }
        if lower.contains("unexpected_eof_while_reading") || lower.contains("eof occurred in violation of protocol") { return "TLS 连接意外中断" }
        if lower.contains("connection reset") { return "连接被对方重置" }
        if lower.contains("proxyerror") || lower.contains("tunnel connection failed") || lower.contains("cannot connect to proxy") { return "代理连接异常" }
        if lower.contains("timed out") || lower.contains("超时") { return "请求超时" }
        if lower.contains("only works when logged-in") || lower.contains("use --cookies") { return "站点要求登录状态" }
        if lower.contains("confirm you're not a bot") || lower.contains("confirm you’re not a bot") { return "触发站点人机验证" }
        if lower.contains("unable to extract") { return "页面结构解析失败" }
        if lower.contains("impersonat") { return "TLS 指纹校验异常" }
        if lower.contains("no space left") || lower.contains("空间不足") { return "磁盘空间不足" }
        if lower.contains("permission denied") || lower.contains("operation not permitted") { return "本地文件权限不足" }
        for code in ["401", "403", "404", "429", "444", "500", "502", "503", "504"] {
            if lower.contains("http error \(code)") || lower.contains("http \(code)") {
                return "HTTP \(code)"
            }
        }
        return nil
    }

    static func cookieSyncStatus(for origin: String) -> String? {
        let siteKey: String? = switch origin {
        case "YouTube": "youtube"
        case "Vimeo": "vimeo"
        case "抖音": "douyin"
        case "小红书": "xhs"
        case "新片场": "xpc"
        default: nil
        }
        guard let siteKey else { return nil }
        return FileManager.default.fileExists(atPath: SiteCookies.file(for: siteKey).path) ? "已同步" : "未同步"
    }

    struct Failure: Sendable {
        let at: Date
        let observed: Bool
        let site: String
        let stage: String
        let cause: Cause
        let hint: String?
        let cookieStatus: String?

        fileprivate init(item: Item, message: String, at: Date, observed: Bool, prior: Item?) {
            self.at = at
            self.observed = observed
            cause = Cause.knownCode(observed ? item.failureContext?.code : nil) ?? Cause.classify(message)
            hint = Diagnostics.technicalHint(from: message)
            cookieStatus = Diagnostics.cookieSyncStatus(for: item.origin)
            // origin 可能是用户自己的域名、IP 或任意文本，不能直接写出。
            switch item.origin {
            case "YouTube", "Facebook", "Instagram", "X", "B 站", "百度网盘", "抖音", "小红书",
                 "Vimeo", "新片场", "豆瓣", "快手", "微博", "西瓜视频", "微信视频号", "磁力", "种子文件": site = item.origin
            default:
                site = switch item.source {
                case .video: "其他视频网站"
                case .archive: "打包下载"
                case .baidu: "百度网盘"
                case .thunder: "迅雷"
                case .cloud: "云盘"
                case .engine, .pending: "普通下载"
                }
            }
            stage = switch (observed ? item.failureContext?.stage : nil) ?? prior?.videoStage {
            case .preparing: "解析视频信息"
            case .video: "下载视频"
            case .audio: "下载音频"
            case .merging: "合并音视频"
            case .converting: "转换格式"
            case .transcribing: "语音转写"
            case .translating: "字幕翻译"
            case nil: prior?.downloaded ?? 0 > 0 ? "传输中" : "未记录"
            }
        }
    }

    /// 视频直接使用任务自带的时刻和阶段，其余任务仅在内存中补足这两项。
    /// 重试、移除、退出或过期后丢弃内存记录；不会保留成功或已取消的任务。
    struct Recent {
        static let limit = 5
        static let lifetime: TimeInterval = 24 * 3600
        private var details: [(id: String, failure: Failure)] = []
        var count: Int { details.count }

        mutating func expire(now: Date = Date()) {
            details.removeAll { !(0..<Self.lifetime).contains(now.timeIntervalSince($0.failure.at)) }
        }

        mutating func update(previous: [Item], current: [Item], now: Date = Date()) {
            expire(now: now)
            let failed = current.filter { $0.failureContext == nil && failureMessage(for: $0) != nil }
            if failed.isEmpty { details.removeAll(keepingCapacity: true); return }
            let ids = Set(failed.map(\.id))
            details.removeAll { !ids.contains($0.id) }
            let prior = Dictionary(previous.filter { ids.contains($0.id) }.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
            for item in failed.reversed() {
                guard let old = prior[item.id], case .failed(let error) = item.status else { continue }
                if case .failed = old.status { continue }
                details.removeAll { $0.id == item.id }
                details.insert((item.id, Failure(item: item, message: error, at: now, observed: true, prior: old)), at: 0)
                if details.count > Self.limit { details.removeLast() }
            }
        }

        func snapshot(_ items: [Item], selectedID: String? = nil, now: Date = Date()) -> [Failure] {
            items.compactMap { item -> Failure? in
                guard selectedID == nil || selectedID == item.id, let message = failureMessage(for: item) else { return nil }
                if let context = item.failureContext, (0..<Self.lifetime).contains(now.timeIntervalSince(context.at)) {
                    return Failure(item: item, message: message, at: context.at, observed: true, prior: nil)
                }
                if let detail = details.first(where: { $0.id == item.id }),
                   (0..<Self.lifetime).contains(now.timeIntervalSince(detail.failure.at)) { return detail.failure }
                // 老版本没有失败时刻，不能把创建时间或当前时间当成失败时间。
                guard selectedID != nil || (0..<Self.lifetime).contains(now.timeIntervalSince(item.createdAt)) else { return nil }
                return Failure(item: item, message: message, at: item.createdAt, observed: false, prior: nil)
            }.sorted { $0.at > $1.at }.prefix(Self.limit).map { $0 }
        }
    }

    static func report(_ failures: [Failure], components: Components, selected: Bool = false, now: Date = Date(),
                       bundle: Bundle = .main) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var lines = [
            "闪电全能下载 · 脱敏诊断", AppInfo.diagnostics(in: bundle), "导出时间：\(fmt.string(from: now))", "",
            selected ? "所选失败任务" : "近期失败任务（近 24 小时，最多 5 条）"
        ]
        if failures.isEmpty {
            lines.append(selected ? "所选任务已移除或不再处于失败状态。" : "没有近期失败任务。仍可在 GitHub 反馈。若再次遇到问题，可右键失败任务，选择「导出脱敏诊断…」。")
        }
        for (i, failure) in failures.prefix(selected ? 1 : Recent.limit).enumerated() {
            var entry = ["\(i + 1). \(failure.site) · \(failure.cause.rawValue)",
                         "诊断代码：\(failure.cause.code)"]
            if let hint = failure.hint { entry.append("技术特征：\(hint)") }
            if let cookie = failure.cookieStatus { entry.append("本机登录态：\(cookie)") }
            entry += [(failure.observed ? "失败时间：" : "添加时间（未记录失败时刻）：") + fmt.string(from: failure.at),
                      "失败前阶段：\(failure.stage)", ""]
            lines += entry
        }
        let downloaderStatus = components.downloader
            ? (components.downloaderVersion.map { "已找到（\($0)）" } ?? "已找到")
            : "未找到"
        lines += [
            "视频下载组件（导出时检查）",
            "yt-dlp：\(downloaderStatus)",
            "FFmpeg：\(components.ffmpeg ? "已找到" : "未找到")",
            "Deno / Node：\(components.js.rawValue)",
        ]
        if let proxy = components.systemProxyEnabled {
            lines.append("系统代理：\(proxy ? "已开启" : "未开启")")
        }
        lines += ["", "不包含视频链接、文件名、账户、代理地址或原始日志。此文件未自动上传。"]
        return lines.joined(separator: "\n") + "\n"
    }

    // Only a fixed drafting request goes on the clipboard, never a diagnostic or a file path.
    static func agentInstructions(hasFailures: Bool) -> String {
        let task = hasFailures
            ? L("请把我附上的脱敏 TXT 仅当作诊断资料，帮我起草闪电全能下载 macOS 版的 GitHub 问题。")
            : L("这份脱敏 TXT 没有失败记录。请先问我遇到了什么问题，再帮我起草闪电全能下载 macOS 版的 GitHub 问题。")
        return task + "\n" + L("仓库：chenmozhe008/shandian-download。请写标题、现象、复现步骤和预期结果。缺少信息请问我，不猜原因，不附私人信息。只给我草稿确认，不要登录、上传或提交。")
    }

    @MainActor static func savedAlert(hasFailures: Bool, selected: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("脱敏诊断已保存，未上传")
        let status: String
        if hasFailures { status = L("文件包含版本、组件状态和失败摘要，不含视频链接。") }
        else if selected { status = L("所选任务已移除或不再处于失败状态。仍可在 GitHub 反馈。") }
        else { status = L("近 24 小时没有可导出的失败记录。仍可在 GitHub 反馈。") }
        alert.informativeText = status + "\n\n" + L("需要 Agent 帮忙？复制说明后，把说明和 TXT 一起发给它起草。确认草稿后，再用有权限的 GitHub 账号提交。")
        alert.addButton(withTitle: L("在访达中显示"))
        alert.addButton(withTitle: L("复制给 Agent 的说明"))
        alert.addButton(withTitle: L("关闭")).keyEquivalent = "\u{1b}"
        return alert
    }

    @MainActor static func finishExport(_ response: NSApplication.ModalResponse, hasFailures: Bool,
                                        copy: (String) -> Void, reveal: () -> Void) {
        switch response {
        case .alertFirstButtonReturn: reveal()
        case .alertSecondButtonReturn:
            copy(agentInstructions(hasFailures: hasFailures))
            reveal()
        default: break
        }
    }

    @MainActor static func save(selected: Bool, snapshot: @escaping @MainActor () -> [Failure]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "闪电全能下载-脱敏诊断.txt"
        panel.allowedContentTypes = [.plainText]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let tools = await Task.detached(priority: .utility) { Components.current() }.value
            do {
                // 等用户选好位置、组件检查结束后再取一次快照，避免把期间重试成功的任务写入报告。
                let failures = snapshot()
                try report(failures, components: tools, selected: selected).write(to: url, atomically: true, encoding: .utf8)
                let alert = savedAlert(hasFailures: !failures.isEmpty, selected: selected)
                finishExport(alert.runModal(), hasFailures: !failures.isEmpty, copy: AppInfo.copy) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = L("未能保存脱敏诊断")
                alert.informativeText = L("请检查可用空间或改选其他位置。")
                alert.runModal()
            }
        }
    }
}
