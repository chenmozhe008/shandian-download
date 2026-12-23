import Foundation
import Darwin
import CryptoKit

/// 视频网站下载选项（参考 Downie：默认直接下最高画质，选项记住后 ⌘V 也按它来）
struct VideoOptions: Codable, Equatable {
    var maxHeight = 0          // 0 = 最高；否则不超过这个分辨率
    var subtitles = false      // 下载字幕并嵌入视频
    var audioOnly = false      // 只下音频（m4a）
    var subtitleMode: SubtitleMode?
    var transcribeForBilingual: Bool?
    var explicitSingleSubtitleRequest: Bool?

    enum SubtitleChoice: String, CaseIterable, Identifiable {
        case none, original, bilingual
        var id: Self { self }
        var title: String {
            switch self {
            case .none: L("不下载")
            case .original: L("下载原字幕")
            case .bilingual: L("生成双语字幕")
            }
        }
    }

    func forSingleVideoSubtitles(_ choice: SubtitleChoice, allowed: Bool, downloadable: Bool) -> Self {
        var result = withoutSubtitles
        guard allowed, choice != .none else { return result }
        result.explicitSingleSubtitleRequest = true
        result.subtitles = downloadable
        result.subtitleMode = choice == .bilingual ? .translate : .original
        result.transcribeForBilingual = choice == .bilingual
        return result
    }

    /// Keep one source of truth: a fallback to speech recognition never grants permission to translate.
    var needsBilingualASR: Bool { subtitleMode == .translate && transcribeForBilingual == true }

    func forRetry(confirmedAI: Bool) -> Self {
        guard !confirmedAI else { return self }
        var retry = self
        retry.transcribeForBilingual = false
        if retry.subtitleMode?.isAI == true {
            retry.subtitleMode = retry.subtitles ? .original : nil
            if !retry.subtitles { retry.explicitSingleSubtitleRequest = nil }
        }
        return retry
    }

    func runConfig(_ selected: SubtitlePolishConfig) -> SubtitlePolishConfig {
        guard subtitleMode?.isAI == true, selected.isConfiguredForAI else {
            var offline = SubtitlePolishConfig()
            offline.autoCleanStructure = selected.autoCleanStructure
            offline.skippedOnline = subtitleMode?.isAI == true && selected.canRequestKey
            // The social-title helper historically inferred consent from the presence of a key.
            offline.model = ""
            return offline
        }
        return selected
    }

    private static let key = "videoOptions"
    static var current: VideoOptions {
        get {
            let saved = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(VideoOptions.self, from: $0) }
            return (saved ?? VideoOptions()).persisted
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue.persisted), forKey: key) }
    }

    /// 持久化只保留画质偏好；字幕与「仅音频」属于低频单次选项，下次新建任务默认回到视频，避免误下成纯音频。
    var persisted: VideoOptions {
        var options = withoutSubtitles
        options.audioOnly = false
        return options
    }

    var withoutSubtitles: VideoOptions {
        var options = self
        options.subtitles = false
        options.subtitleMode = nil
        options.transcribeForBilingual = nil
        options.explicitSingleSubtitleRequest = nil
        return options
    }

    static let subtitleLanguages = ["zh-Hans", "zh-CN", "zh", "en", "ja", "ko", "ai-zh"]

    /// 对应的 yt-dlp 参数
    var arguments: [String] { arguments(for: "") }

    func arguments(for rawURL: String, hasFFmpeg: Bool = MediaRuntime.ffmpegPath != nil) -> [String] {
        if audioOnly {
            var audio = ["-f", "ba[ext=m4a]/ba/b"]
            if hasFFmpeg { audio += ["-x", "--audio-format", "m4a"] }
            if explicitSingleSubtitleRequest == true, subtitles, !VideoSiteRunner.isYouTube(rawURL) {
                audio += ["--ignore-errors", "--write-subs", "--write-auto-subs", "--sub-format", "srt/vtt/best",
                          "--sub-langs", Self.subtitleLanguages.joined(separator: ",")]
            }
            return audio
        }
        // 优先选择 macOS 原生兼容的 H.264 / HEVC + AAC，避免把 VP9 / AV1 硬封进 MP4 导致访达无缩略图、QuickTime 播不了。
        let hLimit = maxHeight > 0 ? "[height<=\(maxHeight)]" : ""
        let format: String
        var args: [String]
        if hasFFmpeg {
            format = "bv*\(hLimit)[vcodec^=avc1]+ba[acodec^=mp4a]/bv*\(hLimit)[vcodec^=hvc1]+ba[acodec^=mp4a]/bv*\(hLimit)+ba/b"
            args = ["-f", format, "-S", (maxHeight > 0 ? "res:\(maxHeight)" : "res") + ",vcodec:h264,acodec:aac", "--merge-output-format", "mp4"]
        } else {
            format = "b\(hLimit)[ext=mp4]/b\(hLimit)/b"
            args = ["-f", format, "-S", (maxHeight > 0 ? "res:\(maxHeight)" : "res") + ",ext:mp4:m4a"]
        }
        if subtitles && !VideoSiteRunner.isYouTube(rawURL) {
            args += ["--write-subs", "--write-auto-subs", "--sub-format", "srt/vtt/best", "--sub-langs", Self.subtitleLanguages.joined(separator: ",")]
            if explicitSingleSubtitleRequest == true { args += ["--ignore-errors"] }
            if subtitleMode != .translate && hasFFmpeg { args += ["--embed-subs"] }
        }
        return args
    }

    /// 勾选字幕时为视频建独立文件夹，视频与各语种字幕集中存放；未勾选时平铺存放。
    func outputTemplate(for url: String) -> String {
        let groupedWithSubtitles = (subtitles || transcribeForBilingual == true) && (!audioOnly || explicitSingleSubtitleRequest == true)
        if VideoSiteRunner.siteName(url) == "Facebook" {
            let stem = "%(title).68s [fb-%(id)s]"
            return groupedWithSubtitles ? stem + "/" + stem + ".%(ext)s" : stem + ".%(ext)s"
        }
        if VideoSmartNamer.isXPost(url) || VideoSiteRunner.siteName(url) == "Instagram" {
            let stem = "%(title).80s%(playlist_index& - |)s%(playlist_index|)s"
            return groupedWithSubtitles ? stem + "/" + stem + ".%(ext)s" : stem + ".%(ext)s"
        }
        return outputTemplate
    }

    var outputTemplate: String {
        ((subtitles || transcribeForBilingual == true) && (!audioOnly || explicitSingleSubtitleRequest == true))
            ? "%(title).80s/%(title).80s.%(ext)s"
            : "%(title).80s.%(ext)s"
    }
}

/// 视频网站的一条下载（yt-dlp 进程）。完成的记录存到 videos.json，重开 App 还在。
struct VideoJob: Codable, Identifiable {
    var id = UUID()
    var url: String
    var title: String
    var site: String
    var thumbnailURL: String?
    var filePath: String?
    var downloaded: Int64 = 0
    var total: Int64 = 0
    var progress: Double?
    var speed: Int64 = 0
    var state: State = .running
    var error: String?
    var createdAt = Date()
    var options: VideoOptions?     // 旧记录没有这一项，按默认处理
    var outputDirectory: String?    // 重试沿用创建任务时的目录
    var subtitleNotice: String?
    var subtitleResultStatus: SubtitlePolisher.ProcessingResult.Status?
    var subtitleDidTranslate: Bool?
    var subtitleOutputPath: String?
    var subtitleProcessing: Bool?
    var isLive: Bool?              // 直播流录制标记（没有总大小和自动完成终点）
    var stage: Stage?              // 下载中处在哪一步，界面据此显示（旧记录没有）
    var suggestedTitle: String?    // 浏览器扩展从引用推文等场景直接识别出的标题与作者

    /// 只附在失败记录上，旧版 videos.json 无此字段，可继续读取。
    var failureContext: Diagnostics.Context?
    var mediaItemIndex: Int?
    var mediaItemCount: Int?

    enum State: String, Codable { case running, done, failed }
    /// 解析网页 → 下视频 → 下音频 → 合并（或只下音频 → 转换）→ 翻译字幕。解析、合并、翻译时没有字节进度，界面不能停在 0
    enum Stage: String, Codable {
        case preparing, video, audio, merging, converting, transcribing, translating
        /// 本地后处理阶段（不再有网络下载流量）
        var isPostProcessing: Bool {
            switch self {
            case .merging, .converting, .transcribing, .translating: true
            case .preparing, .video, .audio: false
            }
        }
    }
}

/// 只在视频任务或用户请求时补齐；不修改系统安装或旧版缓存。
enum MediaRuntime {
    static let binDir = EngineConfig.supportDir.appendingPathComponent("bin", isDirectory: true)

    private static var denoTriple: String {
        #if arch(arm64)
        return "aarch64-apple-darwin"
        #else
        return "x86_64-apple-darwin"
        #endif
    }

    static var ffmpegPath: String? { VerifiedFFmpeg.cache.current(in: binDir)?.ffmpeg }
    static var ffprobePath: String? { VerifiedFFmpeg.cache.current(in: binDir)?.ffprobe }

    /// 不以“文件存在”判定 JS 可用：旧版本、架构不匹配或无法启动都应继续查找。
    /// 在后台调用。版本门槛与当前随包 yt-dlp 的官方 EJS 支持表保持一致。
    static var jsRuntimeArgument: String? {
        selectRuntime(deno: [binDir.appendingPathComponent("deno").path, "/opt/homebrew/bin/deno", "/usr/local/bin/deno"],
                      node: ["/opt/homebrew/bin/node", "/usr/local/bin/node"])
    }

    static func selectRuntime(deno: [String], node: [String]) -> String? {
        for (name, candidates) in [("deno", deno), ("node", node)] {
            for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
                if compatibleRuntime(name, path: path) { return "\(name):\(path)" }
            }
        }
        return nil
    }

    static func compatibleRuntime(_ name: String, path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return false }
        guard done.wait(timeout: .now() + 3) == .success else {
            if process.isRunning { process.terminate() }
            return false
        }
        guard process.terminationStatus == 0, let data = try? output.fileHandleForReading.read(upToCount: 256),
              let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first else { return false }
        let prefix = name == "deno" ? "deno " : "v"
        guard line.hasPrefix(prefix),
              let number = line.dropFirst(prefix.count).split(separator: " ").first else { return false }
        let parts = number.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = UInt(parts[0]), let minor = UInt(parts[1]), UInt(parts[2]) != nil else { return false }
        return name == "deno" ? major > 2 || (major == 2 && minor >= 3) : name == "node" && major >= 22
    }

    private actor Coordinator {
        static let shared = Coordinator()
        private var ffmpegTask: Task<Bool, Never>?
        private var jsTask: Task<Bool, Never>?

        func ensureFFmpeg() async -> Bool {
            if VerifiedFFmpeg.cache.current(in: binDir, refresh: true) != nil { return true }
            if let existing = ffmpegTask { return await existing.value }
            let task = Task { await MediaRuntime.installFFmpeg() }
            ffmpegTask = task
            let ok = await task.value
            ffmpegTask = nil
            return ok
        }

        func ensureJS() async -> Bool {
            if MediaRuntime.jsRuntimeArgument != nil { return true }
            if let existing = jsTask { return await existing.value }
            let task = Task { await MediaRuntime.installDeno() }
            jsTask = task
            let ok = await task.value
            jsTask = nil
            return ok
        }
    }

    @discardableResult
    static func ensureFFmpeg() async -> Bool { await Coordinator.shared.ensureFFmpeg() }

    @discardableResult
    static func ensureJSRuntime() async -> Bool { await Coordinator.shared.ensureJS() }

    @discardableResult
    static func ensureAll() async -> (ffmpeg: Bool, js: Bool) {
        async let f = ensureFFmpeg()
        async let j = ensureJSRuntime()
        return await (f, j)
    }

    /// 同步预备（供后台视频下载线程在启动 yt-dlp 前调用，最多等待 60 秒）。
    static func prepareForDownload(needsJS: Bool) -> String? {
        let runtime = needsJS ? jsRuntimeArgument : nil
        if ffmpegPath != nil && (!needsJS || runtime != nil) { return runtime }
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            async let f = ensureFFmpeg()
            if needsJS { _ = await ensureJSRuntime() }
            _ = await f
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
        return needsJS ? runtime ?? jsRuntimeArgument : nil
    }

    private static func installFFmpeg() async -> Bool {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 120
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary
        let session = URLSession(configuration: cfg, delegate: MediaToolIntegrity.FixedSource(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard await VerifiedFFmpeg.install(into: binDir, session: session) else { return false }
        return VerifiedFFmpeg.cache.current(in: binDir, refresh: true) != nil
    }

    static func installDeno(into binDir: URL = MediaRuntime.binDir) async -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        let raw = "https://github.com/denoland/deno/releases/download/v2.9.9/deno-\(denoTriple).zip"
        for candidate in candidateDownloadURLs(for: raw) {
            if await downloadAndExtractDeno(from: candidate, into: binDir) {
                return true
            }
        }
        return false
    }

    // 与上面的发布标签一起更新。即使经过镜像也必须在解压、执行之前匹配官方压缩包。
    static func validDenoArchive(_ url: URL) -> Bool {
        #if arch(arm64)
        let expected = "09a92f9c78ae8f6215631156dd5585f038aa81f9e20d185d6f8a7dcfe925e17f"
        #else
        let expected = "a9b39ef1fb1839eb3a5c37573f3967ce43be4ea0cc0592cacec7a924b2f9e6cb"
        #endif
        guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expected
    }

    private static func downloadAndExtractDeno(from url: URL, into binDir: URL) async -> Bool {
        let fm = FileManager.default
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 120
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard let (zip, resp) = try? await session.download(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        defer { try? fm.removeItem(at: zip) }
        return installDenoArchive(zip, into: binDir)
    }

    static func installDenoArchive(_ zip: URL, into binDir: URL) -> Bool {
        guard validDenoArchive(zip) else { return false }
        let fm = FileManager.default
        let staging = binDir.appendingPathComponent(".deno-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, staging.path]
        guard (try? unzip.run()) != nil else { return false }
        unzip.waitUntilExit()
        let extracted = staging.appendingPathComponent("deno")
        guard unzip.terminationStatus == 0, fm.fileExists(atPath: extracted.path) else { return false }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extracted.path)
        guard prepareAndVerifyBinary(at: extracted, args: ["--version"]) else { return false }
        let target = binDir.appendingPathComponent("deno")
        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: extracted, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: extracted, to: target)
            }
        } catch { return false }
        return compatibleRuntime("deno", path: target.path)
    }

    /// 官方地址优先，失败时自动回退到项目内置的 GitHub 公开镜像站
    private static func candidateDownloadURLs(for raw: String) -> [URL] {
        var list: [URL] = []
        if let direct = URL(string: raw) { list.append(direct) }
        for mirror in GitHubMirror.githubMirrors.prefix(4) {
            if let proxied = URL(string: "\(mirror)/\(raw)") {
                list.append(proxied)
            }
        }
        return list
    }

    /// 清除隔离属性并实测可执行文件能否正常启动；Apple Silicon 若因签名被拒则自动 ad-hoc 签名后复测
    private static func prepareAndVerifyBinary(at url: URL, args: [String]) -> Bool {
        let strip = Process()
        strip.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        strip.arguments = ["-dr", "com.apple.quarantine", url.path]
        strip.standardOutput = FileHandle.nullDevice
        strip.standardError = FileHandle.nullDevice
        try? strip.run()
        strip.waitUntilExit()

        if runVersionCheck(at: url, args: args) { return true }

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", url.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try? sign.run()
        sign.waitUntilExit()

        return runVersionCheck(at: url, args: args)
    }

    private static func runVersionCheck(at url: URL, args: [String]) -> Bool {
        let p = Process()
        p.executableURL = url
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// App 自带一份 yt-dlp，放在配置目录、每周检查新版。视频站改版快，旧版会直接失效
/// （2026-10-27 实测：brew 里 2025-04 版下 B 站报 412，最新版不登录可下 1080P）。
/// 用官方「目录版」yt-dlp_macos.zip：单文件版 yt-dlp_macos 每次启动都要解包到临时目录、系统再扫一遍，
/// 10-29 实测每条视频白等 16 秒；目录版只有装好后第一次 16 秒，之后 0.3 秒。目录版不支持 -U，更新靠重新下载。
enum YtDlp {
    /// yt-dlp 报的是没连上（超时、解析不了域名、握手/TLS 断连、代理断流等）
    static func isConnectionError(_ error: String?) -> Bool {
        let lower = (error ?? "").lowercased()
        return ["timed out", "connection refused", "connection reset", "connection aborted", "network is unreachable", "nodename nor servname",
                "name or service not known", "failed to resolve", "unable to connect", "handshake", "remote end closed",
                "unexpected_eof_while_reading", "eof occurred in violation of protocol", "[ssl:", "sslerror",
                "bad record mac", "tlsv1 alert", "decryption failed", "broken pipe", "incomplete read",
                "proxyerror", "tunnel connection failed", "cannot connect to proxy"].contains { lower.contains($0) }
    }

    static let dir = EngineConfig.supportDir.appendingPathComponent("bin/yt-dlp_macos")
    static let bundled = dir.appendingPathComponent("yt-dlp_macos")
    static var packaged: URL? { Bundle.main.resourceURL?.appendingPathComponent("yt-dlp_macos/yt-dlp_macos") }
    static let legacy = EngineConfig.supportDir.appendingPathComponent("bin/yt-dlp")   // 0.14 及以前的单文件版

    private static let packagedVersion = Bundle.main.resourceURL
        .flatMap { try? String(contentsOf: $0.appendingPathComponent("yt-dlp-version.txt"), encoding: .utf8) }?
        .trimmingCharacters(in: .whitespacesAndNewlines)

    static var displayVersion: String? {
        if let v = packagedVersion, !v.isEmpty { return v }
        return nil
    }

    static var isAvailable: Bool {
        if VerifiedYtDlp.selected.path != nil { return true }
        let fm = FileManager.default
        if packaged.map({ fm.isExecutableFile(atPath: $0.path) }) == true { return true }
        return [bundled.path, legacy.path, "/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].contains {
            fm.isExecutableFile(atPath: $0)
        }
    }

    static var path: String? {
        if let checked = VerifiedYtDlp.selected.path, FileManager.default.isExecutableFile(atPath: checked) { return checked }
        let fm = FileManager.default
        let embedded = packaged.flatMap { fm.isExecutableFile(atPath: $0.path) ? $0.path : nil }
        if fm.isExecutableFile(atPath: bundled.path) {
            if let embedded, let packagedVersion,
               run(["--version"]).map({ isOlder($0, than: packagedVersion) }) ?? true {
                return embedded
            }
            return bundled.path
        }
        return embedded ?? ([legacy.path, "/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first {
            fm.isExecutableFile(atPath: $0)
        })
    }

    static func isOlder(_ current: String, than candidate: String) -> Bool {
        current.compare(candidate, options: .numeric) == .orderedAscending
    }

    /// 先恢复上次已验证的新版本；查询失败不记成功时间、不改当前目录。
    static func ensureFresh() async {
        let fallback = [packagedVersion, run(["--ignore-config", "--no-plugin-dirs", "--version"])]
            .compactMap { $0 }.filter(VerifiedYtDlp.validTag).max()
        guard let fallback else { return }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 180
        let session = URLSession(configuration: cfg, delegate: VerifiedYtDlp.GitHubOnly(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let verified = dir.deletingLastPathComponent().appendingPathComponent("checked-yt-dlp", isDirectory: true)
        await VerifiedYtDlp.Checker.shared.check(in: verified, fallback: fallback, session: session)
    }

    /// 同步跑一次，返回去掉首尾空白的输出
    @discardableResult
    static func run(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = bundled
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 只有能唯一定位单条视频的官方地址才参与归一化。绝不转发用户粘贴的查询串或重定向地址。
struct YouTubeVideoLink {
    let id: String
    let officialURL: URL
    let downloadInput: String

    init?(_ raw: String) {
        guard let url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil, !url.percentEncodedPath.contains("//"),
              let host = url.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"].contains(host)
        else { return nil }
        let path = url.percentEncodedPath.split(separator: "/")
        let keys = (url.queryItems ?? []).filter { $0.name == "v" }
        let candidate: String?
        let plainWatch: Bool
        if host == "youtu.be" {
            guard path.count == 1, keys.isEmpty else { return nil }
            candidate = String(path[0])
            plainWatch = true
        } else if path == ["watch"] {
            guard keys.count == 1 else { return nil }
            candidate = keys[0].value
            plainWatch = host != "music.youtube.com"
        } else {
            guard path.count == 2, ["shorts", "embed", "live"].contains(path[0]), keys.isEmpty else { return nil }
            candidate = String(path[1])
            plainWatch = false
        }
        guard let candidate, candidate.utf8.count == 11,
              candidate.range(of: #"^[a-zA-Z0-9_-]{11}$"#, options: .regularExpression) != nil,
              let official = URL(string: "https://www.youtube.com/watch?v=" + candidate) else { return nil }
        id = candidate
        officialURL = official
        // 保留直播、Shorts、嵌入页与音乐站各自的下载语义；复制和浏览器对照始终只用视频编号。
        downloadInput = plainWatch ? official.absoluteString : raw
    }
}

final class VideoSiteRunner: @unchecked Sendable {
    private final class Transfer {
        var process: Process?
        var cancelled = false
        var stoppingToSave = false
        var pauseEligible = false
        var pausedGroup: pid_t?
    }

    private var transfers: [UUID: Transfer] = [:]
    private let lock = NSLock()
    private var postTasks: [UUID: Task<Void, Never>] = [:]
    var processingSubtitles: Bool { lock.withLock { !postTasks.isEmpty } }

    private func processSubtitles(id: UUID, work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard let transfer = transfers[id], !transfer.cancelled else { return }
            postTasks[id] = Task.detached(priority: .utility) { [weak self] in
                defer { self?.lock.withLock { self?.postTasks[id] = nil } }
                guard !Task.isCancelled else { return }
                await work()
            }
        }
    }
    private let downloader: @Sendable () -> String?
    private let prepareRuntime: @Sendable (Bool) -> String?
    private let ffmpegPath: @Sendable () -> String?
    private let transcriptionTools: @Sendable () -> SubtitleTranscriber.Tools?

    init(downloader: @escaping @Sendable () -> String? = { YtDlp.path },
         prepareRuntime: @escaping @Sendable (Bool) -> String? = { MediaRuntime.prepareForDownload(needsJS: $0) },
         ffmpegPath: @escaping @Sendable () -> String? = { MediaRuntime.ffmpegPath },
         transcriptionTools: @escaping @Sendable () -> SubtitleTranscriber.Tools? = { SubtitleTranscriber.configuredTools }) {
        self.downloader = downloader
        self.prepareRuntime = prepareRuntime
        self.ffmpegPath = ffmpegPath
        self.transcriptionTools = transcriptionTools
    }

    static func siteName(_ url: String) -> String {
        let host = URL(string: url)?.host?.lowercased() ?? ""
        if isYouTube(url) { return "YouTube" }
        let names: [(String, String)] = [("movie.douban.com", "豆瓣"), ("bilibili", "B 站"), ("b23.tv", "B 站"), ("douyin", "抖音"),
                                         ("xiaohongshu", "小红书"), ("xhslink", "小红书"), ("kuaishou", "快手"), ("weibo", "微博"),
                                         ("ixigua", "西瓜视频"), ("vimeo", "Vimeo"), ("xinpianchang", "新片场"), ("x.com", "X"), ("twitter", "X"),
                                         ("facebook.com", "Facebook"), ("fb.watch", "Facebook"), ("instagram.com", "Instagram")]
        return names.first { host.contains($0.0) }?.1 ?? host
    }

    static func isYouTube(_ rawURL: String) -> Bool {
        guard let host = URL(string: rawURL)?.host?.lowercased() else { return false }
        return host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be"
    }

    struct XTweetProbe: Equatable, Sendable {
        let hasVideo: Bool
        let displayTitle: String?
    }

    private static let xTitleLock = NSLock()
    nonisolated(unsafe) private static var xTitleCache: [String: String] = [:]

    static func cachedXTitle(for id: String) -> String? {
        xTitleLock.withLock { xTitleCache[id] }
    }

    static func cacheXTitle(_ title: String, for id: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        xTitleLock.withLock {
            if xTitleCache.count > 100 { xTitleCache.removeAll() }
            xTitleCache[id] = trimmed
        }
    }

    /// 轻量探测 X 帖子是否真的包含视频或动图，同时顺手提取作者和正文作为可读标题。
    static func probeXTweet(id: String) async -> XTweetProbe? {
        guard let url = URL(string: "https://cdn.syndication.twimg.com/tweet-result?id=\(id)&token=a") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let probe = xTweetProbe(from: data) else { return nil }
        if let title = probe.displayTitle { cacheXTitle(title, for: id) }
        return probe
    }

    static func xTweetHasVideo(id: String) async -> Bool? {
        await probeXTweet(id: id)?.hasVideo
    }

    static func xTweetProbe(from data: Data) -> XTweetProbe? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["__typename"] as? String) == "Tweet" else { return nil }
        func tweetHasMediaVideo(_ dict: [String: Any]) -> Bool {
            if dict["video"] != nil { return true }
            if let details = dict["mediaDetails"] as? [[String: Any]],
               details.contains(where: { ["video", "animated_gif"].contains(($0["type"] as? String)?.lowercased() ?? "") }) {
                return true
            }
            return false
        }
        let hasVideo = tweetHasMediaVideo(obj)
            || ((obj["quoted_tweet"] as? [String: Any]).map(tweetHasMediaVideo) ?? false)

        let user = obj["user"] as? [String: Any]
        let rawName = (user?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawHandle = (user?["screen_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let author = !rawName.isEmpty ? rawName : (!rawHandle.isEmpty ? "@\(rawHandle)" : "")

        let rawText = (obj["text"] as? String) ?? ""
        let cleanedText = rawText
            .replacingOccurrences(of: #"https?://t\.co/\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let displayTitle: String?
        if !author.isEmpty && !cleanedText.isEmpty {
            displayTitle = "\(author)：\(cleanedText)"
        } else if !cleanedText.isEmpty {
            displayTitle = cleanedText
        } else if !author.isEmpty {
            displayTitle = "X 视频 · \(author)"
        } else {
            displayTitle = nil
        }
        return XTweetProbe(hasVideo: hasVideo, displayTitle: displayTitle)
    }

    static func xTweetJSONHasVideo(_ data: Data) -> Bool? {
        xTweetProbe(from: data)?.hasVideo
    }

    /// 优先选与原声自动字幕同语种的人工轨，纯机翻轨不参与选择。
    static func youtubeSubtitleArguments(metadata data: Data) -> [String] {
        guard let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let auto = (info["automatic_captions"] as? [String: [[String: Any]]] ?? [:])
            .filter { $0.key.hasSuffix("-orig") && !$0.value.isEmpty }.keys.sorted()
        let manual = (info["subtitles"] as? [String: [[String: Any]]] ?? [:])
            .filter { $0.key != "live_chat" && !$0.value.isEmpty }.keys.sorted()
        let language = (info["language"] as? String)?.lowercased()
        let matchingTrack = language.flatMap { lang -> String? in
            if let exact = manual.first(where: { $0.lowercased() == lang }) { return exact }
            if let exact = auto.first(where: { $0.lowercased() == lang + "-orig" }) { return exact }
            guard let primary = SubtitlePolisher.normalizeLanguageTag(lang) else { return nil }
            return manual.first { SubtitlePolisher.normalizeLanguageTag($0) == primary }
                ?? auto.first { SubtitlePolisher.normalizeLanguageTag(String($0.dropLast(5))) == primary }
        }
        let original = auto.first { $0 == "en-orig" } ?? auto.first
        let matchingManual = original.flatMap { fallback in
            let lang = String(fallback.dropLast(5))
            return manual.first { $0 == lang }
        }
        let track = matchingTrack ?? matchingManual ?? original ?? manual.first { $0 == "en" } ?? manual.first
        guard let track, track.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*$"#, options: .regularExpression) != nil else { return [] }
        // yt-dlp 嵌入后用 --write-subs 决定是否保留外挂文件，自动轨也需要此开关。
        var args = ["--ignore-errors", "--write-subs", "--sub-format", "srt/vtt", "--sub-langs", track]
        if !manual.contains(track) { args += ["--write-auto-subs"] }
        return args
    }

    static func hasDownloadableSubtitles(metadata data: Data, for url: String, acceptAdditionalLanguages: Bool = false) -> Bool? {
        guard let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if isYouTube(url) { return !youtubeSubtitleArguments(metadata: data).isEmpty }
        if acceptAdditionalLanguages, !youtubeSubtitleArguments(metadata: data).isEmpty { return true }
        return ["subtitles", "automatic_captions"].contains { field in
            guard let tracks = info[field] as? [String: [[String: Any]]] else { return false }
            return VideoOptions.subtitleLanguages.contains { !(tracks[$0]?.isEmpty ?? true) }
        }
    }

    /// 判断该视频站是否可能提供可下载的外挂字幕轨；已知无字幕轨的站点直接 0ms 跳过，不再拉起 yt-dlp。
    static func mayHaveDownloadableSubtitles(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return false }
        if ["m3u8", "mpd"].contains(url.pathExtension.lowercased()) { return false }
        let noSubtitleHosts = [
            "x.com", "twitter.com", "douyin.com", "xiaohongshu.com", "xhslink.com",
            "kuaishou.com", "weibo.com", "ixigua.com", "movie.douban.com",
            "xinpianchang.com", "facebook.com", "fb.watch", "instagram.com"
        ]
        if noSubtitleHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return false }
        return true
    }

    static func youtubeVideoID(_ rawURL: String) -> String? {
        YouTubeVideoLink(rawURL)?.id
    }

    /// 有单条视频 ID 的 Shorts 和带合集参数的视频仍按单条处理；
    /// 对明显是列表、频道或作者页的 URL 不开放这一项。
    static func isSingleVideoSubtitleTarget(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL), url.host != nil else { return false }
        if isYouTube(rawURL) { return youtubeVideoID(rawURL) != nil }
        let segments = url.pathComponents.dropFirst().map { $0.lowercased() }
        let collectionPages: Set<String> = ["playlist", "playlists", "collection", "collections", "channel", "channels", "album", "albums"]
        return !segments.contains(where: collectionPages.contains)
    }

    static func youtubeHTMLHasCaptionTracks(_ html: String) -> Bool? {
        guard html.contains("ytInitialPlayerResponse") else { return nil }
        if html.contains("\"captionTracks\":[{") { return true }
        if html.contains("\"playabilityStatus\":{\"status\":\"OK\"") { return false }
        return nil
    }

    struct YouTubePreview: Sendable {
        var title: String? = nil
        var hasCaptions: Bool = false
    }

    static func meaningfulYouTubeTitle(_ raw: String?) -> String? {
        guard let title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              !["watch", "shorts", "youtube", "www.youtube.com", "youtu.be", "null", "na"].contains(title.lowercased()),
              !title.lowercased().hasPrefix("http://"), !title.lowercased().hasPrefix("https://") else { return nil }
        return String(title.prefix(300))
    }

    static func youtubePageTitle(_ html: String) -> String? {
        guard let details = html.range(of: #""videoDetails"\s*:\s*\{"#, options: .regularExpression) else { return nil }
        let fields = String(html[details.upperBound...].prefix(1800))
        // videoId and title precede the first nested videoDetails field. Do not use the generic web page title.
        guard let pattern = try? NSRegularExpression(pattern: #"\A(?:\s*"videoId"\s*:\s*"[^"]*"\s*,)?\s*"title"\s*:\s*("(?:\\.|[^"\\])*")"#),
              let match = pattern.firstMatch(in: fields, range: NSRange(fields.startIndex..<fields.endIndex, in: fields)),
              let range = Range(match.range(at: 1), in: fields),
              let title = try? JSONDecoder().decode(String.self, from: Data(fields[range].utf8)) else { return nil }
        return meaningfulYouTubeTitle(title)
    }

    private actor YouTubePreviewCache {
        static let shared = YouTubePreviewCache()
        private var cached: [String: (YouTubePreview, Date)] = [:]
        private var active: [String: Task<YouTubePreview, Never>] = [:]

        func get(_ id: String) async -> YouTubePreview {
            if let hit = cached[id], hit.1 > Date() { return hit.0 }
            if let task = active[id] { return await task.value }
            let task = Task { await VideoSiteRunner.fetchYouTubePreview(videoID: id) }
            active[id] = task
            let result = await task.value
            active[id] = nil
            if result.hasCaptions || result.title != nil {
                if cached.count >= 64 { cached.removeAll() }
                cached[id] = (result, Date().addingTimeInterval(300))
            }
            return result
        }
    }

    static func youtubePreview(videoID: String) async -> YouTubePreview {
        await YouTubePreviewCache.shared.get(videoID)
    }

    static func youtubeEmbedTitle(_ data: Data) -> String? {
        struct Preview: Decodable { let title: String }
        return meaningfulYouTubeTitle((try? JSONDecoder().decode(Preview.self, from: data))?.title)
    }

    /// YouTube's public metadata endpoint often supplies a title even when the anonymous watch page has no player details.
    static func youtubeTitle(videoID: String) async -> String? {
        guard videoID.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
        var endpoint = URLComponents(string: "https://www.youtube.com/oembed")
        endpoint?.queryItems = [
            URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=" + videoID),
            URLQueryItem(name: "format", value: "json")
        ]
        if let url = endpoint?.url {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4
            cfg.timeoutIntervalForResource = 5
            cfg.connectionProxyDictionary = LocalProxy.youtubePreviewSessionDictionary
            let session = URLSession(configuration: cfg)
            defer { session.finishTasksAndInvalidate() }
            if let (data, response) = try? await session.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200, let title = youtubeEmbedTitle(data) {
                return title
            }
        }
        return await youtubePreview(videoID: videoID).title
    }

    private static func fetchYouTubePreview(videoID: String) async -> YouTubePreview {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoID)&hl=en") else { return .init() }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.connectionProxyDictionary = LocalProxy.youtubePreviewSessionDictionary
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return .init() }
        return .init(title: youtubePageTitle(html), hasCaptions: youtubeHTMLHasCaptionTracks(html) == true)
    }

    private actor SubtitleProbeCache {
        static let shared = SubtitleProbeCache()
        private var cached: [String: (value: Bool, expiresAt: Date)] = [:]
        private var inFlight: [String: Task<Bool?, Never>] = [:]

        func resolve(url: String, probe: @escaping @Sendable () async -> Bool?) async -> Bool? {
            let now = Date()
            if let hit = cached[url], hit.expiresAt > now { return hit.value }
            if let existing = inFlight[url] { return await existing.value }
            let task = Task { await probe() }
            inFlight[url] = task
            let value = await task.value
            inFlight[url] = nil
            if value == true {
                if cached.count > 64 { cached.removeAll() }
                cached[url] = (true, Date().addingTimeInterval(300))
            }
            return value
        }
    }

    /// 剪贴板浮窗出现时提前在后台预检字幕，用户点击「下载」打开新建任务框时直接命中缓存（0ms）。
    static func prefetchSubtitles(for url: String, headers: [String: String] = [:]) {
        guard mayHaveDownloadableSubtitles(url) else { return }
        Task.detached(priority: .utility) {
            _ = await VideoSiteRunner().checkSubtitles(for: url, headers: headers)
        }
    }

    func checkSubtitles(for originalURL: String, headers: [String: String], acceptAdditionalLanguages: Bool = false) async -> Bool? {
        let url = YouTubeVideoLink(originalURL)?.downloadInput ?? originalURL
        guard Self.mayHaveDownloadableSubtitles(url) else { return false }
        return await SubtitleProbeCache.shared.resolve(url: acceptAdditionalLanguages && !Self.isYouTube(url) ? "single-subtitles|" + url : url) {
            // A public watch page without captions can be incomplete; only treat its positive result as conclusive.
            if let videoID = Self.youtubeVideoID(url), await Self.youtubePreview(videoID: videoID).hasCaptions {
                return true
            }
            return await self.checkSubtitlesWithYtDlp(for: url, headers: headers, acceptAdditionalLanguages: acceptAdditionalLanguages)
        }
    }

    private func checkSubtitlesWithYtDlp(for url: String, headers: [String: String], acceptAdditionalLanguages: Bool) async -> Bool? {
        guard let bin = downloader() else { return nil }
        let job = VideoJob(url: url, title: url, site: Self.siteName(url))
        lock.withLock { transfers[job.id] = Transfer() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    defer { self.lock.withLock { self.transfers[job.id] = nil } }
                    let cookies = Self.temporaryCookieFile(headers, for: url)
                    defer { if let cookies { try? FileManager.default.removeItem(at: cookies) } }
                    let youtube = Self.isYouTube(url)
                    let proxy = youtube ? LocalProxy.youtubeYtdlpArguments() : LocalProxy.ytdlpArguments(for: url)
                    let timeout = DispatchWorkItem { self.cancel(job.id) }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeout)
                    defer { timeout.cancel() }
                    var extra = ["--ignore-config", "--no-playlist", "--simulate", "--socket-timeout", "5"]
                    if youtube {
                        extra += ["--extractor-args", "youtube:skip=hls,dash,translated_subs;player_skip=js"]
                    }
                    let args = Self.requestArguments(for: url, headers: headers, cookies: cookies, jsRuntime: youtube ? MediaRuntime.jsRuntimeArgument : nil, ffmpeg: self.ffmpegPath()) + proxy
                        + extra + ["--dump-json", "--write-auto-subs", "--sub-langs", "__none__", "--", url]
                    let result = try? self.run(bin, args, id: job.id, state: JobState(job), output: nil)
                    let available = result.flatMap { $0.code == 0 ? Self.hasDownloadableSubtitles(metadata: $0.data, for: url, acceptAdditionalLanguages: acceptAdditionalLanguages) : nil }
                    continuation.resume(returning: available)
                }
            }
        } onCancel: {
            self.cancel(job.id)
        }
    }

    /// 启动下载；进度、标题、封面、成品路径通过 update 回调（在后台线程）
    func start(_ job: VideoJob, into dir: URL, headers: [String: String] = [:], subtitleConfig: SubtitlePolishConfig = .current, update: @escaping @Sendable (VideoJob) -> Void) {
        let started = lock.withLock {
            guard transfers[job.id] == nil, postTasks[job.id] == nil else { return false }
            transfers[job.id] = Transfer()
            return true
        }
        guard started else { return }
        DispatchQueue.global(qos: .utility).async {
            defer { self.lock.withLock { self.transfers[job.id] = nil } }
            self.download(job, into: dir, headers: headers, subtitleConfig: (job.options ?? VideoOptions()).runConfig(subtitleConfig), update: update)
        }
    }

    private func download(_ job: VideoJob, into dir: URL, headers: [String: String], subtitleConfig: SubtitlePolishConfig, update: @escaping @Sendable (VideoJob) -> Void) {
        var first = job
        first.filePath = nil
        first.subtitleNotice = nil
        first.subtitleResultStatus = nil
        first.subtitleDidTranslate = nil
        first.subtitleOutputPath = nil
        first.subtitleProcessing = nil
        first.error = nil
        first.stage = .preparing
        update(first)
        let state = JobState(first)
        if Self.siteName(job.url) == "豆瓣", first.thumbnailURL == nil {
            let pageURL = job.url
            DispatchQueue.global(qos: .utility).async {
                guard let thumb = Self.fetchDoubanThumbnail(for: pageURL),
                      let updated = state.apply("SDTHUMB " + thumb) else { return }
                update(updated)
            }
        }
        guard let bin = downloader() else {
            update(state.fail(L("视频下载组件不可用，请重新安装应用后重试")))
            return
        }

        let options = job.options ?? VideoOptions()
        let youtube = Self.isYouTube(job.url)
        let jsRuntime = prepareRuntime(youtube)
        let temporaryCookies = Self.temporaryCookieFile(headers, for: job.url)
        defer { if let temporaryCookies { try? FileManager.default.removeItem(at: temporaryCookies) } }
        // 同一任务始终使用同一份组件检测结果，避免后台安装完成时，格式选择与合并工具不一致。
        let ffmpeg = ffmpegPath()
        let common = Self.requestArguments(for: job.url, headers: headers, cookies: temporaryCookies, jsRuntime: jsRuntime, ffmpeg: ffmpeg)

        let tempDir = Self.tempDirectory(for: job.id, in: dir)
        defer {
            let cancelled = lock.withLock { transfers[job.id]?.cancelled == true }
            if cancelled {
                Self.cleanupTempDirectory(tempDir)
            }
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // YouTube：最多 1 次网络/签名重试（TLS/连接断流时自动切 IPv4）+ 最多 1 次登录态兜底重试；
            // 其他视频站：遇到瞬时 TLS/连接断流也自动切 IPv4 重试 1 次。
            let maxAttempts = youtube ? 3 : 2
            var useLogin = false
            var forceIPv4 = false
            var networkRetryLeft = true
            for attempt in 0..<maxAttempts {
                let loginArgs = useLogin ? SiteCookies.youtubeFallbackArguments() : []
                let ipv4Args = forceIPv4 ? ["--force-ipv4"] : []
                let assistLeft = youtube && !useLogin && !SiteCookies.youtubeFallbackArguments().isEmpty
                state.setRetryCapabilities(network: networkRetryLeft, loginAssist: assistLeft)
                let canRetry = attempt < maxAttempts - 1 && (networkRetryLeft || assistLeft)
                let proxy = youtube ? LocalProxy.youtubeYtdlpArguments() : LocalProxy.ytdlpArguments(for: job.url)
                let completed = try downloadAttempt(bin, job: job, into: dir, tempDir: tempDir, options: options, common: common + loginArgs + ipv4Args + proxy, hasFFmpeg: ffmpeg != nil,
                                                    state: state, subtitleConfig: subtitleConfig, canRetry: canRetry, update: update)
                if completed { return }
                if assistLeft && state.blockedByBotCheck {
                    useLogin = true
                } else {
                    if state.blockedByConnectionError { forceIPv4 = true }
                    networkRetryLeft = false
                }
                state.beginRetry()
            }
        } catch is CancellationError {
            Self.cleanupTempDirectory(tempDir)
            update(state.fail(L("下载已取消")))
        } catch {
            update(state.fail(error.localizedDescription))
        }
    }

    private static func requestArguments(for url: String, headers: [String: String], cookies: URL?, jsRuntime: String?, ffmpeg: String?) -> [String] {
        var args = ["--no-playlist", "--newline", "--no-colors", "--encoding", "utf-8"]
        if let idx = xVideoIndex(in: url) {
            args += ["--playlist-items", "\(idx)"]
        }
        if isYouTube(url) { args += ["--ignore-config", "--abort-on-unavailable-fragments"] }
        else if ffmpeg == nil { args += ["--ignore-config"] }
        // Vimeo 的 JSON 元数据接口会校验浏览器 TLS 指纹，否则即使带上登录 Cookie 也会返回 403。
        if SiteCookies.site(of: url) == "vimeo" { args += ["--impersonate", "chrome"] }
        args += SiteCookies.ytdlpArguments(for: url)
        args += safeRequestArguments(headers)
        if let cookies { args += ["--cookies", cookies.path] }
        if let ffmpeg {
            args += ["--ffmpeg-location", URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path]
        }
        if let js = jsRuntime {
            args += ["--no-js-runtimes", "--js-runtimes", js]
        }
        return args
    }

    /// X 推文显式指定 /video/N 时提取编号，配合 --playlist-items N 确保不顺带下载引用推文视频。
    static func xVideoIndex(in rawURL: String) -> Int? {
        guard let url = URL(string: rawURL),
              let host = url.host?.lowercased(),
              host == "x.com" || host.hasSuffix(".x.com") || host == "twitter.com" || host.hasSuffix(".twitter.com") else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 5,
              parts[parts.count - 2].lowercased() == "video",
              let idx = Int(parts[parts.count - 1]), idx > 0 else { return nil }
        return idx
    }

    static func doubanThumbnailURL(in html: String) -> String? {
        let patterns = [
            #""thumbnailUrl"\s*:\s*"(https?:\\?/\\?/[^"]+)""#,
            #"https?://img\d+\.doubanio\.com/img/trailer/[^"'\s<>]+"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) else { continue }
            let captureIndex = match.numberOfRanges > 1 ? 1 : 0
            guard let range = Range(match.range(at: captureIndex), in: html) else { continue }
            let raw = html[range].replacingOccurrences(of: #"\/"#, with: "/")
            if let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url.absoluteString
            }
        }
        return nil
    }

    private static func fetchDoubanThumbnail(for rawURL: String) -> String? {
        guard let url = URL(string: rawURL) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        final class Box: @unchecked Sendable { var html: String? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data, !data.isEmpty {
                box.html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 8)
        guard let html = box.html else { return nil }
        return doubanThumbnailURL(in: html)
    }

    static let tempDirectoryPrefix = ".shandian-video-"

    /// 同盘隐藏暂存目录：yt-dlp 的分片 .part / .ytdl 和合并中间文件全放这里，下载完成后再瞬时移入目标目录。
    static func tempDirectory(for jobID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(tempDirectoryPrefix + jobID.uuidString, isDirectory: true)
    }

    static func outputArguments(home: URL, temp: URL, template: String) -> [String] {
        ["-P", "home:\(home.path)", "-P", "temp:\(temp.path)", "-o", template]
    }

    static func cleanupTempDirectory(_ tempDir: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempDir.path) else { return }
        // 安全校验：只删除符合 .shandian-video-<UUID> 命名的真实目录，绝不误删符号链接或用户目录。
        let name = tempDir.lastPathComponent
        guard name.hasPrefix(tempDirectoryPrefix),
              UUID(uuidString: String(name.dropFirst(tempDirectoryPrefix.count))) != nil,
              let values = try? tempDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false else { return }
        try? fm.removeItem(at: tempDir)
    }

    static func cleanupTempDirectory(for jobID: UUID, in directory: URL) {
        cleanupTempDirectory(tempDirectory(for: jobID, in: directory))
    }

    /// 启动时清理无对应未完成任务的残留暂存目录（如异常强退或任务已删除后遗留）。
    static func pruneOrphanTempDirectories(in directories: [URL], keeping activeJobIDs: Set<UUID>) {
        let fm = FileManager.default
        var visited = Set<String>()
        for dir in directories {
            let key = dir.standardizedFileURL.path
            guard visited.insert(key).inserted,
                  let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else { continue }
            for entry in entries {
                let name = entry.lastPathComponent
                guard name.hasPrefix(tempDirectoryPrefix),
                      let id = UUID(uuidString: String(name.dropFirst(tempDirectoryPrefix.count))),
                      !activeJobIDs.contains(id),
                      let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink == false else { continue }
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// 返回 false 时由调用者重新提取一次签名地址；成品由正常完成流程处理。
    private func downloadAttempt(_ bin: String, job: VideoJob, into dir: URL, tempDir: URL, options: VideoOptions,
                                 common: [String], hasFFmpeg: Bool, state: JobState, subtitleConfig: SubtitlePolishConfig,
                                 canRetry: Bool, update: @escaping @Sendable (VideoJob) -> Void) throws -> Bool {
        var arguments = options.arguments(for: job.url, hasFFmpeg: hasFFmpeg)
        let input = ["--", YouTubeVideoLink(job.url)?.downloadInput ?? job.url]
        let output = Self.outputArguments(home: dir, temp: tempDir, template: options.outputTemplate(for: job.url))
        let explicitSubtitles = options.explicitSingleSubtitleRequest == true
        let wantsSubtitles = options.subtitles && (Self.isYouTube(job.url) || explicitSubtitles)
            && (!options.audioOnly || explicitSubtitles)
        if wantsSubtitles && explicitSubtitles { arguments = options.withoutSubtitles.arguments(for: job.url, hasFFmpeg: hasFFmpeg) }
        if wantsSubtitles {
            let metadata = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-video-\(job.id).json")
            defer { try? FileManager.default.removeItem(at: metadata) }
            let status = try run(bin, common + arguments + ["--dump-json", "--write-auto-subs", "--sub-langs", "__none__"] + input,
                                 id: job.id, state: state, output: nil)
            guard status.code == 0 else {
                if canRetry && state.shouldRetryYouTube { return false }
                // 验证、权限、限流和已耗尽的网络重试不是字幕缺失，不能再请求一次视频。
                if Self.isYouTube(job.url), !state.canFallBackAfterMetadataFailure {
                    update(state.finish(ok: false))
                    return true
                }
                if options.explicitSingleSubtitleRequest == true {
                    if Self.isYouTube(job.url) { state.beginRetry() }
                    return try downloadMedia(bin, common + options.withoutSubtitles.arguments(for: job.url, hasFFmpeg: hasFFmpeg) + output + input,
                                             id: job.id, rootDir: dir, tempDir: tempDir, state: state, subtitleConfig: subtitleConfig,
                                             wantsYouTubeSubtitles: true, hasTrack: false, canRetry: canRetry, update: update)
                }
                update(state.finish(ok: false))
                return true
            }
            try PrivateFile.write(status.data, to: metadata)
            let subtitles = Self.youtubeSubtitleArguments(metadata: status.data)
            arguments += subtitles
            // AI 翻译使用外挂字幕，避免播放器优先使用内嵌的英文轨。
            if !subtitles.isEmpty && !options.audioOnly && options.subtitleMode != .translate && hasFFmpeg {
                arguments += ["--embed-subs"]
            }
            let destination = subtitles.isEmpty && options.explicitSingleSubtitleRequest != true
                ? Self.outputArguments(home: dir, temp: tempDir, template: options.withoutSubtitles.outputTemplate) : output
            return try downloadMedia(bin, common + arguments + destination + ["--load-info-json", metadata.path],
                                     id: job.id, rootDir: dir, tempDir: tempDir, state: state, subtitleConfig: subtitleConfig,
                                     wantsYouTubeSubtitles: true, hasTrack: !subtitles.isEmpty, canRetry: canRetry, update: update)
        }
        return try downloadMedia(bin, common + arguments + output + input, id: job.id, rootDir: dir, tempDir: tempDir, state: state,
                                 subtitleConfig: subtitleConfig, wantsYouTubeSubtitles: false, hasTrack: false,
                                 canRetry: canRetry, update: update)
    }

    /// 对下载器只认本次全新建出的专属目录，以及实际要求的那一条语言轨。
    /// 已有目录中的外挂字幕可能是用户手工放入的，不能单凭文件名把它收起来。
    struct SubtitleDownloadScope {
        private let root: URL
        private let existing: Set<String>
        private let requested: Set<String>

        init?(root: URL, arguments: [String]) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
            self.root = root.standardizedFileURL
            existing = Set(names.map { $0.lowercased() })
            if let index = arguments.lastIndex(of: "--sub-langs"), index + 1 < arguments.count {
                requested = Set(arguments[index + 1].lowercased().split(separator: ",").map(String.init))
            } else { requested = [] }
        }

        func isNewFolder(for video: URL) -> Bool {
            let folder = video.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().standardizedFileURL == root,
                  !existing.contains(folder.lastPathComponent.lowercased()),
                  folder.lastPathComponent == video.deletingPathExtension().lastPathComponent,
                  let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink == false
        }

        func original(video: URL, subtitle: URL?) -> SubtitlePolisher.GeneratedEnglish? {
            guard let subtitle, isNewFolder(for: video) else { return nil }
            let tag = subtitle.deletingPathExtension().lastPathComponent
                .dropFirst(video.deletingPathExtension().lastPathComponent.count + 1).lowercased()
            guard requested.contains(tag) else { return nil }
            return .init(video: video, created: subtitle)
        }
    }

    private func downloadMedia(_ bin: String, _ args: [String], id: UUID, rootDir: URL, tempDir: URL, state: JobState, subtitleConfig: SubtitlePolishConfig,
                               wantsYouTubeSubtitles: Bool, hasTrack: Bool, canRetry: Bool,
                               update: @escaping @Sendable (VideoJob) -> Void) throws -> Bool {
        var progress = [
            "--progress", "--concurrent-fragments", "4",
            "--print", "before_dl:SDITEM %(playlist_index)s %(playlist_count)s",
            "--print", "before_dl:SDTITLE %(title)s",
            "--print", "before_dl:SDMEDIAID %(id)s",
            "--print", "before_dl:SDUPLOADER %(uploader,channel).220j",
            "--print", "before_dl:SDFMT %(format_id)s",
            "--print", "before_dl:SDSIZE %(filesize)s %(requested_formats.0.filesize)s %(requested_formats.1.filesize)s",
            "--print", "before_dl:SDTHUMB %(thumbnail)s",
            "--print", "before_dl:SDISLIVE %(is_live)s",
            "--print", "before_dl:SDDEST %(filename)s",
            "--print", "after_move:SDFILE %(filepath)s",
            "--progress-template", "download:SDPROG %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.fragment_index)s %(progress.fragment_count)s %(progress.status)s",
        ]
        if VideoSmartNamer.isXPost(args.last ?? "") {
            progress += ["--print", "before_dl:SDXPOST %(description).2048j"]
        }
        let translates = state.requestsTranslation
        let scope = translates ? SubtitleDownloadScope(root: rootDir, arguments: args) : nil
        if translates { progress.append("--no-overwrites") }
        let result = try run(bin, progress + args, id: id, state: state, output: { line in
            let job = state.apply(line)
            if line.hasPrefix("SDPROG "), let phase = line.split(separator: " ").last {
                self.setPauseEligible(id, phase == "downloading" && state.canPauseDownload)
            } else if line.hasPrefix("SDFMT ") || line.hasPrefix("SDFILE ") || line.hasPrefix("SDISLIVE ") {
                self.setPauseEligible(id, false)
            }
            if let job { update(job) }
        })
        if result.code != 0 && canRetry && state.shouldRetryYouTube { return false }
        let stoppedToSave = lock.withLock { transfers[id]?.stoppingToSave == true }
        if stoppedToSave {
            finalizeStoppedLiveRecording(state: state, rootDir: rootDir, tempDir: tempDir)
        }
        var finished = state.finish(ok: result.code == 0 || stoppedToSave)
        if finished.state == .done {
            Self.cleanupTempDirectory(tempDir)
        }
        if finished.state == .done && (VideoSmartNamer.isXPost(finished.url) || finished.site == "Instagram"),
           state.allCompletedFilePaths.count > 1 {
            guard lock.withLock({ transfers[id]?.cancelled == false }) else { throw CancellationError() }
            let quotedHint = finished.site == "X" ? finished.suggestedTitle.map(VideoSmartNamer.splitQuotedHint) : nil
            let smartRaw = quotedHint.map { hint in hint.author.map { "\($0) - \(hint.body)" } ?? hint.body } ?? state.extractedTitle ?? finished.title
            let smartStem = VideoSmartNamer.smartFileStem(rawTitle: smartRaw,
                                                          url: finished.url, config: subtitleConfig,
                                                          postDescription: quotedHint?.body ?? state.xPostDescription,
                                                          uploader: quotedHint?.author ?? state.mediaUploader,
                                                          translatedVideo: finished.options?.subtitleMode == .translate)
            let bundleTitle = smartStem ?? finished.title
            if let grouped = Self.bundlePostFiles(state.allCompletedFilePaths, title: bundleTitle, root: rootDir, renameItems: smartStem != nil) {
                finished.filePath = grouped.folder.path
                finished.title = grouped.folder.lastPathComponent
                finished.total = grouped.size
                finished.downloaded = grouped.size
                finished.mediaItemIndex = nil
            }
            if finished.options?.explicitSingleSubtitleRequest == true || finished.options?.needsBilingualASR == true {
                finished.subtitleNotice = L("本次下载包含多个视频，暂不自动生成字幕，可在文件夹内对单个视频单独翻译。")
                finished.subtitleResultStatus = .skipped
            }
            update(finished)
            return true
        }
        if finished.state == .done, finished.options?.audioOnly != true, let path = finished.filePath {
            ensureMacCompatibleMP4(video: URL(fileURLWithPath: path), id: id, state: state, finished: finished, update: update)
            if let size = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                finished.total = Int64(size)
                finished.downloaded = Int64(size)
            }
        }
        let freshFolder = finished.filePath.map { scope?.isNewFolder(for: URL(fileURLWithPath: $0)) == true } ?? false
        let canRename = !translates || freshFolder
        // Only rename the newly verified output; retain the identity used to prevent cross-post reuse.
        if canRename, finished.state == .done, finished.site == "Facebook", let path = finished.filePath {
            if VideoSmartNamer.facebookTitleNeedsLookup(finished.title, url: finished.url),
               let title = facebookPublicTitle(bin: bin, url: finished.url) {
                finished.title = title
            }
            let file = URL(fileURLWithPath: path)
            let stem = file.deletingPathExtension().lastPathComponent
            let suffix = stem.range(of: #" \[fb-[0-9]+\]$"#, options: .regularExpression)
            if let suffix {
                var compactTitle = finished.title
                while compactTitle.utf8.count > 175 { compactTitle.removeLast() }
                let cleanStem = compactTitle + String(stem[suffix])
                let renamed = VideoSmartNamer.renameIfNeeded(video: file, newStem: cleanStem, rootDir: rootDir)
                finished.filePath = renamed.path
            }
        }
        guard lock.withLock({ transfers[id]?.cancelled == false }) else { throw CancellationError() }
        if canRename, finished.state == .done, finished.site != "Facebook", let path = finished.filePath,
           let smartStem = { () -> String? in
               let quotedHint = finished.site == "X" ? finished.suggestedTitle.map(VideoSmartNamer.splitQuotedHint) : nil
               let raw = quotedHint.map { hint in hint.author.map { "\($0) - \(hint.body)" } ?? hint.body } ?? state.extractedTitle ?? finished.title
               return VideoSmartNamer.smartFileStem(rawTitle: raw, url: finished.url, config: subtitleConfig,
                                                    postDescription: quotedHint?.body ?? state.xPostDescription,
                                                    uploader: quotedHint?.author ?? state.mediaUploader,
                                                    translatedVideo: finished.options?.subtitleMode == .translate)
           }() {
            guard lock.withLock({ transfers[id]?.cancelled == false }) else { throw CancellationError() }
            let renamed = VideoSmartNamer.renameIfNeeded(video: URL(fileURLWithPath: path), newStem: smartStem, rootDir: rootDir)
            finished.filePath = renamed.path
            finished.title = renamed.deletingPathExtension().lastPathComponent
        }
        let explicit = finished.options?.explicitSingleSubtitleRequest == true
        let transcribe = finished.options?.needsBilingualASR == true
        guard finished.state == .done, explicit || finished.options?.subtitles == true || transcribe,
              explicit || finished.options?.audioOnly == false, let path = finished.filePath else {
            update(finished)
            return true
        }
        let video = URL(fileURLWithPath: path)
        if translates && SubtitlePolisher.sharesSubtitleName(video) {
            finished.subtitleNotice = SubtitlePolisher.nameConflictMessage
            finished.subtitleResultStatus = .warning
            update(finished)
            return true
        }
        var subtitle = SubtitlePolisher.findSubtitle(for: video)
        var generatedEnglish = freshFolder ? scope?.original(video: video, subtitle: subtitle) : nil
        let checkMovieSubtitles = finished.options?.subtitles == true
            && MovieSubtitleLookup.Release(video.lastPathComponent) != nil
        let requestedSubtitleMode = finished.options?.subtitleMode ?? .original
        if (checkMovieSubtitles || explicit) && subtitle == nil, finished.options?.audioOnly != true {
            subtitle = SubtitlePolisher.extractEmbeddedSubtitle(for: video, preferForeign: requestedSubtitleMode == .translate,
                                                               requireNewFile: true,
                                                               isCancelled: { self.lock.withLock { self.transfers[id]?.cancelled != false } })
            if let subtitle { generatedEnglish = .init(video: video, created: subtitle) }
        }
        if explicit, requestedSubtitleMode == .translate {
            if let bilingual = SubtitlePolisher.editingSRTSource(for: video),
               let content = try? String(contentsOf: bilingual, encoding: .utf8),
               !SubtitlePolisher.parseASSPlainText(content).isEmpty {
                finished.subtitleNotice = L("已使用已有双语字幕")
                finished.subtitleResultStatus = .success
                finished.subtitleOutputPath = bilingual.path
                update(finished)
                return true
            }
            if !subtitleConfig.isConfiguredForAI {
                finished.subtitleNotice = subtitleConfig.skippedOnline
                    ? L("媒体已下载，已跳过在线翻译。原字幕如有已保留，可在「视频字幕」中启用密钥后重试。")
                    : L("媒体已下载，AI 字幕服务未配置；已有原字幕已保留。")
                finished.subtitleResultStatus = .warning
                update(finished)
                return true
            }
        }
        if transcribe && subtitle == nil {
            if explicit, let ffprobe = MediaRuntime.ffprobePath,
               let probe = try? run(ffprobe, ["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=index",
                                               "-of", "csv=p=0", video.path], id: id, state: state, output: nil),
               probe.code == 0, String(decoding: probe.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finished.subtitleNotice = L("媒体已下载，没有音轨，无法生成字幕。")
                finished.subtitleResultStatus = .skipped
                update(finished)
                return true
            }
            if explicit && transcriptionTools() == nil {
                finished.subtitleNotice = L("媒体已下载，没有原字幕；请在「视频字幕」设置中配置本机转写。")
                finished.subtitleResultStatus = .warning
                update(finished)
                return true
            }
            // 视频文件已下载完成，直接留在「已完成」原卡片上就地显示语音转写进度，不再退回「正在下载」。
            var working = finished
            working.state = .done
            working.stage = .transcribing
            working.speed = 0
            working.progress = 0.05
            working.subtitleProcessing = true
            working.subtitleNotice = L("正在提取音轨…")
            update(working)

            let baseWorking = working
            let outcome = transcriptionTools().flatMap { tools in
                try? SubtitleTranscriber.transcribe(video, tools: tools, allowChinese: explicit, isCancelled: { self.lock.withLock { self.transfers[id]?.cancelled != false } }) { executable, args in
                    try self.run(executable, args, id: id, state: state, output: { _ in }, onStderr: { line in
                        guard let pct = SubtitleTranscriber.parseWhisperProgress(line: line) else { return }
                        var live = baseWorking
                        live.progress = max(0.05, min(0.99, 0.05 + pct * 0.94))
                        live.subtitleNotice = L("本地识别语音中…")
                        update(live)
                    }).code == 0
                }
            }
            switch outcome {
            case .generated(let file):
                subtitle = file
                generatedEnglish = .init(video: video, created: file)
            case .noSpeech:
                finished.subtitleNotice = L("媒体已下载，未检测到可转写的对白。")
                finished.subtitleResultStatus = .skipped
                update(finished)
                return true
            case .skippedChinese:
                finished.stage = nil
                finished.subtitleProcessing = nil
                finished.subtitleNotice = L("识别到中文原声，已跳过双语字幕。")
                finished.subtitleResultStatus = .skipped
                update(finished)
                return true
            case nil:
                finished.stage = nil
                finished.subtitleProcessing = nil
                finished.subtitleNotice = L("视频已下载，未能从原声生成字幕。")
                finished.subtitleResultStatus = .warning
                update(finished)
                return true
            }
        }
        if wantsYouTubeSubtitles && subtitle == nil {
            finished.subtitleNotice = explicit ? L("媒体已下载，未获取到原字幕。")
                : (hasTrack ? L("视频已下载，字幕下载失败") : L("视频已下载，未获取到原文字幕轨"))
            finished.subtitleResultStatus = .warning
        }
        if explicit && requestedSubtitleMode == .original && subtitle == nil && finished.subtitleResultStatus == nil {
            finished.subtitleNotice = L("媒体已下载，未获取到原字幕。")
            finished.subtitleResultStatus = .warning
        }
        var effectiveConfig = subtitleConfig
        if explicit && requestedSubtitleMode == .translate {
            effectiveConfig.bilingual = true
            effectiveConfig.allowsDeepSeekSubtitleReview = false
        }
        let config = effectiveConfig
        let mode = requestedSubtitleMode
        if subtitle == nil && mode == .translate && finished.subtitleResultStatus == nil {
            finished.subtitleNotice = L("视频已下载，但没有原字幕。可在设置中配置本地语音转写。")
            finished.subtitleResultStatus = .warning
        }
        if subtitle != nil && mode.isAI {
            // 视频文件已下完，直接在「已完成」原卡片上就地显示翻译进度条，不再占着「正在下载」。
            var translating = finished
            translating.state = .done
            translating.stage = .translating
            translating.speed = 0
            translating.progress = 0.05
            translating.subtitleProcessing = true
            translating.subtitleNotice = L("提取术语中…")
            update(translating)

            let createdSource = generatedEnglish
            let baseTranslating = translating
            let finalJob = finished
            processSubtitles(id: id) {
                let summary = await SubtitlePolisher.process(
                    videoURL: video, config: config, mode: mode, chineseEnglish: transcribe && !explicit,
                    translateChineseSource: explicit && requestedSubtitleMode == .translate,
                    generatedEnglish: createdSource, reuseOnlineChineseWithOriginal: checkMovieSubtitles, progress: { completed, total in
                    var job = baseTranslating
                    job.progress = max(0.05, min(0.99, Double(completed) / Double(max(1, total))))
                    job.subtitleNotice = "\(completed * 100 / max(1, total))%"
                    update(job)
                })
                guard !Task.isCancelled else { return }
                var done = finalJob
                done.state = .done
                done.stage = nil
                done.progress = 1.0
                done.subtitleProcessing = nil
                done.subtitleNotice = summary?.message ?? L("字幕文件无法处理，已保留原文")
                done.subtitleResultStatus = summary?.status ?? .warning
                done.subtitleDidTranslate = summary?.playsTranslationSound
                done.subtitleOutputPath = summary?.outputURL?.path
                update(done)
            }
            return true
        }
        update(finished)
        if subtitle != nil && (config.autoCleanStructure || (checkMovieSubtitles && mode == .original)) {
            let downloaded = finished
            processSubtitles(id: id) {
                let summary = await SubtitlePolisher.process(
                    videoURL: video, config: config, mode: mode,
                    reuseOnlineChineseWithOriginal: checkMovieSubtitles
                )
                guard !Task.isCancelled else { return }
                var processed = downloaded
                processed.subtitleProcessing = nil
                processed.subtitleNotice = summary?.message ?? L("字幕文件无法处理，已保留原文")
                processed.subtitleResultStatus = summary?.status ?? .warning
                processed.subtitleDidTranslate = summary?.playsTranslationSound
                processed.subtitleOutputPath = summary?.outputURL?.path
                update(processed)
            }
        }
        return true
    }

    static func bundlePostFiles(_ paths: [String], title: String, root: URL, renameItems: Bool = false) -> (folder: URL, size: Int64)? {
        let fm = FileManager.default
        let root = root.resolvingSymlinksInPath()
        let scopedPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var seen = Set<String>()
        let orderedPaths = paths.filter { seen.insert($0).inserted }
        let urls = orderedPaths.map { URL(fileURLWithPath: $0) }
        guard urls.count > 1 else { return nil }
        var size: Int64 = 0
        for url in urls {
            guard url.resolvingSymlinksInPath().path.hasPrefix(scopedPrefix),
                  let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  v.isRegularFile == true, v.isSymbolicLink == false,
                  let count = v.fileSize, count > 0, size <= Int64.max - Int64(count) else { return nil }
            size += Int64(count)
        }
        let clean = title.replacingOccurrences(of: #"[/\\:*?"<>|\p{Cc}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var stem = clean.isEmpty || clean.hasPrefix(".") ? "多视频合集" : String(clean.prefix(100))
        while stem.utf8.count > 160 { stem.removeLast() }
        for suffix in 1...100 {
            let folder = root.appendingPathComponent(suffix == 1 ? stem : "\(stem) (\(suffix))", isDirectory: true)
            guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else {
                if fm.fileExists(atPath: folder.path) { continue }
                return nil
            }
            var moved: [(URL, URL)] = []
            do {
                for (index, file) in urls.enumerated() {
                    let ext = file.pathExtension
                    let base = renameItems ? "\(stem) - \(index + 1)" : file.deletingPathExtension().lastPathComponent
                    let name = ext.isEmpty ? base : "\(base).\(ext)"
                    var destination = folder.appendingPathComponent(name)
                    var serial = 2
                    while fm.fileExists(atPath: destination.path) {
                        destination = folder.appendingPathComponent(ext.isEmpty ? "\(base) (\(serial))" : "\(base) (\(serial)).\(ext)")
                        serial += 1
                    }
                    try fm.moveItem(at: file, to: destination)
                    moved.append((file, destination))
                }
                return (folder, size)
            } catch {
                for (original, movedFile) in moved.reversed() { try? fm.moveItem(at: movedFile, to: original) }
                if (try? fm.contentsOfDirectory(atPath: folder.path).isEmpty) == true { try? fm.removeItem(at: folder) }
                return nil
            }
        }
        return nil
    }

    /// 兜底检查：若平台确实只提供了 VP9 / AV1 并被封装进 MP4，用 Mac 硬件编码转为标准 H.264 MP4，保证访达出缩略图、QuickTime 直接播。
    private func ensureMacCompatibleMP4(video: URL, id: UUID, state: JobState, finished: VideoJob, update: @escaping @Sendable (VideoJob) -> Void) {
        guard video.pathExtension.lowercased() == "mp4", let ffmpeg = ffmpegPath() else { return }
        let fm = FileManager.default
        guard let ffprobe = MediaRuntime.ffprobePath,
              URL(fileURLWithPath: ffprobe).deletingLastPathComponent().path == URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path,
              let origSize = try? video.resourceValues(forKeys: [.fileSizeKey]).fileSize, origSize >= 65_536 else { return }
        guard let probe = try? run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name", "-of", "default=nw=1:nk=1", video.path],
                                   id: id, state: state, output: nil),
              probe.code == 0,
              let codec = String(data: probe.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              codec == "vp9" || codec == "av1" else { return }

        var converting = finished
        converting.state = .running
        converting.stage = .converting
        converting.speed = 0
        update(converting)

        let tmp = video.deletingLastPathComponent().appendingPathComponent(".\(video.deletingPathExtension().lastPathComponent).h264.\(UUID().uuidString.prefix(8)).mp4")
        defer { try? fm.removeItem(at: tmp) }
        let hwArgs = ["-y", "-nostdin", "-v", "error", "-i", video.path, "-map", "0:v:0", "-map", "0:a?",
                      "-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", tmp.path]
        var ok = (try? run(ffmpeg, hwArgs, id: id, state: state, output: nil).code) == 0
        if !ok {
            let swArgs = ["-y", "-nostdin", "-v", "error", "-i", video.path, "-map", "0:v:0", "-map", "0:a?",
                          "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", tmp.path]
            ok = (try? run(ffmpeg, swArgs, id: id, state: state, output: nil).code) == 0
        }
        if ok, let newSize = try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize, newSize >= 65_536 {
            _ = try? fm.replaceItemAt(video, withItemAt: tmp)
        }
    }

    /// Only try public metadata for an exact video whose existing title was unusable.
    private func facebookPublicTitle(bin: String, url: String) -> String? {
        guard LinkKind.facebookVideoID(url) != nil else { return nil }
        let probe = VideoJob(url: url, title: url, site: "Facebook")
        lock.withLock { transfers[probe.id] = Transfer() }
        let timeout = DispatchWorkItem { self.cancel(probe.id) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeout)
        defer {
            timeout.cancel()
            lock.withLock { transfers[probe.id] = nil }
        }
        let args = ["--ignore-config", "--no-playlist", "--simulate", "--socket-timeout", "3",
                    "--extractor-retries", "0", "--retries", "0", "--dump-single-json"]
                    + LocalProxy.ytdlpArguments(for: url) + ["--", url]
        guard let result = try? run(bin, args, id: probe.id, state: JobState(probe), output: nil),
              result.code == 0 else { return nil }
        return VideoSmartNamer.facebookPublicTitle(from: result.data, matching: url)
    }

    private func run(_ bin: String, _ args: [String], id: UUID, state: JobState,
                     output: (@Sendable (String) -> Void)?,
                     onStderr: (@Sendable (String) -> Void)? = nil) throws -> (code: Int32, data: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        // 只允许显式指定且已检查的媒体工具。没有可用工具时走单文件，不能从旧 PATH 降级。
        env["PATH"] = "/usr/bin:/bin"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try lock.withLock {
            guard let transfer = transfers[id], !transfer.cancelled else { throw CancellationError() }
            try process.run()
            transfer.process = process
        }

        // 消费两个管道直到 EOF，确保退出前的成品路径和报错都已读取。
        let errors = DispatchGroup()
        errors.enter()
        DispatchQueue.global(qos: .utility).async {
            Self.readLines(stderr.fileHandleForReading) { line in
                state.recordDiagnostic(line)
                onStderr?(line)
            }
            errors.leave()
        }
        let data: Data
        if let output {
            Self.readLines(stdout.fileHandleForReading, consume: output)
            data = Data()
        } else {
            data = stdout.fileHandleForReading.readDataToEndOfFile()
        }
        process.waitUntilExit()
        errors.wait()
        try lock.withLock {
            guard let transfer = transfers[id], !transfer.cancelled else { throw CancellationError() }
            transfer.process = nil
            transfer.pauseEligible = false
            transfer.pausedGroup = nil
        }
        return (process.terminationStatus, data)
    }

    private static func readLines(_ handle: FileHandle, consume: (String) -> Void) {
        var pending = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            let lines = pending.split(separator: 10, omittingEmptySubsequences: false)
            for line in lines.dropLast() {
                consume(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines))
            }
            pending = Data(lines.last ?? Data())
        }
        if !pending.isEmpty { consume(String(decoding: pending, as: UTF8.self)) }
    }

    /// 仅转交浏览器标识及去掉参数的来源地址；Cookie 和授权头不写入进程参数或任务记录。
    static func safeRequestArguments(_ headers: [String: String]) -> [String] {
        var result: [String] = []
        if let value = headers.first(where: { $0.key.lowercased() == "referer" })?.value,
           !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
           var parts = URLComponents(string: value),
           ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host != nil {
            parts.query = nil; parts.fragment = nil; parts.user = nil; parts.password = nil
            if let referer = parts.url?.absoluteString { result += ["--referer", referer] }
        }
        if let agent = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value,
           !agent.isEmpty, agent.utf8.count <= 1024,
           !agent.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            result += ["--user-agent", agent]
        }
        return result
    }

    /// Netscape Cookie 文件严格限定为当前 URL 的主机；文件只在下载期间存在，权限为 0600。
    /// YouTube 公开视频带浏览器 Cookie 但无 PO Token 时，YouTube 会屏蔽视频流导致 Requested format is not available，因此跳过 YouTube。
    static func temporaryCookieFile(_ headers: [String: String], for rawURL: String) -> URL? {
        guard let raw = headers.first(where: { $0.key.lowercased() == "cookie" })?.value,
              raw.utf8.count <= 65536, let url = URL(string: rawURL), let host = url.host,
              !isYouTube(rawURL),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              !host.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let forbidden = CharacterSet.controlCharacters
        let allowedName = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        let secure = url.scheme?.lowercased() == "https" ? "TRUE" : "FALSE"
        var lines = ["# Netscape HTTP Cookie File"]
        for pair in raw.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ allowedName.contains($0) }),
                  !value.unicodeScalars.contains(where: { forbidden.contains($0) }) else { continue }
            lines.append("\(host)\tFALSE\t/\t\(secure)\t0\t\(name)\t\(value)")
        }
        guard lines.count > 1 else { return nil }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-cookies-\(UUID().uuidString).txt")
        let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
            try handle.close()
            return path
        } catch {
            try? handle.close(); try? FileManager.default.removeItem(at: path); return nil
        }
    }

    enum PauseAvailability { case unavailable, running, paused }

    private func setPauseEligible(_ id: UUID, _ eligible: Bool) {
        lock.withLock { transfers[id]?.pauseEligible = eligible }
    }

    func pauseAvailability(_ id: UUID) -> PauseAvailability {
        lock.withLock {
            guard let transfer = transfers[id], !transfer.cancelled, !transfer.stoppingToSave,
                  let process = transfer.process, process.isRunning else { return .unavailable }
            if transfer.pausedGroup != nil { return .paused }
            let pid = process.processIdentifier
            return transfer.pauseEligible && pid > 1 && getpgid(pid) == pid ? .running : .unavailable
        }
    }

    @discardableResult func setPaused(_ id: UUID, paused: Bool) -> Bool {
        lock.withLock {
            guard let transfer = transfers[id], !transfer.cancelled, !transfer.stoppingToSave,
                  let process = transfer.process, process.isRunning else { return false }
            if !paused { return Self.continuePaused(transfer) }
            if transfer.pausedGroup != nil { return true }
            let pid = process.processIdentifier
            // Foundation 在 macOS 给子进程单独进程组；不属于独立组就拒绝，不能暂停本 App。
            guard transfer.pauseEligible, pid > 1, getpgid(pid) == pid, kill(-pid, SIGSTOP) == 0 else { return false }
            transfer.pausedGroup = pid
            return true
        }
    }

    private static func continuePaused(_ transfer: Transfer) -> Bool {
        guard let group = transfer.pausedGroup else { return false }
        guard kill(-group, SIGCONT) == 0 else { return false }
        transfer.pausedGroup = nil
        return true
    }

    private static func terminateTransfer(_ transfer: Transfer) {
        if let group = transfer.pausedGroup {
            // 先把终止信号排队，再唤醒；否则已暂停的进程可能永远收不到终止。
            _ = kill(-group, SIGTERM)
            _ = continuePaused(transfer)
        } else if let process = transfer.process, process.isRunning { process.terminate() }
    }

    func stopAndSave(_ id: UUID) {
        lock.withLock {
            guard let transfer = transfers[id] else { return }
            transfer.stoppingToSave = true
            _ = Self.continuePaused(transfer)
            if let process = transfer.process, process.isRunning { process.interrupt() }
        }
    }

    /// 解析直播录制停止时的最终输出路径与已录下的 .part（或完整中间）文件路径，兼容 yt-dlp 的 -P temp: 目录。
    static func resolveLiveRecordingPaths(planned: String, rootDir: URL, tempDir: URL) -> (destination: String, source: String?) {
        let fm = FileManager.default
        let stdPlanned = URL(fileURLWithPath: planned).standardizedFileURL
        let stdRoot = rootDir.standardizedFileURL
        let stdTemp = tempDir.standardizedFileURL
        let tempPrefix = stdTemp.path.hasSuffix("/") ? stdTemp.path : stdTemp.path + "/"
        let rootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"

        let relativePath: String
        let finalDestination: URL
        if stdPlanned.path.hasPrefix(tempPrefix) {
            relativePath = String(stdPlanned.path.dropFirst(tempPrefix.count))
            finalDestination = stdRoot.appendingPathComponent(relativePath)
        } else if stdPlanned.path.hasPrefix(rootPrefix) {
            relativePath = String(stdPlanned.path.dropFirst(rootPrefix.count))
            finalDestination = stdPlanned
        } else {
            relativePath = stdPlanned.lastPathComponent
            finalDestination = stdPlanned
        }

        func nonEmpty(_ path: String) -> Bool {
            ((try? fm.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0) > 0
        }

        let candidates = [
            finalDestination.path + ".part",
            stdTemp.appendingPathComponent(relativePath + ".part").path,
            stdPlanned.path + ".part",
            stdTemp.appendingPathComponent(relativePath).path,
        ]
        for candidate in candidates where nonEmpty(candidate) {
            return (finalDestination.path, candidate)
        }

        // 兜底：在暂存目录里找体积最大的主 .part 文件（排除分片碎片 .part-Frag*.part）
        if let enumerator = fm.enumerator(at: stdTemp, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) {
            var bestPath: String?
            var bestSize: Int64 = 0
            for case let file as URL in enumerator {
                let name = file.lastPathComponent
                guard name.hasSuffix(".part"), !name.contains(".part-Frag"),
                      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize, Int64(size) > bestSize else { continue }
                bestSize = Int64(size)
                bestPath = file.path
            }
            if let bestPath { return (finalDestination.path, bestPath) }
        }
        return (finalDestination.path, nil)
    }

    private func finalizeStoppedLiveRecording(state: JobState, rootDir: URL, tempDir: URL) {
        let fm = FileManager.default
        if let existing = state.currentFilePath,
           let size = (try? fm.attributesOfItem(atPath: existing)[.size] as? Int64), size > 0 {
            return
        }
        guard let planned = state.plannedDestination else { return }
        let resolved = Self.resolveLiveRecordingPaths(planned: planned, rootDir: rootDir, tempDir: tempDir)
        let destination = resolved.destination
        if let size = (try? fm.attributesOfItem(atPath: destination)[.size] as? Int64), size > 0 {
            state.setFilePath(destination)
            return
        }
        guard let source = resolved.source else { return }
        try? fm.createDirectory(at: URL(fileURLWithPath: destination).deletingLastPathComponent(), withIntermediateDirectories: true)
        if let ffmpeg = Thumbnails.ffmpeg {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-nostdin", "-v", "error", "-y", "-i", source, "-c", "copy", "-movflags", "+faststart", destination]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0,
               let outSize = (try? fm.attributesOfItem(atPath: destination)[.size] as? Int64), outSize > 0 {
                try? fm.removeItem(atPath: source)
                state.setFilePath(destination)
                return
            }
        }
        try? fm.removeItem(atPath: destination)
        if (try? fm.moveItem(atPath: source, toPath: destination)) != nil {
            state.setFilePath(destination)
        } else {
            state.setFilePath(source)
        }
    }

    func cancel(_ id: UUID) {
        lock.withLock {
            postTasks[id]?.cancel()
            guard let transfer = transfers[id] else { return }
            transfer.cancelled = true
            Self.terminateTransfer(transfer)
        }
    }

    func cancelAll() {
        lock.withLock {
            for task in postTasks.values { task.cancel() }
            for transfer in transfers.values {
                transfer.cancelled = true
                Self.terminateTransfer(transfer)
            }
        }
    }
}

/// 数值越小，证据越具体。明确的观看限制和限流优先于通用验证提示、传输错误。
enum VideoRestriction: Int {
    case age, privateVideo, members, region, protected, limited, bot, login, verification

    static func match(_ error: String) -> Self? {
        let lower = error.lowercased()
        func any(_ terms: String...) -> Bool { terms.contains(where: lower.contains) }
        if any("confirm your age", "verify your age", "age-restricted", "age restricted", "年龄限制") { return .age }
        if any("private video", "this video is private", "私密视频") { return .privateVideo }
        if any("members-only", "members only", "join this channel", "channel members", "会员专享") { return .members }
        if any("not available in your country", "not available in your region", "unavailable in your region",
               "not made this video available in your country", "当前地区") { return .region }
        // 视频编号也可能恰好有 drm 三个字母，不能单凭编号把人机验证报成版权限制。
        if any("widevine", "fairplay", "数字版权") || (lower.contains("drm") &&
            lower.range(of: #"\bdrm\b"#, options: .regularExpression) != nil) { return .protected }
        if any("http error 429", "http 429", "too many requests", "rate limit", "is limiting downloads", "限流", "限制了下载请求") { return .limited }
        if any("not a bot", "not a robot", "拒绝了这次下载验证", "rejected this download verification") { return .bot }
        if any("sign in to view", "sign in to watch", "log in to view", "log in to watch", "login required", "sign-in required", "must be logged in",
               "only works when logged-in", "when logged-in", "only works when logged in",
               "sign in if you have been granted access", "请在 youtube 确认登录状态", "check your sign-in status on youtube") { return .login }
        // 不能仅凭“sign in to confirm”或旧版保存的笼统提示，倒推出人机验证或年龄限制。
        if any("sign in to confirm", "验证身份", "requires verification", "验证原因未记录", "verification reason not recorded") { return .verification }
        return nil
    }

    var message: String {
        switch self {
        case .age: L("此视频有年龄限制，请在 YouTube 确认年龄")
        case .privateVideo: L("这是私密视频，请在 YouTube 确认观看权限")
        case .members: L("这是会员专享视频，请在 YouTube 确认会员资格")
        case .region: L("此视频在当前地区不可用")
        case .protected: L("此视频受数字版权保护，无法下载")
        case .limited: L("网站限制了下载请求，请稍后重试")
        case .bot: L("YouTube 拒绝了这次下载验证")
        case .login: L("请在 YouTube 确认登录状态和观看权限")
        case .verification: L("YouTube 要求验证，验证原因未记录")
        }
    }

    var offersOriginal: Bool {
        switch self {
        case .age, .privateVideo, .members, .bot, .login, .verification: true
        case .region, .protected, .limited: false
        }
    }
}

/// 解析 yt-dlp 输出。视频和音频是分两段下的，前一段下完的字节累加进 finishedBytes。
final class JobState: @unchecked Sendable {
    private var job: VideoJob
    private var finishedBytes: Int64 = 0
    private var currentTotal: Int64 = 0
    private var parts = 1          // 视频+音频分开下时是 2
    private var finishedParts = 0
    private var partSizes: [Int64] = []
    private var maxProgress: Double = 0
    // 速度按最近 3 秒实际下到的字节自己算：yt-dlp 每个新分块都从头估，开头几个包能报出 200 MB/s（10-29 实测）
    private var samples: [(Date, Int64)] = []
    private var lastEmit = Date.distantPast
    private var reportedMediaID: String?
    private var lastError: String?
    private var restriction: VideoRestriction?
    private var challengeFailed = false
    private var networkRetryAvailable = true
    private var loginAssistAvailable = false
    func setRetryCapabilities(network: Bool, loginAssist: Bool) {
        lock.withLock {
            networkRetryAvailable = network
            loginAssistAvailable = loginAssist
        }
    }
    var blockedByBotCheck: Bool {
        lock.withLock { job.filePath == nil && (restriction == .bot || restriction == .verification) }
    }
    var blockedByConnectionError: Bool {
        lock.withLock { job.filePath == nil && restriction == nil && YtDlp.isConnectionError(lastError) }
    }
    private var plannedFilePath: String?
    private var completedFilePaths: [String] = []
    private var postDescription: String?
    private var uploader: String?
    private var rawExtractedTitle: String?
    private let lock = NSLock()

    var canPauseDownload: Bool { lock.withLock { job.isLive != true && (job.stage == .video || job.stage == .audio) } }
    var requestsTranslation: Bool { lock.withLock { job.options?.subtitleMode == .translate } }
    var currentFilePath: String? { lock.withLock { job.filePath } }
    var allCompletedFilePaths: [String] { lock.withLock { completedFilePaths } }
    var plannedDestination: String? { lock.withLock { plannedFilePath } }
    var xPostDescription: String? { lock.withLock { postDescription } }
    var mediaUploader: String? { lock.withLock { uploader } }
    var extractedTitle: String? { lock.withLock { rawExtractedTitle } }
    func setFilePath(_ path: String) { lock.withLock { job.filePath = path } }

    init(_ job: VideoJob) {
        self.job = job
        self.facebookInitialTitle = job.site == "Facebook" ? job.title : nil
    }

    private let facebookInitialTitle: String?
    private var facebookRawTitle: String?

    private func resolvedFacebookTitle(raw: String, uploader: String? = nil) -> String {
        let fallback = VideoSmartNamer.facebookTitle(raw: "", url: job.url)
        let primary = VideoSmartNamer.facebookTitle(raw: raw, url: job.url)
        if primary != fallback {
            return VideoSmartNamer.facebookTitle(raw: raw, url: job.url, uploader: uploader)
        }
        let hinted = VideoSmartNamer.facebookTitle(raw: facebookInitialTitle ?? "", url: job.url)
        if hinted != fallback { return hinted }
        return VideoSmartNamer.facebookTitle(raw: "", url: job.url, uploader: uploader)
    }

    func apply(_ line: String) -> VideoJob? {
        lock.withLock {
            if line.hasPrefix("SDITEM ") {
                let fields = line.dropFirst(7).split(separator: " ")
                if (VideoSmartNamer.isXPost(job.url) || job.site == "Instagram"),
                   fields.count == 2, let idx = Int(fields[0]), let total = Int(fields[1]),
                   total > 1, (1...total).contains(idx) {
                    job.mediaItemIndex = idx
                    job.mediaItemCount = total
                }
            } else if line.hasPrefix("SDTITLE ") {
                let raw = String(line.dropFirst(8))
                rawExtractedTitle = raw
                if job.site == "Facebook" {
                    facebookRawTitle = raw
                    job.title = resolvedFacebookTitle(raw: raw)
                } else if job.site == "X", let hinted = job.suggestedTitle, !hinted.isEmpty {
                    let parsed = VideoSmartNamer.splitQuotedHint(hinted)
                    let normalized = parsed.author.map { "\($0) - \(parsed.body)" } ?? parsed.body
                    job.title = VideoSmartNamer.cleanFileStem(rawTitle: normalized, url: job.url) ?? hinted
                } else if VideoSmartNamer.isPostPlatform(job.url) {
                    job.title = VideoSmartNamer.cleanFileStem(rawTitle: raw, url: job.url) ?? raw
                } else {
                    job.title = raw
                }
            }
            else if line.hasPrefix("SDMEDIAID ") {
                let identity = String(line.dropFirst(10)).trimmingCharacters(in: .whitespacesAndNewlines)
                if job.site == "Facebook", identity.range(of: #"^[0-9]{1,24}$"#, options: .regularExpression) != nil {
                    reportedMediaID = identity
                }
                return nil
            }
            else if line.hasPrefix("SDUPLOADER ") {
                if let name = try? JSONDecoder().decode(String.self, from: Data(line.dropFirst(11).utf8)),
                   !name.isEmpty, name != "NA" { uploader = String(name.prefix(220)) }
                return nil
            }
            else if line.hasPrefix("SDXPOST ") {
                if let body = try? JSONDecoder().decode(String.self, from: Data(line.dropFirst(8).utf8)),
                   !body.isEmpty, body != "NA" {
                    postDescription = String(body.prefix(2_048))
                }
                return nil
            }
            else if line.hasPrefix("SDTHUMB ") {
                let t = String(line.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && t != "NA" { job.thumbnailURL = t }
            }
            else if line.hasPrefix("SDISLIVE ") {
                let flag = String(line.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if flag == "true" { job.isLive = true }
            }
            else if line.hasPrefix("SDDEST ") {
                let dest = String(line.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dest.isEmpty && dest != "NA" { plannedFilePath = dest }
            }
            else if line.hasPrefix("SDFILE ") {
                let path = String(line.dropFirst(7))
                job.filePath = path
                if !path.isEmpty, !completedFilePaths.contains(path) { completedFilePaths.append(path) }
            }
            else if line.hasPrefix("SDFMT ") {
                resetMediaProgress()
                parts = max(1, line.dropFirst(6).split(separator: "+").count)
            }
            else if line.hasPrefix("SDSIZE ") {
                let sizes = line.dropFirst(7).split(separator: " ").map(Self.byteCount)
                partSizes = parts == 1 ? Array(sizes.prefix(1)) : Array(sizes.dropFirst().prefix(parts))
                job.total = partSizes.count == parts && partSizes.allSatisfy { $0 > 0 } ? partSizes.reduce(0, +) : 0
            }
            else if line.hasPrefix("SDPROG ") {
                let fields = line.split(separator: " ")
                guard fields.count == 6, finishedParts < parts,
                      fields[5] == "downloading" || fields[5] == "finished" else { return nil }
                let done = Self.byteCount(fields[1])
                let reportedTotal = Self.byteCount(fields[2])
                let finished = fields[5] == "finished"
                if finished {
                    finishedBytes += done > 0 ? done : reportedTotal
                    currentTotal = 0
                    finishedParts += 1
                } else if reportedTotal > 0 {
                    currentTotal = reportedTotal
                }
                job.downloaded = finishedBytes + (finished ? 0 : done)
                let pending = partSizes.dropFirst(finishedParts).dropFirst()
                let partTotal = currentTotal > 0 ? currentTotal : partSizes.dropFirst(finishedParts).first ?? 0
                if finishedParts == parts {
                    job.total = finishedBytes
                } else if partTotal > 0, (finished || partTotal >= done),
                          pending.count == parts - finishedParts - 1, pending.allSatisfy({ $0 > 0 }) {
                    job.total = finishedBytes + partTotal + pending.reduce(0, +)
                } else {
                    job.total = 0
                }
                // 分片按已完成片数显示进度，字节总量只使用明确的大小。
                let fragmentCount = Self.byteCount(fields[4])
                let partProgress: Double
                if finished {
                    partProgress = 0
                } else if partTotal > 0 {
                    partProgress = min(1, Double(done) / Double(partTotal))
                } else {
                    partProgress = fragmentCount > 0 ? min(1, Double(Self.byteCount(fields[3])) / Double(fragmentCount)) : 0
                }
                let entryProgress: Double
                if finishedParts >= parts {
                    entryProgress = 0.99
                } else if parts > 1 {
                    entryProgress = finishedParts == 0 ? partProgress * 0.90 : 0.90 + partProgress * 0.09
                } else {
                    entryProgress = min(0.99, partProgress)
                }
                let rawProgress: Double
                if let idx = job.mediaItemIndex, let count = job.mediaItemCount, count > 1, idx >= 1 {
                    let overall = (Double(idx - 1) + entryProgress) / Double(count)
                    rawProgress = min(0.99, overall)
                } else {
                    rawProgress = entryProgress
                }
                maxProgress = max(maxProgress, rawProgress)
                job.progress = maxProgress
                let now = Date()
                samples.append((now, job.downloaded))
                samples.removeAll { now.timeIntervalSince($0.0) > 3 }
                if let first = samples.first, now.timeIntervalSince(first.0) > 0.5 {
                    job.speed = max(0, Int64(Double(job.downloaded - first.1) / now.timeIntervalSince(first.0)))
                }
                let stage = job.stage
                let audioOnly = job.options?.audioOnly ?? false
                if finishedParts >= parts { job.stage = audioOnly ? .converting : parts > 1 ? .merging : job.stage; job.speed = 0 }
                else { job.stage = audioOnly || finishedParts > 0 ? .audio : .video }
                // yt-dlp 每秒报几十次：只在换阶段时立即刷新，其余最多每 0.5 秒一次
                // Facebook 短片也立即报告首个阶段和最后一份实际传输状态，完成由落盘确认。
                guard job.stage != stage || (job.site == "Facebook" && finished) || now.timeIntervalSince(lastEmit) >= 0.5 else { return nil }
                lastEmit = now
            } else { return nil }
            return job
        }
    }

    private static func byteCount(_ field: Substring) -> Int64 {
        guard let value = Double(field), value > 0, value < Double(Int64.max / 4) else { return 0 }
        let count = Int64(value)
        return count
    }

    private func resetMediaProgress() {
        samples.removeAll(keepingCapacity: true)
        finishedBytes = 0
        finishedParts = 0
        currentTotal = 0
        partSizes = []
        if let idx = job.mediaItemIndex, let count = job.mediaItemCount, count > 1, idx > 1 {
            maxProgress = max(maxProgress, Double(idx - 1) / Double(count))
        } else {
            maxProgress = 0
        }
        job.downloaded = 0
        job.total = 0
        job.speed = 0
        job.progress = nil
        job.filePath = nil
        job.stage = .preparing
        lastEmit = .distantPast
    }

    func recordDiagnostic(_ line: String) {
        lock.withLock {
            if line.hasPrefix("ERROR: ") {
                let error = String(line.dropFirst(7))
                lastError = error
                if let match = VideoRestriction.match(error), match.rawValue < (restriction?.rawValue ?? Int.max) {
                    restriction = match
                }
            } else if line.contains("challenge solving failed") || line.contains("No supported JavaScript runtime") {
                challengeFailed = true
            }
        }
    }

    var shouldRetryYouTube: Bool {
        lock.withLock {
            guard job.filePath == nil, let lastError else { return false }
            // 用户开启了登录态辅助时，人机验证失败可以带本机登录态再试一次。
            if loginAssistAvailable, restriction == .bot || restriction == .verification { return true }
            guard networkRetryAvailable else { return false }
            let lower = lastError.lowercased()
            guard restriction == nil, !lower.contains("http error 401") else { return false }
            if lower.contains("http error 403") {
                return lower.contains("video data") || lower.contains("fragment") || lower.contains("media data")
            }
            return YtDlp.isConnectionError(lastError)
        }
    }

    var canFallBackAfterMetadataFailure: Bool {
        lock.withLock {
            guard let lastError else { return true }
            let lower = lastError.lowercased()
            return restriction == nil && !YtDlp.isConnectionError(lower)
                && !lower.contains("video unavailable") && !lower.contains("this video is unavailable")
                && !lower.contains("http error 403") && !lower.contains("http error 401")
        }
    }

    func beginRetry() {
        lock.withLock {
            lastError = nil
            restriction = nil
            challengeFailed = false
            reportedMediaID = nil
            parts = 1
            resetMediaProgress()
        }
    }

    func fail(_ message: String) -> VideoJob {
        lock.withLock {
            job.speed = 0
            job.stage = nil
            job.state = .failed
            job.error = message
            return job
        }
    }

    static func readableError(_ error: String?, youtube: Bool = true) -> String {
        guard let error else { return L("下载失败") }
        let lower = error.lowercased()
        if let restriction = VideoRestriction.match(lower) {
            return !youtube && restriction.offersOriginal ? L("此视频需要登录或相应的观看权限") : restriction.message
        }
        if youtube {
            if lower.contains("http error 403") || lower.contains("http error 401") {
                return L("YouTube 拒绝访问视频资源，原因未明")
            }
            if YtDlp.isConnectionError(lower) { return L("连接 YouTube 失败，请稍后重试") }
            if lower.contains("video unavailable") || lower.contains("this video is unavailable") {
                return L("YouTube 暂时无法提供这个视频")
            }
        }
        if lower.contains("no video could be found") || lower.contains("no video formats found")
            || lower.contains("there is no video") || lower.contains("no video for") {
            return L("这条帖子没有可下载的视频")
        }
        if lower.contains("ffmpeg") && (lower.contains("not installed") || lower.contains("not found")) {
            return L("缺少 FFmpeg，无法合并音视频或转换格式")
        }
        if lower.contains("no supported javascript runtime") {
            return L("未找到兼容的 YouTube 解析组件")
        }
        if lower.contains("challenge solving failed") { return L("未能解析 YouTube 播放器") }
        if lower.contains("private video") || lower.contains("video unavailable") || lower.contains("this video is unavailable") {
            return L("这个视频已被设为私密或不可访问")
        }
        if lower.contains("http error 403") || lower.contains("http error 401") {
            return L("视频资源拒绝访问，可能需要登录或链接已过期；请返回网页重新侦测")
        }
        // yt-dlp 错误可能包含带签名的 URL；不要把它写入任务记录。
        return error.replacingOccurrences(of: #"https?://[^\s]+"#, with: L("[链接]"), options: .regularExpression)
    }

    func finish(ok: Bool) -> VideoJob {
        lock.withLock {
            job.speed = 0; job.stage = nil
            let size = job.filePath.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.size] as? Int64 }
            if ok, job.site == "Facebook" {
                job.title = resolvedFacebookTitle(raw: facebookRawTitle ?? job.title, uploader: uploader)
                let requestedID = LinkKind.facebookVideoID(job.url)
                let stem = job.filePath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? ""
                guard let reportedMediaID, requestedID == nil || requestedID == reportedMediaID,
                      VideoSmartNamer.facebookFileMatches(stem, id: reportedMediaID) else {
                    job.state = .failed
                    job.filePath = nil
                    job.error = L("未能确认下载文件属于这条 Facebook 视频，未标为完成")
                    return job
                }
            }
            if ok, let size, size > 0 {
                job.state = .done
                job.total = size
                job.downloaded = size
                job.progress = 1.0
            }
            else {
                job.state = .failed
                let youtube = VideoSiteRunner.isYouTube(job.url)
                if youtube, let restriction {
                    job.error = restriction.message
                    return job
                }
                // 抖音、小红书没带登录信息时 yt-dlp 的报错看不懂，直接告诉怎么办
                // 抖音只能由扩展从页面里取直链，yt-dlp 必然失败（要签名）：直接告诉怎么办
                job.error = (URL(string: job.url)?.host ?? "").hasSuffix("douyin.com")
                    ? L("请在浏览器里打开这个抖音视频，点扩展里的「下载这个视频」")
                    : SiteCookies.site(of: job.url) != nil && SiteCookies.ytdlpArguments(for: job.url).isEmpty
                    ? L("需要在浏览器里登录后，右键「用闪电全能下载这个视频」")
                    : !youtube && YtDlp.isConnectionError(lastError) && LocalProxy.isOverseas(job.url)
                    ? L("连不上这个网站：需要科学上网，请检查网络设置")
                    : challengeFailed && (lastError?.localizedCaseInsensitiveContains("format is not available") ?? false)
                    ? L("未能解析 YouTube 播放器")
                    : ok && lastError == nil
                    ? L("下载程序未生成可用的视频文件") : Self.readableError(lastError, youtube: youtube)
            }
            return job
        }
    }
}
