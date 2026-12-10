import Foundation
import CryptoKit
import os

enum SubtitleMode: String, Codable, CaseIterable, Sendable {
    case original
    case proofread
    case translate

    /// 界面展示给用户的字幕选项（精简为原字幕 + AI 翻译，保留 proofread 枚举仅用于兼容旧记录）。
    static var userChoices: [SubtitleMode] { [.original, .translate] }

    var label: String {
        label(bilingual: SubtitlePolishConfig.current.bilingual)
    }

    func label(bilingual: Bool) -> String {
        switch self {
        case .original: L("只下载原字幕")
        case .proofread: L("AI 校对原字幕")
        case .translate: bilingual ? L("AI 翻译（中外双语）") : L("AI 翻译成中文")
        }
    }

    var isAI: Bool { self != .original }

    var progressTitle: String {
        switch self {
        case .original: L("正在修整字幕结构…")
        case .proofread: L("正在 AI 校对字幕…")
        case .translate: L("正在 AI 翻译字幕…")
        }
    }
}

/// 视频字幕修整与可选 AI 润色翻译。
///
/// 两层设计：
/// 1. 纯算法结构修整（默认开启、零配置、离线）：
///    解析 VTT / SRT，清除 HTML 标签与 YouTube 自动字幕的滚动重复行，合并碎片成完整句子，修正行首标点。
/// 2. 可选 AI 润色与翻译（兼容 OpenAI `/v1/chat/completions`）：
///    支持本机 Ollama（`http://127.0.0.1:11434/v1`）、DeepSeek、OpenAI 及任意兼容接口。
///    时间轴由程序严格锁定，模型只返回译文/润色文本；条数不匹配时自动回退保留原文，绝不串行错位。
///    原字幕自动隐藏备份为 `.<原文件>.original.bak`，支持随时一键恢复；
///    输出严格遵循标准 BCP-47 语言后缀（如 `.en.srt` / `.zh.srt` / `.zh-en.srt`），绝不污染文件名。
struct SubtitlePolishConfig: Codable, Equatable, Sendable {
    /// 服务清单对齐 SuiTone / 电影下载。模型名各家常改，这里只给最新默认值，点「测试连接」后自动从服务商拉取最新列表（零费用）。
    enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
        case deepseek
        case kimi
        case qwen
        case doubao
        case zhipu
        case openai
        case gemini
        case anthropic
        case ollama
        case custom

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .deepseek: "DeepSeek"
            case .kimi: "Kimi"
            case .qwen: "通义千问"
            case .doubao: "豆包"
            case .zhipu: "智谱 GLM"
            case .openai: "OpenAI"
            case .gemini: "Gemini"
            case .anthropic: "Claude"
            case .ollama: "本机 Ollama（免费离线）"
            case .custom: "其他 OpenAI 兼容服务"
            }
        }

        var defaultBaseURL: String {
            switch self {
            case .deepseek: "https://api.deepseek.com"
            case .kimi: "https://api.moonshot.cn/v1"
            case .qwen: "https://dashscope.aliyuncs.com/compatible-mode/v1"
            case .doubao: "https://ark.cn-beijing.volces.com/api/v3"
            case .zhipu: "https://open.bigmodel.cn/api/paas/v4"
            case .openai: "https://api.openai.com/v1"
            case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
            case .anthropic: "https://api.anthropic.com/v1"
            case .ollama: "http://127.0.0.1:11434/v1"
            case .custom: ""
            }
        }

        var presetModels: [String] {
            switch self {
            case .deepseek: ["deepseek-flash", "deepseek-chat", "deepseek-reasoner"]
            case .kimi: ["kimi-latest"]
            case .qwen: ["qwen-plus", "qwen-turbo", "qwen-max"]
            case .doubao: ["doubao-seed-1-6-flash-250615", "doubao-seed-1-6-250615"]
            case .zhipu: ["glm-4.5-flash", "glm-4.5"]
            case .openai: ["gpt-5.5-mini", "gpt-5.5"]
            case .gemini: ["gemini-3-flash", "gemini-3-pro"]
            case .anthropic: ["claude-haiku-5-5", "claude-sonnet-5-5"]
            case .ollama: ["qwen3:8b", "translategemma:4b", "qwen2.5:3b", "translategemma:12b"]
            case .custom: []
            }
        }

        var defaultModel: String { presetModels.first ?? "" }
        var needsAPIKey: Bool { self != .ollama }
        var needsBaseURLInput: Bool { self == .custom }
    }

    var autoCleanStructure = true
    var aiEnabled = false
    var provider: Provider = .deepseek
    var baseURL = Provider.deepseek.defaultBaseURL
    var apiKey = ""
    var apiKeys: [String: String] = [:]
    var fetchedModels: [String: [String]] = [:]
    var selectedModels: [String: String] = [:]
    var model = Provider.deepseek.defaultModel
    var bilingual = true

    var effectiveBaseURL: String {
        provider.needsBaseURLInput ? baseURL : provider.defaultBaseURL
    }

    var effectiveAPIKey: String {
        if let saved = apiKeys[provider.rawValue], !saved.isEmpty { return saved }
        return ""
    }

    var hasKeyForCurrentProvider: Bool {
        !effectiveAPIKey.isEmpty
    }

    /// 严格只返回当前服务商自己的模型列表，绝不混入其他服务商的旧模型。
    var availableModels: [String] {
        let fetched = fetchedModels[provider.rawValue] ?? []
        return fetched.isEmpty ? provider.presetModels : fetched
    }

    var isConfiguredForAI: Bool {
        guard aiEnabled, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URL(string: effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else { return false }
        return !provider.needsAPIKey || provider == .custom || hasKeyForCurrentProvider
    }

    var usesLocalEndpoint: Bool {
        guard let host = URL(string: effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else { return false }
        let octets = host.split(separator: ".")
        let ipv4Loopback = octets.count == 4 && octets.first == "127" && octets.allSatisfy { UInt8($0) != nil }
        return host == "localhost" || host == "[::1]" || host == "::1" || ipv4Loopback
    }

    var usageNotice: String {
        usesLocalEndpoint
            ? L("在本机处理字幕，耗时取决于模型和电脑性能。")
            : L("字幕文本会发送到所选 API，服务商可能按用量计费。")
    }

    var usageLabel: String {
        usesLocalEndpoint ? L("本机模型") : L("API 可能计费")
    }

    private static let key = "subtitlePolishConfig"
    static let didChangeNotification = Notification.Name("SubtitlePolishConfigDidChange")

    static var current: SubtitlePolishConfig {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let cfg = try? JSONDecoder().decode(SubtitlePolishConfig.self, from: data) else {
                return SubtitlePolishConfig()
            }
            return cfg
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
                NotificationCenter.default.post(name: didChangeNotification, object: nil)
            }
        }
    }
}

enum SubtitlePolisher {
    struct Cue: Equatable, Sendable {
        var startMs: Int
        var endMs: Int
        var text: String
    }

    private static let subtitleExts: Set<String> = ["vtt", "srt", "ass"]
    private static let batchSize = 12
    private static let activeVideos = OSAllocatedUnfairLock(initialState: Set<String>())

    // MARK: - 字幕文件定位、语言识别与隐藏备份

    /// 判断文件名尾部（去掉 `<videoStem>.` 之后）是否为生成的双语轨道（如 `zh-en.srt`、`zh-ja.srt`、`zh-orig.srt`）。
    private static func isBilingualTail(_ tail: String) -> Bool {
        let lower = tail.lowercased()
        guard lower.hasPrefix("zh-") else { return false }
        let tag = lower.split(separator: ".").first.map(String.init) ?? lower
        let zhOnly: Set<String> = ["zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "zh-sg", "zh-mo", "zh-orig"]
        if zhOnly.contains(tag) || tag.hasPrefix("zh-hans-") || tag.hasPrefix("zh-hant-") {
            return false
        }
        return true
    }

    /// 将字幕文件名中的语言标签归一为标准 BCP-47 主语言代码（如 `en-US` → `en`，`zh-Hans`/`ai-zh` → `zh`，`ja-JP` → `ja`）。
    static func normalizeLanguageTag(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !cleaned.isEmpty else { return nil }
        let stripped = cleaned.hasPrefix("ai-") ? String(cleaned.dropFirst(3)) : cleaned

        let zhVariants: Set<String> = [
            "zh", "chi", "zho", "chs", "cht",
            "zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "zh-sg", "zh-mo", "zh-orig",
        ]
        if zhVariants.contains(stripped) || stripped.hasPrefix("zh-hans-") || stripped.hasPrefix("zh-hant-") {
            return "zh"
        }
        // 双语标签（如 zh-en）不视为单一源语言
        if stripped.hasPrefix("zh-") {
            return nil
        }

        let primary = stripped.split(separator: "-").first.map(String.init) ?? stripped
        guard (2...3).contains(primary.count), primary.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return nil
        }
        switch primary {
        case "eng": return "en"
        case "jpn": return "ja"
        case "kor": return "ko"
        case "fra", "fre": return "fr"
        case "deu", "ger": return "de"
        case "spa": return "es"
        case "rus": return "ru"
        case "por": return "pt"
        case "ita": return "it"
        default: return primary
        }
    }

    /// 从字幕文件名中提取并归一语言标签（例如 `demo [id].en-US.vtt` → `en`）。
    static func extractLanguageTag(subtitleURL: URL, videoURL: URL) -> String? {
        let videoStem = videoURL.deletingPathExtension().lastPathComponent
        let subStem = subtitleURL.deletingPathExtension().lastPathComponent
        let prefix = videoStem.lowercased() + "."
        guard subStem.lowercased().hasPrefix(prefix) else { return nil }
        let rest = String(subStem.dropFirst(videoStem.count + 1))
        let firstSegment = rest.split(separator: ".").first.map(String.init) ?? rest
        return normalizeLanguageTag(firstSegment)
    }

    /// 内容启发式判断字幕正文是否为中文（排除含明显日文假名的情形；CJK 汉字占比 >= 30% 判为中文）。
    static func isChineseContent(_ cues: [Cue]) -> Bool {
        var total = 0
        var cjk = 0
        var kana = 0
        for cue in cues {
            for scalar in cue.text.unicodeScalars {
                if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) {
                    continue
                }
                total += 1
                let v = scalar.value
                if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                    cjk += 1
                } else if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) {
                    kana += 1
                }
            }
        }
        guard total > 0 else { return false }
        if Double(kana) / Double(total) >= 0.05 { return false }
        return Double(cjk) / Double(total) >= 0.30
    }

    /// 结合文件名标签与正文启发式识别字幕源语言（无法判断时返回 nil）。
    static func detectLanguage(subtitleURL: URL, videoURL: URL, cues: [Cue]) -> String? {
        if let tag = extractLanguageTag(subtitleURL: subtitleURL, videoURL: videoURL) {
            return tag
        }
        if isChineseContent(cues) {
            return "zh"
        }
        return nil
    }

    /// 查找与视频文件同目录、同前缀的字幕文件（忽略隐藏文件，优先原始单语主轨）。
    static func findSubtitle(for videoURL: URL) -> URL? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        var candidates: [(rank: Int, url: URL)] = []
        for url in entries {
            let rawName = url.lastPathComponent
            guard !rawName.hasPrefix(".") else { continue }
            let ext = url.pathExtension.lowercased()
            guard subtitleExts.contains(ext) else { continue }
            let name = rawName.lowercased()
            guard name.hasPrefix(prefix), isRegularSubtitle(url) else { continue }
            let tail = String(name.dropFirst(prefix.count))
            let rank: Int
            if isBilingualTail(tail) {
                rank = 3
            } else if tail.hasPrefix("zh.") || tail.hasPrefix("zh-hans.") || tail.hasPrefix("zh-cn.") || tail.hasPrefix("zh-hant.") || tail.hasPrefix("zh-tw.") || tail.hasPrefix("ai-zh.") {
                rank = 0
            } else if tail.hasPrefix("en.") || tail.hasPrefix("en-") {
                rank = 1
            } else {
                rank = 2
            }
            candidates.append((rank, url))
        }
        return candidates.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.url.lastPathComponent < $1.url.lastPathComponent }.first?.url
    }

    /// 判断该视频是否已经过翻译（已生成双语字幕或存在原字幕隐藏备份），避免右键菜单重复显示翻译入口。
    static func hasTranslatedSubtitle(for videoURL: URL) -> Bool {
        if hasBackup(for: videoURL) { return true }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return false
        }
        return entries.contains { url in
            let raw = url.lastPathComponent
            guard !raw.hasPrefix("."), subtitleExts.contains(url.pathExtension.lowercased()) else { return false }
            let name = raw.lowercased()
            guard name.hasPrefix(prefix), isRegularSubtitle(url) else { return false }
            let tail = String(name.dropFirst(prefix.count))
            return isBilingualTail(tail)
        }
    }

    /// 压制硬字幕时优先选精排双语 ASS，其次中文 ASS，再回退到 SRT/VTT。
    static func preferredBurnSubtitle(for videoURL: URL) -> URL? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        var candidates: [(rank: Int, url: URL)] = []
        for url in entries {
            let rawName = url.lastPathComponent
            guard !rawName.hasPrefix(".") else { continue }
            let ext = url.pathExtension.lowercased()
            guard subtitleExts.contains(ext) else { continue }
            let name = rawName.lowercased()
            guard name.hasPrefix(prefix), isRegularSubtitle(url) else { continue }
            let tail = String(name.dropFirst(prefix.count))
            let isZh = tail.hasPrefix("zh.") || tail.hasPrefix("zh-hans.") || tail.hasPrefix("zh-cn.") || tail.hasPrefix("zh-hant.") || tail.hasPrefix("zh-tw.") || tail.hasPrefix("ai-zh.")
            let rank: Int
            if ext == "ass" && isBilingualTail(tail) { rank = 0 }
            else if ext == "ass" && isZh { rank = 1 }
            else if ext == "ass" { rank = 2 }
            else if isBilingualTail(tail) { rank = 3 }
            else if isZh { rank = 4 }
            else { rank = 5 }
            candidates.append((rank, url))
        }
        return candidates.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.url.lastPathComponent < $1.url.lastPathComponent }.first?.url
    }

    /// 从 ffmpeg 输出解析总时长（Duration: HH:MM:SS.xx）或当前进度时间（time=HH:MM:SS.xx），返回秒数。
    static func parseFFmpegTimeSeconds(in line: String, prefix: String) -> Double? {
        let escaped = NSRegularExpression.escapedPattern(for: prefix)
        guard let re = try? NSRegularExpression(pattern: escaped + #"(\d+):(\d{2}):(\d{2}(?:\.\d+)?)"#),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let r1 = Range(m.range(at: 1), in: line),
              let r2 = Range(m.range(at: 2), in: line),
              let r3 = Range(m.range(at: 3), in: line),
              let h = Double(line[r1]), let min = Double(line[r2]), let s = Double(line[r3]) else { return nil }
        return h * 3600 + min * 60 + s
    }

    /// 将外挂精排双语字幕硬压进新 MP4 文件（不覆盖原片），优先使用 macOS VideoToolbox 硬件加速，失败回退 libx264，并实时回调 0–1 进度。
    static func burnHardSubtitles(videoURL: URL, progress: (@Sendable (Double) -> Void)? = nil) -> URL? {
        guard let ffmpeg = Thumbnails.ffmpeg,
              let subURL = preferredBurnSubtitle(for: videoURL) else { return nil }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        var dest = dir.appendingPathComponent("\(stem)（带字幕）.mp4")
        var suffix = 2
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(stem)（带字幕 \(suffix)）.mp4")
            suffix += 1
        }
        let subExt = subURL.pathExtension.lowercased()
        let tempSub = fm.temporaryDirectory.appendingPathComponent("shandian-burn-\(UUID().uuidString).\(subExt)")
        let tempOut = dir.appendingPathComponent(".\(stem).burn.\(UUID().uuidString.prefix(8)).mp4")
        defer {
            try? fm.removeItem(at: tempSub)
            try? fm.removeItem(at: tempOut)
        }
        guard (try? fm.copyItem(at: subURL, to: tempSub)) != nil else { return nil }
        let filterName = subExt == "ass" ? "ass" : "subtitles"
        let vf = "\(filterName)=\(tempSub.path)"

        let attempts: [[String]] = [
            ["-y", "-nostdin", "-v", "info", "-stats", "-i", videoURL.path, "-vf", vf, "-sn",
             "-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p",
             "-c:a", "copy", "-movflags", "+faststart", tempOut.path],
            ["-y", "-nostdin", "-v", "info", "-stats", "-i", videoURL.path, "-vf", vf, "-sn",
             "-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p",
             "-c:a", "copy", "-movflags", "+faststart", tempOut.path],
        ]
        for args in attempts {
            try? fm.removeItem(at: tempOut)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            proc.standardError = errPipe
            do {
                try proc.run()
                let reader = errPipe.fileHandleForReading
                var pending = Data()
                var totalDuration: Double = 0
                var lastReport = Date.distantPast
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    pending.append(chunk)
                    while let idx = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = pending.prefix(upTo: idx)
                        pending.removeSubrange(...idx)
                        guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
                        if totalDuration <= 0, let d = parseFFmpegTimeSeconds(in: line, prefix: "Duration: "), d > 0 {
                            totalDuration = d
                        }
                        if totalDuration > 0, let t = parseFFmpegTimeSeconds(in: line, prefix: "time="),
                           Date().timeIntervalSince(lastReport) >= 0.25 {
                            lastReport = Date()
                            progress?(min(0.99, max(0.05, t / totalDuration)))
                        }
                    }
                }
                proc.waitUntilExit()
                if proc.terminationStatus == 0,
                   let size = (try? tempOut.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size >= 65_536 {
                    try fm.moveItem(at: tempOut, to: dest)
                    progress?(1.0)
                    return dest
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private static func isRegularSubtitle(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false && (values?.fileSize ?? 0) > 0
    }

    /// 原字幕隐藏备份路径：`同目录/.<原字幕文件名>.original.bak`
    static func backupURL(for subtitleURL: URL) -> URL {
        let dir = subtitleURL.deletingLastPathComponent()
        let name = subtitleURL.lastPathComponent
        let hiddenName = name.hasPrefix(".") ? "\(name).original.bak" : ".\(name).original.bak"
        return dir.appendingPathComponent(hiddenName)
    }

    private static func findBackup(for videoURL: URL) -> (original: URL, backup: URL)? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        let hiddenPrefix = "." + prefix
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        var legacyMatch: (original: URL, backup: URL)?
        for bak in entries {
            let name = bak.lastPathComponent
            let lower = name.lowercased()
            guard lower.hasSuffix(".original.bak"), isRegularSubtitle(bak) else { continue }
            if lower.hasPrefix(hiddenPrefix) {
                let origName = String(name.dropFirst(1).dropLast(".original.bak".count))
                return (dir.appendingPathComponent(origName), bak)
            } else if lower.hasPrefix(prefix), legacyMatch == nil {
                let origName = String(name.dropLast(".original.bak".count))
                legacyMatch = (dir.appendingPathComponent(origName), bak)
            }
        }
        return legacyMatch
    }

    static func hasBackup(for videoURL: URL) -> Bool {
        findBackup(for: videoURL) != nil
    }

    /// 只清理本次处理写入、并且之后未被编辑的字幕文件。
    private struct SubtitleOutputs {
        let manifest: URL
        var hashes: [String: String]

        init(backup: URL) {
            manifest = backup.appendingPathExtension("outputs.json")
            hashes = (try? Data(contentsOf: manifest)).flatMap {
                try? JSONDecoder().decode([String: String].self, from: $0)
            } ?? [:]
        }

        func owns(_ url: URL) -> Bool {
            guard let fingerprint = hashes[url.lastPathComponent],
                  SubtitlePolisher.isRegularSubtitle(url),
                  let data = try? Data(contentsOf: url) else { return false }
            return fingerprint == Data(SHA256.hash(data: data)).base64EncodedString()
        }

        mutating func write(_ data: Data, to preferred: URL, source: URL) throws {
            let fm = FileManager.default
            var target = preferred
            if target != source, fm.fileExists(atPath: target.path), !owns(target) {
                let ext = target.pathExtension.isEmpty ? "srt" : target.pathExtension
                let base = target.deletingPathExtension()
                target = base.appendingPathExtension("processed.\(ext)")
                while fm.fileExists(atPath: target.path) && !owns(target) {
                    target = base.appendingPathExtension("processed-\(UUID().uuidString).\(ext)")
                }
            }
            try data.write(to: target, options: .atomic)
            guard target != source else { return }
            hashes[target.lastPathComponent] = Data(SHA256.hash(data: data)).base64EncodedString()
            try JSONEncoder().encode(hashes).write(to: manifest, options: .atomic)
        }
    }

    @discardableResult
    static func restoreOriginal(for videoURL: URL) -> Bool {
        let path = videoURL.standardizedFileURL.path
        guard activeVideos.withLock({ $0.insert(path).inserted }) else { return false }
        defer { activeVideos.withLock { _ = $0.remove(path) } }
        guard let pair = findBackup(for: videoURL),
              let data = try? Data(contentsOf: pair.backup) else { return false }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let prefix = videoURL.deletingPathExtension().lastPathComponent.lowercased() + "."
        let outputs = SubtitleOutputs(backup: pair.backup)
        do {
            try data.write(to: pair.original, options: .atomic)
            for name in outputs.hashes.keys where name.lowercased().hasPrefix(prefix) {
                let file = dir.appendingPathComponent(name)
                guard file.lastPathComponent == name,
                      ["srt", "ass"].contains(file.pathExtension.lowercased()),
                      file != pair.original, outputs.owns(file) else { continue }
                try? fm.removeItem(at: file)
            }
            try? fm.removeItem(at: outputs.manifest)
            try? fm.removeItem(at: pair.backup)
            return true
        } catch {
            return false
        }
    }

    /// 无外挂字幕时，尝试用 ffmpeg 从视频容器抽取第一条内嵌字幕轨，供后续 AI 翻译使用。
    static func extractEmbeddedSubtitle(for videoURL: URL) -> URL? {
        guard let ffmpeg = Thumbnails.ffmpeg else { return nil }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let target = dir.appendingPathComponent("\(stem).embedded.srt")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = ["-y", "-nostdin", "-v", "error", "-i", videoURL.path, "-map", "0:s:0", target.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            try? fm.removeItem(at: target)
            return nil
        }
        guard proc.terminationStatus == 0,
              let content = try? String(contentsOf: target, encoding: .utf8),
              !parse(content).isEmpty else {
            try? fm.removeItem(at: target)
            return nil
        }
        return target
    }

    /// 翻译完成后处理视频内嵌字幕轨：
    /// - MKV 支持无损内嵌 ASS 样式，直接封装为默认字幕轨；
    /// - MP4 / MOV 的 mov_text 无法保留 ASS 样式，且 FFmpeg 封装后容器层会强制写入 default=1 导致 IINA 总是抢先加载大号无样式内嵌字幕；
    ///   因此 MP4 / MOV 仅清理旧内嵌字幕轨（-sn），让 IINA / VLC 双击即自动加载同目录精排双语 .ass（需要单文件成品时走右键「导出带字幕视频」）。
    static func embedSubtitle(subtitleURL: URL, into videoURL: URL) {
        guard let ffmpeg = Thumbnails.ffmpeg else { return }
        let ext = videoURL.pathExtension.lowercased()
        guard ["mp4", "m4v", "mov", "mkv"].contains(ext) else { return }
        let fm = FileManager.default
        guard let origSize = (try? videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), origSize >= 65_536,
              fm.fileExists(atPath: subtitleURL.path) else { return }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let tmp = dir.appendingPathComponent(".\(stem).submux.\(UUID().uuidString.prefix(8)).\(ext)")
        defer { try? fm.removeItem(at: tmp) }

        var args: [String]
        if ext == "mkv" {
            args = [
                "-y", "-nostdin", "-v", "error",
                "-i", videoURL.path,
                "-i", subtitleURL.path,
                "-map", "0:v",
                "-map", "0:a?",
                "-map", "1:0",
                "-c:v", "copy",
                "-c:a", "copy",
                "-c:s", "copy",
                "-metadata:s:s:0", "language=chi",
                "-metadata:s:s:0", "title=中文字幕",
                "-disposition:s:0", "default",
                tmp.path,
            ]
        } else {
            args = [
                "-y", "-nostdin", "-v", "error",
                "-i", videoURL.path,
                "-map", "0:v",
                "-map", "0:a?",
                "-sn",
                "-c:v", "copy",
                "-c:a", "copy",
                "-movflags", "+faststart",
                tmp.path,
            ]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let newSize = (try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                  newSize >= origSize / 2 else { return }
            _ = try fm.replaceItemAt(videoURL, withItemAt: tmp)
        } catch {
            return
        }
    }

    /// 将 ASS 字幕转成不含样式标签的纯文本 Cue（保留双语换行），用于干净封装 MP4 的 mov_text 轨道。
    static func parseASSPlainText(_ content: String) -> [Cue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [Cue] = []
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Dialogue:") else { continue }
            let body = line.dropFirst("Dialogue:".count)
            // ASS Dialogue 有 9 个逗号分隔字段，第 10 字段起为正文（正文里本身可能含逗号）
            var fields: [Substring] = []
            var startIdx = body.startIndex
            var commas = 0
            var idx = startIdx
            while idx < body.endIndex && commas < 9 {
                if body[idx] == "," {
                    fields.append(body[startIdx..<idx])
                    commas += 1
                    startIdx = body.index(after: idx)
                }
                idx = body.index(after: idx)
            }
            guard fields.count == 9,
                  let startMs = parseTimestamp(String(fields[1])),
                  let endMs = parseTimestamp(String(fields[2])) else { continue }
            var text = String(body[startIdx...])
            text = text.replacingOccurrences(of: #"\N"#, with: "\n")
                .replacingOccurrences(of: #"\n"#, with: "\n")
                .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                cues.append(Cue(startMs: startMs, endMs: max(endMs, startMs + 100), text: text))
            }
        }
        return cues
    }

    // MARK: - VTT / SRT 解析与格式化

    static func parseTimestamp(_ raw: String) -> Int? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let h = parts.count == 3 ? (Int(parts[0]) ?? -1) : 0
        let m = Int(parts[parts.count - 2]) ?? -1
        let secParts = parts[parts.count - 1].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let secStr = secParts.first, !secStr.isEmpty, let s = Int(secStr) else { return nil }
        var ms = 0
        if secParts.count == 2 {
            let digits = secParts[1].prefix(while: \.isNumber).prefix(3)
            guard !digits.isEmpty else { return nil }
            let padded = digits + String(repeating: "0", count: max(0, 3 - digits.count))
            ms = Int(padded) ?? -1
        }
        guard (0...999).contains(h), (0..<60).contains(m), (0..<60).contains(s), (0..<1000).contains(ms) else { return nil }
        return ((h * 3600 + m * 60 + s) * 1000) + ms
    }

    static func formatSRTTimestamp(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let h = clamped / 3_600_000
        let m = (clamped % 3_600_000) / 60_000
        let s = (clamped % 60_000) / 1000
        let r = clamped % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, r)
    }

    static func stripTags(_ text: String) -> String {
        var out = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
        return out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?:>{2,}|＞{2,})(?: +|$)"#, with: "", options: .regularExpression)
    }

    /// 解析 VTT 或 SRT 字幕为 Cue 数组。
    /// 若整份字幕呈现「第一行中文 + 第二行外语」的双语结构（例如重复翻译了已内嵌双语轨的视频），自动仅保留外语原文行，避免把旧译文混进原文做二次翻译。
    static func parse(_ content: String) -> [Cue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var rawEntries: [(start: Int, end: Int, lines: [String])] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.contains("-->") {
                let halves = line.components(separatedBy: "-->")
                if halves.count >= 2,
                   let start = parseTimestamp(halves[0]),
                   let end = parseTimestamp(halves[1].split(separator: " ").first.map(String.init) ?? halves[1]) {
                    i += 1
                    var textLines: [String] = []
                    while i < lines.count {
                        let t = lines[i].trimmingCharacters(in: .whitespaces)
                        if t.isEmpty { break }
                        let clean = stripTags(t)
                        if !clean.isEmpty { textLines.append(clean) }
                        i += 1
                    }
                    if !textLines.isEmpty {
                        rawEntries.append((start, max(end, start), textLines))
                    }
                    continue
                }
            }
            i += 1
        }

        // 检测是否为「上中文 + 下外文」的已有双语轨：超过一半的 2 行条目符合「首行含汉字且末行不含汉字」时，仅取末行外语原文
        let twoLineEntries = rawEntries.filter { $0.lines.count == 2 }
        let bilingualPairs = twoLineEntries.filter { entry in
            entry.lines[0].contains(where: \.isCJK) && !entry.lines[1].contains(where: \.isCJK)
        }
        let stripTopChinese = twoLineEntries.count >= 2
            && Double(bilingualPairs.count) / Double(rawEntries.count) >= 0.5

        var cues: [Cue] = []
        cues.reserveCapacity(rawEntries.count)
        for entry in rawEntries {
            let text: String
            if stripTopChinese, entry.lines.count == 2,
               entry.lines[0].contains(where: \.isCJK),
               !entry.lines[1].contains(where: \.isCJK) {
                text = entry.lines[1]
            } else {
                text = entry.lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !text.isEmpty {
                cues.append(Cue(startMs: entry.start, endMs: entry.end, text: text))
            }
        }
        return cues
    }

    /// 去除 YouTube 自动字幕的滚动重复行、合并碎片短句、清理行首孤立标点。
    static func cleanRollingSubtitles(_ raw: [Cue]) -> [Cue] {
        guard !raw.isEmpty else { return [] }
        // 第 1 步：去掉完全重复以及滚动前缀重叠（例如 cue1 = "Hello world", cue2 = "Hello world how are"）
        // 同时防御 Whisper 在纯音乐/静音段连续复读同一句：若连续重复过多或合并跨度超过 8 秒，直接丢弃后续复读段，不拉长驻留时间
        var deduped: [Cue] = []
        var repeatCount = 0
        for cue in raw {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = deduped.last {
                if text == last.text {
                    repeatCount += 1
                    let gap = cue.startMs - last.endMs
                    let span = max(last.endMs, cue.endMs) - last.startMs
                    if repeatCount <= 2 && gap <= 1500 && span <= 8000 {
                        deduped[deduped.count - 1].endMs = max(last.endMs, cue.endMs)
                    }
                    continue
                }
                repeatCount = 0
                if text.hasPrefix(last.text) {
                    let remainder = String(text.dropFirst(last.text.count)).trimmingCharacters(in: .whitespaces)
                    if remainder.isEmpty {
                        if max(last.endMs, cue.endMs) - last.startMs <= 8000 {
                            deduped[deduped.count - 1].endMs = max(last.endMs, cue.endMs)
                        }
                        continue
                    }
                    // 极短的过渡帧直接替换成完整那句，否则仅保留新增部分
                    if last.endMs - last.startMs <= 300 || cue.startMs <= last.startMs + 250 {
                        deduped[deduped.count - 1].text = text
                        deduped[deduped.count - 1].endMs = max(last.endMs, cue.endMs)
                    } else {
                        deduped.append(Cue(startMs: cue.startMs, endMs: cue.endMs, text: remainder))
                    }
                    continue
                }
                if let overlap = suffixPrefixOverlap(last.text, text), overlap >= 4 {
                    let remainder = String(text.dropFirst(overlap)).trimmingCharacters(in: .whitespaces)
                    if remainder.isEmpty {
                        if max(last.endMs, cue.endMs) - last.startMs <= 8000 {
                            deduped[deduped.count - 1].endMs = max(last.endMs, cue.endMs)
                        }
                    } else {
                        deduped.append(Cue(startMs: cue.startMs, endMs: cue.endMs, text: remainder))
                    }
                    continue
                }
            } else {
                repeatCount = 0
            }
            deduped.append(Cue(startMs: cue.startMs, endMs: cue.endMs, text: text))
        }

        // 第 2 步：把行首孤立标点归位到上一条末尾，并合并过短的相邻碎片
        var merged: [Cue] = []
        let leadingPunct = CharacterSet(charactersIn: ",.;:!?，。；：！？、")
        let sentenceEnd = CharacterSet(charactersIn: ".!?。！？")
        for var cue in deduped {
            if let firstScalar = cue.text.unicodeScalars.first, leadingPunct.contains(firstScalar), !merged.isEmpty {
                let punct = String(firstScalar)
                merged[merged.count - 1].text += punct
                cue.text = String(cue.text.dropFirst()).trimmingCharacters(in: .whitespaces)
                if cue.text.isEmpty {
                    merged[merged.count - 1].endMs = max(merged[merged.count - 1].endMs, cue.endMs)
                    continue
                }
            }
            if let last = merged.last,
               let nextGap = Optional(cue.startMs - last.endMs),
               nextGap <= (startsNewEnglishSentence(cue.text) ? 140 : 280),
               last.endMs - last.startMs < 6000,
               last.text.count + cue.text.count <= 72,
               last.text.unicodeScalars.last.map({ !sentenceEnd.contains($0) }) ?? true {
                let needsSpace = !(last.text.last?.isCJK ?? false) && !(cue.text.first?.isCJK ?? false)
                merged[merged.count - 1].text = last.text + (needsSpace ? " " : "") + cue.text
                merged[merged.count - 1].endMs = max(last.endMs, cue.endMs)
            } else {
                merged.append(cue)
            }
        }
        // 第 3 步：收紧异常拖尾时长（避免 Whisper 在静音/音乐段把一句短话挂在屏幕上十余秒不消），再消除相邻重叠
        return clampOverlaps(clampExcessiveDurations(merged))
    }

    /// 根据字数估算合理驻留时长上限（2.5s ~ 7.0s），只收紧异常拖尾的 endMs，不影响正常语速的字幕。
    static func clampExcessiveDurations(_ cues: [Cue]) -> [Cue] {
        cues.map { cue in
            var c = cue
            let duration = c.endMs - c.startMs
            guard duration > 2500 else { return c }
            var cjkCount = 0
            var otherCount = 0
            for ch in c.text {
                if ch.isWhitespace { continue }
                if ch.isCJK { cjkCount += 1 } else { otherCount += 1 }
            }
            let estimatedMs = cjkCount * 350 + otherCount * 90 + 1500
            let maxDurationMs = min(7000, max(2500, estimatedMs))
            if duration > maxDurationMs {
                c.endMs = c.startMs + maxDurationMs
            }
            return c
        }
    }

    private static func clampOverlaps(_ cues: [Cue]) -> [Cue] {
        guard cues.count > 1 else { return cues }
        var out = cues
        for i in 0..<(out.count - 1) {
            let nextStart = out[i + 1].startMs
            if nextStart > out[i].startMs, out[i].endMs > nextStart {
                out[i].endMs = nextStart
            }
        }
        return out
    }

    /// 判断英文片段是否像新起一句（首字母大写，用于无标点自动字幕中配合停顿时长准确断句）。
    private static func startsNewEnglishSentence(_ text: String) -> Bool {
        guard let first = text.first, first.isASCII && first.isUppercase else { return false }
        return true
    }

    private static let danglingTrailingWords: Set<String> = [
        "i", "you", "we", "he", "she", "it", "they",
        "the", "a", "an", "my", "your", "our", "his", "her", "their", "this", "that",
        "to", "of", "in", "on", "at", "by", "with", "for", "from", "into", "about",
        "and", "but", "or", "so", "if", "when", "while", "because",
        "oh", "ok", "okay", "hey", "well"
    ]

    /// 判断切分位置 idx（指向空格）是否会劈开专有名词（如 Codex | Cloud）或在行尾留下悬空词（如 ...phone I | can）。
    private static func isAwkwardEnglishSplit(_ chars: [Character], at spaceIdx: Int) -> Bool {
        guard spaceIdx > 0, spaceIdx + 1 < chars.count, chars[spaceIdx] == " " else { return false }
        // 取空格前一个词
        var prevStart = spaceIdx - 1
        while prevStart > 0 && chars[prevStart - 1] != " " { prevStart -= 1 }
        let prevWord = String(chars[prevStart..<spaceIdx])
        let prevClean = prevWord.trimmingCharacters(in: CharacterSet.punctuationCharacters).lowercased()
        if danglingTrailingWords.contains(prevClean) { return true }
        // 取空格后一个词：若前后两个词首字母均大写且前词不是句末标点结尾，说明是连续专有名词（如 Codex Cloud）
        let prevEndsPunct = prevWord.last.map { ",.;:!?".contains($0) } ?? false
        if !prevEndsPunct,
           let pFirst = prevWord.first, pFirst.isASCII && pFirst.isUppercase,
           chars[spaceIdx + 1].isASCII && chars[spaceIdx + 1].isUppercase {
            // 例外：若后词是明显的代词新句起头（I / I'm / I'll / I'd），允许在它前面切
            var nextEnd = spaceIdx + 1
            while nextEnd < chars.count && chars[nextEnd] != " " { nextEnd += 1 }
            let nextWord = String(chars[(spaceIdx + 1)..<nextEnd])
            if !(nextWord == "I" || nextWord.hasPrefix("I'")) {
                return true
            }
        }
        return false
    }

    /// 语义重断句（借鉴 VideoLingo / VideoCaptioner 管线）：
    /// 先把自动字幕切碎的跨条半句按句末标点与真实换气停顿拼回完整自然句（绝不跨越明显停顿粘连两句），
    /// 再按适合单屏阅读的长度在语义边界均衡切分，最后通过边界质检守门修复任何悬空尾词或被劈开的专有名词。
    static func resegmentSentences(_ cues: [Cue]) -> [Cue] {
        guard cues.count > 1 else { return cues }
        let sentenceEnders = CharacterSet(charactersIn: ".!?。！？")
        var sentences: [Cue] = []
        for cue in cues {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = sentences.last {
                let lastEndsSentence = last.text.unicodeScalars.last.map { sentenceEnders.contains($0) } ?? false
                let gap = cue.startMs - last.endMs
                let maxGap = startsNewEnglishSentence(text) ? 140 : 280
                let combinedDuration = cue.endMs - last.startMs
                let combinedLen = last.text.count + text.count
                if !lastEndsSentence && gap <= maxGap && combinedDuration <= 14_000 && combinedLen <= 220 {
                    let needsSpace = !(last.text.last?.isCJK ?? false) && !(text.first?.isCJK ?? false)
                    sentences[sentences.count - 1].text = last.text + (needsSpace ? " " : "") + text
                    sentences[sentences.count - 1].endMs = max(last.endMs, cue.endMs)
                    continue
                }
            }
            sentences.append(Cue(startMs: cue.startMs, endMs: cue.endMs, text: text))
        }

        // 将过长的完整句按自然语义停顿（新句起头/逗号/从句连词/词边界）拆分为适合单行展示的片段，按字符长度比例分配时间轴
        var result: [Cue] = []
        for sentence in sentences {
            let isCJK = sentence.text.contains(where: \.isCJK)
            let maxChars = isCJK ? 24 : 76
            if sentence.text.count <= maxChars {
                result.append(sentence)
                continue
            }
            let parts = splitTextNaturally(sentence.text, maxChars: maxChars, isCJK: isCJK)
            let totalChars = max(1, parts.reduce(0) { $0 + $1.count })
            let totalMs = max(1, sentence.endMs - sentence.startMs)
            var cursor = sentence.startMs
            for (idx, part) in parts.enumerated() {
                let end: Int
                if idx == parts.count - 1 {
                    end = sentence.endMs
                } else {
                    let share = Int((Double(part.count) / Double(totalChars)) * Double(totalMs))
                    end = min(sentence.endMs, max(cursor + 300, cursor + share))
                }
                result.append(Cue(startMs: cursor, endMs: max(end, cursor + 1), text: part))
                cursor = end
            }
        }
        return clampOverlaps(repairSubtitleBoundaries(result))
    }

    /// 断句质检守门：扫描相邻字幕边界，自动修复行尾悬空词（如 `...phone I` / `...duck Oh,`）和被劈开的连续专有名词（如 `Codex` | `Cloud`）。
    static func repairSubtitleBoundaries(_ cues: [Cue]) -> [Cue] {
        guard cues.count > 1 else { return cues }
        var out = cues
        for i in 0..<(out.count - 1) {
            let gap = out[i + 1].startMs - out[i].endMs
            guard gap <= 320 else { continue }
            var left = out[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            var right = out[i + 1].text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !left.contains(where: \.isCJK), !right.contains(where: \.isCJK) else { continue }

            // 1. 若上一句未结束而下一句开头只有一个紧贴句末标点的词（如 "you? Well..." / "it. What..."），把该词拉回上一句末尾，避免劈碎句子
            if !(left.last.map { ".!?".contains($0) } ?? false),
               let firstSpace = right.firstIndex(of: " ") {
                let firstWord = String(right[..<firstSpace]).trimmingCharacters(in: .whitespaces)
                let rest = String(right[right.index(after: firstSpace)...]).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty, firstWord.count <= 10,
                   firstWord.last.map({ ".!?".contains($0) }) == true {
                    left = left + " " + firstWord
                    right = rest
                    out[i].text = left
                    out[i + 1].text = right
                    continue
                }
            }

            guard let lastSpace = left.lastIndex(of: " ") else { continue }
            let head = String(left[..<lastSpace]).trimmingCharacters(in: .whitespaces)
            let tailWord = String(left[left.index(after: lastSpace)...]).trimmingCharacters(in: .whitespaces)
            guard !head.isEmpty, !tailWord.isEmpty else { continue }
            let tailClean = tailWord.trimmingCharacters(in: CharacterSet.punctuationCharacters).lowercased()
            let rightFirstWord = right.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            let hasEndingPunctuation = tailWord.last.map { ".!?,;:".contains($0) } ?? false
            let isDangling = !hasEndingPunctuation && danglingTrailingWords.contains(tailClean)
            let isSplitProperNoun = !hasEndingPunctuation
                && (tailWord.first.map { $0.isASCII && $0.isUppercase } ?? false)
                && (rightFirstWord.first.map { $0.isASCII && $0.isUppercase } ?? false)
                && !(rightFirstWord == "I" || rightFirstWord.hasPrefix("I'"))
            guard isDangling || isSplitProperNoun else { continue }
            out[i].text = head
            out[i + 1].text = tailWord + " " + right
        }
        return out
    }

    private static func splitTextNaturally(_ text: String, maxChars: Int, isCJK: Bool) -> [String] {
        var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var chunks: [String] = []
        let softBreaks: Set<Character> = [",", ";", ":", "，", "；", "：", "、"]
        let clauseWords: Set<String> = ["and", "but", "so", "or", "which", "that", "because", "when", "while", "where", "who", "if", "to", "for"]
        let newSentenceWords: Set<String> = ["I", "I'm", "I'll", "I'd", "I've", "Instead", "Now", "So", "But", "First", "Second", "Let's", "Hey", "Oh", "Oh,", "Okay", "Okay,", "If", "Then"]
        while remaining.count > maxChars {
            let chars = Array(remaining)
            let pieceCount = (chars.count + maxChars - 1) / maxChars
            let target = min(maxChars, max(maxChars / 2, chars.count / pieceCount))
            let minIdx = max(1, Int(Double(target) * 0.45))
            // 防孤儿尾：若切在太靠右的位置只剩 1–2 个词（< 14 字符），把上界往左收，强制均衡拆成两半
            let orphanFloor = isCJK ? 5 : 14
            let safeMax = chars.count - orphanFloor > minIdx ? min(maxChars, chars.count - orphanFloor) : min(chars.count - 1, maxChars)
            let maxIdx = max(minIdx, min(chars.count - 1, safeMax))
            var splitAt: Int? = nil
            // 1) 无标点英文中优先在「新句起头的大写引导词」之前断句（如 ...in my notes | Instead of...）
            if !isCJK {
                var bestStartDist = Int.max
                for idx in minIdx...maxIdx where chars[idx] == " " {
                    var end = idx + 1
                    while end < chars.count && chars[end] != " " { end += 1 }
                    if end > idx + 1 {
                        let word = String(chars[(idx + 1)..<end])
                        if newSentenceWords.contains(word) && !isAwkwardEnglishSplit(chars, at: idx) {
                            let dist = abs(idx - target)
                            if dist < bestStartDist { bestStartDist = dist; splitAt = idx }
                        }
                    }
                }
            }
            // 2) 其次在最接近均衡中点 target 的逗号/分号处断句（避开行尾悬空词如 You, / Oh,）
            if splitAt == nil {
                var bestDist = Int.max
                for idx in minIdx...maxIdx {
                    if softBreaks.contains(chars[idx - 1]) {
                        if !isCJK && idx < chars.count && chars[idx] == " " && isAwkwardEnglishSplit(chars, at: idx) { continue }
                        let dist = abs(idx - target)
                        if dist < bestDist { bestDist = dist; splitAt = idx }
                    }
                }
            }
            // 3) 英文在靠近中点 target 的从句连词前断句（and / but / which / that / to 等）
            if splitAt == nil && !isCJK {
                var bestClauseDist = Int.max
                for idx in minIdx...maxIdx where chars[idx] == " " {
                    if isAwkwardEnglishSplit(chars, at: idx) { continue }
                    var end = idx + 1
                    while end < chars.count && chars[end].isLetter { end += 1 }
                    if end > idx + 1 {
                        let word = String(chars[(idx + 1)..<end]).lowercased()
                        if clauseWords.contains(word) {
                            let dist = abs(idx - target)
                            if dist < bestClauseDist { bestClauseDist = dist; splitAt = idx }
                        }
                    }
                }
            }
            // 4) 其次找最接近均衡中点 target 的干净空格边界（避开悬空词和专有名词中间）
            if splitAt == nil {
                if !isCJK {
                    var bestSpaceDist = Int.max
                    for idx in minIdx...maxIdx where chars[idx] == " " {
                        if isAwkwardEnglishSplit(chars, at: idx) { continue }
                        let dist = abs(idx - target)
                        if dist < bestSpaceDist { bestSpaceDist = dist; splitAt = idx }
                    }
                    if splitAt == nil {
                        for idx in minIdx...maxIdx where chars[idx] == " " {
                            let dist = abs(idx - target)
                            if dist < bestSpaceDist { bestSpaceDist = dist; splitAt = idx }
                        }
                    }
                    if splitAt == nil {
                        for idx in maxIdx..<chars.count where chars[idx] == " " {
                            splitAt = idx; break
                        }
                    }
                } else if maxIdx > 0, maxIdx < chars.count,
                          chars[maxIdx - 1].isASCII && (chars[maxIdx - 1].isLetter || chars[maxIdx - 1].isNumber),
                          chars[maxIdx].isASCII && (chars[maxIdx].isLetter || chars[maxIdx].isNumber) {
                    // 切割点落在英文单词/数字中间：向左回退到单词边界（空格或汉字）
                    for idx in stride(from: maxIdx - 1, through: minIdx, by: -1) {
                        let c = chars[idx]
                        if c == " " || c.isCJK { splitAt = idx; break }
                    }
                }
            }
            let cut = splitAt ?? maxIdx
            let head = String(chars[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(chars[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { chunks.append(head) }
            if tail.isEmpty { break }
            remaining = tail
        }
        if !remaining.isEmpty { chunks.append(remaining) }
        return chunks
    }

    /// 影视中文字幕规范：
    /// 折叠内部换行为单行；将句中及行尾的中文句号、逗号、顿号、分号替换为自然空格（保留问号、感叹号、省略号、引号与小数点）。
    static func sanitizeChineseSubtitleLine(_ text: String) -> String {
        var line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.contains(where: \.isCJK) else { return line }
        for mark in ["。", "，", "、", "；"] {
            line = line.replacingOccurrences(of: mark, with: " ")
        }
        line = line.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let trailingRemovable: Set<Character> = [",", ";"]
        while let last = line.last, trailingRemovable.contains(last) {
            line.removeLast()
        }
        return line.trimmingCharacters(in: .whitespaces)
    }

    private static func suffixPrefixOverlap(_ a: String, _ b: String) -> Int? {
        let aChars = Array(a)
        let bChars = Array(b)
        let maxLen = min(aChars.count, bChars.count, 40)
        guard maxLen >= 4 else { return nil }
        for len in stride(from: maxLen, through: 4, by: -1) {
            if aChars[(aChars.count - len)...].elementsEqual(bChars[..<len]) {
                return len
            }
        }
        return nil
    }

    static func renderSRT(_ cues: [Cue]) -> String {
        cues.enumerated().map { idx, cue in
            "\(idx + 1)\n\(formatSRTTimestamp(cue.startMs)) --> \(formatSRTTimestamp(cue.endMs))\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    static func formatASSTimestamp(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let h = clamped / 3_600_000
        let m = (clamped % 3_600_000) / 60_000
        let s = (clamped % 60_000) / 1000
        let cs = (clamped % 1000) / 10
        return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
    }

    private static func escapeASS(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "＼")
            .replacingOccurrences(of: "{", with: "（")
            .replacingOccurrences(of: "}", with: "）")
    }

    /// 生成影视规范样式的 ASS 字幕（1920×1080 基准）：
    /// 中文主行 PingFang SC 58px 加粗纯白细黑边，英文副行 Helvetica Neue 38px 柔和浅灰紧贴下方；
    /// 两个字体均为 macOS libass / CoreText 100% 公开可命中字体，避免私有字体回退导致字形怪异。
    static func renderASS(_ cues: [Cue], bilingual: Bool) -> String {
        let header = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        ScaledBorderAndShadow: yes
        WrapStyle: 2

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,PingFang SC,58,&H00FFFFFF,&H000000FF,&H00181818,&H64000000,1,0,0,0,100,100,0,0,1,2.4,1.0,2,60,60,44,1
        Style: Secondary,Helvetica Neue,38,&H00E4E4E4,&H000000FF,&H00181818,&H64000000,0,0,0,0,100,100,0,0,1,1.8,0.8,2,60,60,44,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        """
        let lines = cues.map { cue -> String in
            let start = formatASSTimestamp(cue.startMs)
            let end = formatASSTimestamp(max(cue.endMs, cue.startMs + 100))
            let body: String
            if bilingual, let nl = cue.text.firstIndex(of: "\n") {
                let top = escapeASS(String(cue.text[..<nl]))
                let bottom = escapeASS(String(cue.text[cue.text.index(after: nl)...]))
                body = "\(top)\\N{\\rSecondary}\(bottom)"
            } else {
                body = escapeASS(cue.text.replacingOccurrences(of: "\n", with: "\\N"))
            }
            return "Dialogue: 0,\(start),\(end),Default,,0,0,0,,\(body)"
        }
        return header + "\n" + lines.joined(separator: "\n") + "\n"
    }

    // MARK: - AI 批量润色与翻译

    /// 解析模型返回的译文：优先解析严格 JSON 键值（`{"1":"译文",...}`），兼容 `[1] 译文` 行格式；严格保证长度与输入一致，缺失项回退原文。
    static func mergeAIResponse(_ response: String, originals: [String], bilingual: Bool) -> (texts: [String], accepted: Int) {
        var map: [Int: String] = [:]
        if let jsonMap = parseJSONTranslationMap(response, expectedCount: originals.count), !jsonMap.isEmpty {
            map = jsonMap
        } else {
            var duplicates: Set<Int> = []
            for rawLine in response.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
                let idxStr = line[line.index(after: line.startIndex)..<close]
                guard let num = Int(idxStr), num >= 1, num <= originals.count else { continue }
                let text = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                if map.updateValue(text, forKey: num - 1) != nil { duplicates.insert(num - 1) }
            }
            for index in duplicates { map[index] = nil }
        }
        let texts = originals.enumerated().map { i, orig in
            guard let polished = map[i], !polished.isEmpty else { return orig }
            if bilingual, polished.lowercased() != orig.lowercased() {
                return "\(polished)\n\(orig)"
            }
            return polished
        }
        return (texts, map.count)
    }

    private static func parseJSONTranslationMap(_ response: String, expectedCount: Int) -> [Int: String]? {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end else { return nil }
        let jsonSlice = String(trimmed[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var map: [Int: String] = [:]
        for (key, value) in dict {
            let digits = key.trimmingCharacters(in: CharacterSet(charactersIn: "[] #"))
            guard let num = Int(digits), num >= 1, num <= expectedCount,
                  let text = value as? String else { continue }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { map[num - 1] = clean }
        }
        return map
    }

    /// 从全片字幕中扫描疑似专有名词/实体候选（多词大写短语、带数字/版本号词、缩写词、高频专名），
    /// 避免仅抽样 60 行时漏掉中后段出现的长尾人名、模型名或产品名。
    static func extractCandidateEntities(from cues: [Cue], limit: Int = 30) -> [String] {
        let stopWords: Set<String> = [
            "the", "this", "that", "these", "those", "there", "here", "what", "when", "where", "which", "who",
            "why", "how", "and", "but", "for", "with", "from", "into", "about", "after", "before", "because",
            "just", "really", "actually", "basically", "obviously", "however", "therefore", "meanwhile",
            "today", "tomorrow", "yesterday", "now", "then", "well", "yeah", "yes", "okay", "sure", "right",
            "thank", "thanks", "please", "sorry", "hello", "hey", "welcome", "everyone", "guys", "folks",
            "i", "we", "you", "he", "she", "it", "they", "my", "our", "your", "his", "her", "its", "their",
            "so", "if", "as", "in", "on", "at", "to", "of", "by", "or", "an", "a", "is", "are", "was", "were"
        ]
        let phrasePattern = try? NSRegularExpression(pattern: #"\b(?:[A-Z][a-zA-Z0-9._+-]*\s+){1,3}[A-Z][a-zA-Z0-9._+-]*\b"#)
        let techTokenPattern = try? NSRegularExpression(pattern: #"\b(?:[A-Za-z]+[-._]?\d+(?:\.\d+)*(?:[A-Za-z0-9-]*)|[A-Z]{2,}[A-Za-z0-9-]*)\b"#)
        let capWordPattern = try? NSRegularExpression(pattern: #"\b[A-Z][a-z]{2,}\b"#)

        var counts: [String: Int] = [:]
        var firstSeenOrder: [String: Int] = [:]
        var seq = 0

        func record(_ raw: String, weight: Int = 1) {
            let token = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
            guard token.count >= 2, token.count <= 48 else { return }
            let lower = token.lowercased()
            guard !stopWords.contains(lower) else { return }
            if firstSeenOrder[token] == nil {
                firstSeenOrder[token] = seq
                seq += 1
            }
            counts[token, default: 0] += weight
        }

        for cue in cues {
            let text = cue.text
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let phrasePattern {
                for m in phrasePattern.matches(in: text, range: range) {
                    if let r = Range(m.range, in: text) {
                        let phrase = String(text[r])
                        let words = phrase.split(separator: " ")
                        if words.contains(where: { !stopWords.contains($0.lowercased()) }) {
                            record(phrase, weight: 3)
                        }
                    }
                }
            }
            if let techTokenPattern {
                for m in techTokenPattern.matches(in: text, range: range) {
                    if let r = Range(m.range, in: text) {
                        record(String(text[r]), weight: 2)
                    }
                }
            }
            if let capWordPattern {
                for m in capWordPattern.matches(in: text, range: range) {
                    if let r = Range(m.range, in: text) {
                        // 跳过句首单词，减少普通句首大写词噪音
                        if m.range.location > 0 {
                            record(String(text[r]), weight: 1)
                        }
                    }
                }
            }
        }

        return counts
            .filter { $0.value >= 2 }
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                return (firstSeenOrder[a.key] ?? 0) < (firstSeenOrder[b.key] ?? 0)
            }
            .prefix(limit)
            .map(\.key)
    }

    /// 翻译前抽取全片统一术语表（头 + 中 + 尾三段抽样 + 全片候选实体扫描，5–20 条核心专有名词/术语），确保前后批次译名 100% 一致。
    private static func extractGlossary(title: String, cues: [Cue], config: SubtitlePolishConfig) async -> [String] {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !config.model.isEmpty,
              let url = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else { return [] }
        // 覆盖全片均匀抽样（最多 60 行），确保中后段出现的产品名、人名和疑似听写错词也能进入术语表
        let sampleLines: [String]
        if cues.count <= 60 {
            sampleLines = cues.map(\.text)
        } else {
            let slices = 6
            let perSlice = 10
            var picked: [String] = []
            for s in 0..<slices {
                let start = (cues.count - perSlice) * s / max(1, slices - 1)
                picked += cues[start..<min(cues.count, start + perSlice)].map(\.text)
            }
            sampleLines = picked
        }
        let sample = sampleLines.joined(separator: "\n")
        let candidates = extractCandidateEntities(from: cues)
        let candidateSection = candidates.isEmpty ? "" : "\n\n全片高频专名/实体候选（供核对拼写与统一译法）：\n" + candidates.joined(separator: "、")
        let prompt = """
        从下面视频标题、全片候选实体与字幕抽样中提取 5 到 20 条「术语与听写纠错表」，包含：
        1. 全片需统一译法的人名、品牌、模型/产品名、版本号与核心术语（如 ChatGPT、OpenAI、Anthropic、Qwen、Codex 保留英文，AI agent 译为 AI 智能体等）；
        2. 明显的语音听写同音错词与长尾实体拼写核对（结合视频标题与上下文，纠正 ASR 把新词/专名听偏的拼写，例如把 Qwen 3.8-Max 误听成 Quin 3.8 Max、把 Anthropic 误听成 on the tropics、把 Demis 误听成 demos 等），直接写出「错词或原文 = 规范译文/规范拼写」。
        每行输出一条，格式严格为「原文 = 译文」，不要输出任何解释或编号。
        """
        let userContent = "标题：\(title)\(candidateSection)\n\n片段：\n\(sample)"
        var payload: [String: Any] = ["model": config.model]
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if config.provider == .anthropic {
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payload["system"] = prompt
            payload["max_tokens"] = 600
            payload["messages"] = [["role": "user", "content": userContent]]
        } else {
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            payload["temperature"] = 0.1
            payload["messages"] = [
                ["role": "system", "content": prompt],
                ["role": "user", "content": userContent],
            ]
        }
        applyLowThinkingOptions(to: &payload, provider: config.provider, model: config.model)
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let cfg = URLSessionConfiguration.ephemeral
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let content = responseText(data, provider: config.provider) else { return [] }
        return content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.contains("=") && $0.count <= 80 }
            .prefix(20)
            .map { $0 }
    }

    struct MergedSplitAnchor: Sendable {
        let firstEndMs: Int
        let secondStartMs: Int
        let firstSource: String
        let secondSource: String
    }

    /// 跨行残句合句：当相邻两条英文/外语字幕前条未闭合、停顿极短（< 350ms）且合并后仍紧凑时合为完整语义句，供模型做地道中文意译。
    static func mergeBrokenClausesForTranslation(_ cues: [Cue]) -> (cues: [Cue], splits: [MergedSplitAnchor?]) {
        guard cues.count >= 2 else { return (cues, Array(repeating: nil, count: cues.count)) }
        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？"]
        var merged: [Cue] = []
        var splits: [MergedSplitAnchor?] = []
        var i = 0
        while i < cues.count {
            let cur = cues[i]
            if i + 1 < cues.count {
                let nxt = cues[i + 1]
                let curText = cur.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let nxtText = nxt.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let gapMs = nxt.startMs - cur.endMs
                let combinedDuration = nxt.endMs - cur.startMs
                let curEndsSentence = curText.last.map { terminators.contains($0) } ?? false
                let curWords = curText.split(whereSeparator: \.isWhitespace).count
                let nxtWords = nxtText.split(whereSeparator: \.isWhitespace).count
                let startsLower = nxtText.first?.isLowercase == true
                if !curEndsSentence && gapMs >= 0 && gapMs <= 350 && combinedDuration <= 5500
                    && (curWords + nxtWords) <= 22 && (startsLower || curWords <= 7 || nxtWords <= 6) {
                    merged.append(Cue(startMs: cur.startMs, endMs: nxt.endMs, text: curText + " " + nxtText))
                    splits.append(MergedSplitAnchor(firstEndMs: cur.endMs, secondStartMs: nxt.startMs, firstSource: curText, secondSource: nxtText))
                    i += 2
                    continue
                }
            }
            merged.append(cur)
            splits.append(nil)
            i += 1
        }
        return (merged, splits)
    }

    /// 译后按意群空格舒适重切：若合并意译后的中文超过 24 汉字，按原时间锚点在最靠近中点的空格处切回两行，保持单行阅读节奏。
    static func splitMergedTranslationsIfNeeded(_ cues: [Cue], splits: [MergedSplitAnchor?], bilingual: Bool) -> [Cue] {
        guard cues.count == splits.count else { return cues }
        var out: [Cue] = []
        for i in 0..<cues.count {
            let cue = cues[i]
            guard let anchor = splits[i] else {
                out.append(cue)
                continue
            }
            let topLine = bilingual
                ? String(cue.text.split(whereSeparator: \.isNewline).first ?? "")
                : cue.text
            let trimmedTop = topLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let cjkCount = trimmedTop.filter(\.isCJK).count
            guard cjkCount >= 24, let splitIndex = bestChineseClauseSplitIndex(in: trimmedTop) else {
                out.append(cue)
                continue
            }
            let firstZh = String(trimmedTop[..<splitIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let secondZh = String(trimmedTop[splitIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !firstZh.isEmpty, !secondZh.isEmpty else {
                out.append(cue)
                continue
            }
            let firstText = bilingual ? "\(firstZh)\n\(anchor.firstSource)" : firstZh
            let secondText = bilingual ? "\(secondZh)\n\(anchor.secondSource)" : secondZh
            out.append(Cue(startMs: cue.startMs, endMs: max(cue.startMs + 200, anchor.firstEndMs), text: firstText))
            out.append(Cue(startMs: min(anchor.secondStartMs, cue.endMs - 200), endMs: cue.endMs, text: secondText))
        }
        return out
    }

    private static func bestChineseClauseSplitIndex(in text: String) -> String.Index? {
        let mid = text.count / 2
        var bestIdx: String.Index?
        var bestDist = Int.max
        for (offset, ch) in text.enumerated() {
            guard ch == " " || ch == "，" || ch == "," || ch == "、" else { continue }
            guard offset >= 6, offset <= text.count - 6 else { continue }
            let dist = abs(offset - mid)
            if dist < bestDist {
                bestDist = dist
                bestIdx = text.index(text.startIndex, offsetBy: offset)
            }
        }
        return bestIdx
    }

    /// 静音场景切批（Scene Chunking）：在目标批次大小附近优先寻找 ≥ 1.8 秒的静音停顿或句末标点，避免拦腰截断一段对话。
    static func buildSceneBatches(cues: [Cue], targetSize: Int) -> [Range<Int>] {
        guard !cues.isEmpty else { return [] }
        let step = max(1, targetSize)
        var ranges: [Range<Int>] = []
        var start = 0
        let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？"]

        while start < cues.count {
            let idealEnd = min(start + step, cues.count)
            if idealEnd == cues.count || step < 4 {
                ranges.append(start..<idealEnd)
                start = idealEnd
                continue
            }
            let minEnd = max(start + max(2, step - 2), start + 1)
            let maxEnd = min(cues.count, start + step + 2)
            var bestEnd = idealEnd
            var bestScore = -1

            for candidate in minEnd...maxEnd {
                if candidate == cues.count {
                    bestEnd = candidate
                    break
                }
                let gapMs = cues[candidate].startMs - cues[candidate - 1].endMs
                let prevText = cues[candidate - 1].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let endsSentence = prevText.last.map { sentenceEnders.contains($0) } ?? false
                let distancePenalty = abs(candidate - idealEnd)
                var score = 0
                if gapMs >= 1800 { score += 10 }
                else if gapMs >= 800 { score += 4 }
                if endsSentence { score += 5 }
                score -= distancePenalty
                if score > bestScore {
                    bestScore = score
                    bestEnd = candidate
                }
            }
            ranges.append(start..<bestEnd)
            start = bestEnd
        }
        return ranges
    }

    /// 零耗时本地质检：筛出漏翻/残余英文、译文等于原文、或单行超长（> 32 字）的少数问题句，交给单条精准精修。
    static func findProblematicTranslationIndices(sources: [String], translations: [String], bilingual: Bool, limit: Int) -> [Int] {
        var result: [Int] = []
        let count = min(sources.count, translations.count)
        for i in 0..<count {
            let src = sources[i].split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard src.contains(where: { $0.isLetter && $0.isASCII }) else { continue }
            let rawTrans = translations[i]
            let top = (bilingual ? String(rawTrans.split(whereSeparator: \.isNewline).first ?? "") : rawTrans)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCJK = top.contains { $0.isCJK }
            let sameAsSource = top.caseInsensitiveCompare(src) == .orderedSame
            let cjkCount = top.filter(\.isCJK).count
            let asciiLetters = top.filter { $0.isASCII && $0.isLetter }.count
            let heavilyMixed = hasCJK && asciiLetters > max(18, cjkCount * 2) && src.count > 16
            if !hasCJK || sameAsSource || heavilyMixed {
                result.append(i)
                if result.count >= limit { break }
            }
        }
        return result
    }

    private static func callAI(batch: [String], config: SubtitlePolishConfig, translate: Bool, bilingual: Bool,
                               glossary: [String] = [], toEnglish: Bool = false,
                               title: String = "", prevContext: [String] = [], nextContext: [String] = []) async -> (texts: [String], accepted: Int, error: String?) {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !config.model.isEmpty,
              let url = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else { return (batch, 0, L("AI 字幕服务尚未配置")) }
        let jsonItems = batch.enumerated().map { index, text -> String in
            let clean = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            let escaped = (try? JSONSerialization.data(withJSONObject: [clean]))
                .flatMap { String(data: $0, encoding: .utf8) }
                .map { String($0.dropFirst().dropLast()) } ?? "\"\(clean)\""
            return "  \"\(index + 1)\": \(escaped)"
        }.joined(separator: ",\n")
        let numberedJSON = "{\n\(jsonItems)\n}"
        var userBlocks: [String] = []
        if !title.isEmpty { userBlocks.append("视频主题：\(title)") }
        if !prevContext.isEmpty {
            let ctx = prevContext.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n")
            userBlocks.append("前文语境（仅供参考，绝不要输出到 JSON 中）：\n\(ctx)")
        }
        userBlocks.append("待处理字幕 JSON（共 \(batch.count) 条，键为 \"1\" 到 \"\(batch.count)\"）：\n\(numberedJSON)")
        if !nextContext.isEmpty {
            let ctx = nextContext.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n")
            userBlocks.append("后文语境（仅供参考，用来理解跨行未完的句子，绝不要输出到 JSON 中）：\n\(ctx)")
        }
        let userContent = userBlocks.joined(separator: "\n\n")
        let glossaryBlock = glossary.isEmpty ? "" : "\n全片统一术语表（务必严格遵守）：\n" + glossary.joined(separator: "\n")
        let systemPrompt = toEnglish
            ? """
            Translate each entry of the input JSON object into natural, concise English. Preserve names, facts, and numbers.
            Return ONLY a valid JSON object with the exact same string keys "1" through "\(batch.count)", strictly 1-to-1 with no shifting, merging, or extra text.
            """
            : translate
            ? """
            你是一名专业影视字幕组翻译。请结合视频主题与前文语境，先识别并纠正自动字幕中明显的语音听写错误（同音误听、专有名词拼写偏差、口语简称误识），再将下面 JSON 对象中每条外语字幕意译为地道、自然、简练的简体中文口语，去掉生硬翻译腔，保留数字与原意。
            严格遵守以下两条铁律：
            1. 严格一一对应：每个键 "k" 的值只能翻译原 JSON 中键 "k" 对应的那句话，绝不能跳行、合并、拆分，也绝不能把下一条的内容提前挪到上一条。
            2. 国内影视中文字幕规范：中文不用句号、逗号、顿号，句中停顿用空格隔开（仅保留问号、感叹号、引号），单行简洁不换行。\(glossaryBlock)
            只输出一个合法 JSON 对象，键必须与输入完全一致（"1" 到 "\(batch.count)"），不要输出 Markdown 代码块或任何解释。
            """
            : """
            你是一名专业影视字幕校对。逐条检查下面 JSON 对象中的字幕，修正错别字、确定的听写错误、标点与大小写，原语种与原意照留，正确的条目照原样返回。
            只输出一个合法 JSON 对象，键必须与输入完全一致（"1" 到 "\(batch.count)"），严格一一对应，不要输出任何解释。
            """
        var payload: [String: Any] = ["model": config.model]
        var req = URLRequest(url: url, timeoutInterval: config.usesLocalEndpoint ? 180 : 90)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if config.provider == .anthropic {
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payload["system"] = systemPrompt
            payload["max_tokens"] = 3000
            payload["messages"] = [["role": "user", "content": userContent]]
        } else {
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            payload["temperature"] = 0.2
            if config.usesLocalEndpoint || config.provider == .ollama {
                payload["response_format"] = ["type": "json_object"]
            }
            payload["messages"] = [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent],
            ]
        }
        applyLowThinkingOptions(to: &payload, provider: config.provider, model: config.model)
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let cfg = URLSessionConfiguration.ephemeral
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        do {
            var data = Data()
            var response: URLResponse?
            // 云端高并发下偶发 429 限流时自动指数退避重试 1 次
            for attempt in 0..<2 {
                let (d, r) = try await session.data(for: req)
                data = d
                response = r
                if let http = r as? HTTPURLResponse, http.statusCode == 429, !config.usesLocalEndpoint, attempt == 0 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                break
            }
            guard let http = response as? HTTPURLResponse else {
                return (batch, 0, L("AI 字幕服务响应无效"))
            }
            guard http.statusCode == 200 else {
                let message: String
                switch http.statusCode {
                case 401, 403: message = L("AI 字幕服务拒绝授权，请检查密钥和权限")
                case 402: message = L("AI 字幕服务余额不足")
                case 429: message = L("AI 字幕服务请求过于频繁")
                default: message = L("AI 字幕服务返回错误") + " (HTTP \(http.statusCode))"
                }
                return (batch, 0, message)
            }
            guard let content = responseText(data, provider: config.provider), !content.isEmpty else {
                return (batch, 0, L("AI 字幕服务未返回可用文本"))
            }
            let result = mergeAIResponse(content, originals: batch, bilingual: bilingual)
            if toEnglish { return (result.texts, result.accepted, nil) }
            let formatted = translate ? result.texts.map { entry -> String in
                if bilingual, let splitIdx = entry.firstIndex(of: "\n") {
                    let top = sanitizeChineseSubtitleLine(String(entry[..<splitIdx]))
                    let bottom = String(entry[entry.index(after: splitIdx)...])
                    return "\(top)\n\(bottom)"
                }
                return sanitizeChineseSubtitleLine(entry)
            } : result.texts
            return (formatted, result.accepted, nil)
        } catch let error as URLError where error.code == .timedOut {
            return (batch, 0, L("AI 字幕服务响应超时"))
        } catch {
            return (batch, 0, L("连不上 AI 字幕服务，请检查网络"))
        }
    }

    static func responseText(_ data: Data, provider: SubtitlePolishConfig.Provider) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if provider == .anthropic {
            let blocks = obj["content"] as? [[String: Any]] ?? []
            return blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
        }
        let choices = obj["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        return message?["content"] as? String
    }

    /// 为支持关闭/降低思考档位的服务商附加对应参数（加快字幕翻译速度并省费；不认识的自定义兼容接口不乱传额外字段）。
    static func applyLowThinkingOptions(to payload: inout [String: Any], provider: SubtitlePolishConfig.Provider, model: String) {
        let lower = model.lowercased()
        switch provider {
        case .deepseek:
            if !lower.contains("reasoner") {
                payload["thinking"] = ["type": "disabled"]
            }
        case .kimi:
            if lower.contains("k2") || lower.contains("thinking") {
                payload["thinking"] = ["type": "disabled"]
            }
        case .doubao:
            if lower.contains("seed") || lower.contains("doubao") {
                payload["thinking"] = ["type": "disabled"]
            }
        case .qwen:
            if lower.hasPrefix("qwen3") || lower.hasPrefix("qwen4") || lower.contains("qwq") {
                payload["enable_thinking"] = false
            }
        case .zhipu:
            if lower.contains("glm-5.3") {
                payload["reasoning_effort"] = "low"
            } else if lower.contains("glm-4.5") || lower.contains("glm-5") {
                payload["thinking"] = ["type": "disabled"]
            }
        case .openai:
            if lower.hasPrefix("gpt-5") || lower.hasPrefix("gpt-6") || lower.hasPrefix("o3") || lower.hasPrefix("o4") {
                payload["reasoning_effort"] = lower.hasPrefix("gpt-6") ? "none" : "low"
            }
        case .gemini:
            if lower.contains("gemini-2.5") || lower.contains("gemini-3") {
                payload["reasoning_effort"] = "minimal"
            } else if lower.contains("gemini-4") {
                payload["reasoning_effort"] = "low"
            }
        case .anthropic:
            if lower.contains("haiku") || lower.contains("sonnet") {
                payload["thinking"] = ["type": "disabled"]
            }
        case .ollama:
            if lower.contains("qwen3") || lower.contains("qwq") || lower.contains("deepseek-r1") {
                payload["think"] = false
            }
        case .custom:
            break
        }
    }

    /// 设置窗口「测试连接」：同步服务商最新模型列表（去重），并用当前选中模型发一条极短探测请求真正验证可用性。
    static func testAndFetchModels(config: SubtitlePolishConfig, overrideKey: String? = nil) async -> (ok: Bool, models: [String], message: String) {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = (overrideKey?.isEmpty == false ? overrideKey! : config.effectiveAPIKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, let modelsURL = URL(string: base + "/models"), modelsURL.host != nil else {
            return (false, [], L("请先填写有效的接口地址"))
        }
        if config.provider.needsAPIKey && config.provider != .custom && key.isEmpty {
            return (false, [], L("请先粘贴 API 密钥"))
        }
        let cfg = URLSessionConfiguration.ephemeral
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: modelsURL, timeoutInterval: 12)
        req.httpMethod = "GET"
        if !key.isEmpty {
            if config.provider == .anthropic {
                req.setValue(key, forHTTPHeaderField: "x-api-key")
                req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            } else {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        }
        var sorted: [String] = []
        var modelsStatus = 0
        do {
            let (data, resp) = try await session.data(for: req)
            modelsStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch modelsStatus {
            case 200:
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let arr = obj?["data"] as? [[String: Any]] ?? []
                let excluded = ["embed", "whisper", "tts", "dall-e", "imagen", "moderation", "audio", "realtime", "transcribe", "rerank", "bge-"]
                var ids: [String] = []
                var seen = Set<String>()
                for item in arr {
                    guard var id = item["id"] as? String, !id.isEmpty else { continue }
                    if id.hasPrefix("models/") { id = String(id.dropFirst("models/".count)) }
                    let lower = id.lowercased()
                    if excluded.contains(where: { lower.contains($0) }) { continue }
                    if seen.insert(lower).inserted { ids.append(id) }
                }
                sorted = ids.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            case 401: return (false, [], L("服务拒绝了这把密钥（401），请确认密钥有效且已复制完整"))
            case 403: return (false, [], L("没有权限（403），请确认密钥权限或当前代理节点"))
            case 402: return (false, [], L("账户余额不足（402）"))
            case 429: return (false, [], L("请求太频繁，稍后再试"))
            case 404: break
            default: return (false, [], String(localized: "服务返回错误（\(modelsStatus)）"))
            }
        } catch {
            return (false, [], L("连接不上，请检查接口地址和网络"))
        }

        let probeModel: String = {
            let current = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty { return current }
            return sorted.first ?? config.provider.defaultModel
        }()
        guard !probeModel.isEmpty,
              let chatURL = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else {
            let msg = sorted.isEmpty ? L("连接成功") : String(localized: "连接成功，已同步 \(sorted.count) 个最新模型")
            return (true, sorted, msg)
        }
        var probeReq = URLRequest(url: chatURL, timeoutInterval: config.usesLocalEndpoint ? 30 : 15)
        probeReq.httpMethod = "POST"
        probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "model": probeModel,
            "max_tokens": 8,
            "messages": [["role": "user", "content": "Reply OK"]],
        ]
        if config.provider == .anthropic {
            probeReq.setValue(key, forHTTPHeaderField: "x-api-key")
            probeReq.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            if !key.isEmpty { probeReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            payload["temperature"] = 0
        }
        applyLowThinkingOptions(to: &payload, provider: config.provider, model: probeModel)
        probeReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (_, resp) = try await session.data(for: probeReq)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                let msg = sorted.isEmpty
                    ? String(localized: "连接成功，模型 \(probeModel) 已验证可用")
                    : String(localized: "连接成功，模型 \(probeModel) 已验证可用（已同步 \(sorted.count) 个模型）")
                return (true, sorted, msg)
            }
            if code == 401 { return (false, sorted, L("服务拒绝了这把密钥（401），请确认密钥有效且已复制完整")) }
            if code == 402 { return (false, sorted, L("账户余额不足（402）")) }
            if code == 429 { return (false, sorted, L("请求太频繁，稍后再试")) }
            return (false, sorted, String(localized: "接口已连通，但当前模型「\(probeModel)」调用失败（HTTP \(code)），请切换其他模型"))
        } catch {
            if modelsStatus == 200 {
                return (false, sorted, String(localized: "接口已连通，但模型「\(probeModel)」响应超时，请稍后重试或换更轻量的模型"))
            }
            return (false, sorted, L("连接不上，请检查接口地址和网络"))
        }
    }

    /// 单批翻译：按模式分流到测试注入、中英双语或常规翻译 / 校对。
    private static func translateBatch(
        texts: [String], prev: [String], next: [String] = [], config: SubtitlePolishConfig, translate: Bool, bilingual: Bool,
        chineseEnglish: Bool, srcIsEnglish: Bool, isChineseSource: Bool, glossary: [String], title: String,
        aiTranslator: (@Sendable (_ batch: [String], _ isChineseSource: Bool, _ bilingual: Bool) async -> (texts: [String], succeeded: Bool))?
    ) async -> (texts: [String], accepted: Int, error: String?) {
        if let aiTranslator {
            let r = await aiTranslator(texts, isChineseSource, bilingual)
            return (r.texts, r.succeeded ? min(r.texts.count, texts.count) : 0, nil)
        }
        if chineseEnglish && !srcIsEnglish {
            async let english = callAI(batch: texts, config: config, translate: true, bilingual: false, toEnglish: true,
                                       title: title, prevContext: prev, nextContext: next)
            async let chinese = callAI(batch: texts, config: config, translate: true, bilingual: false, glossary: glossary,
                                       title: title, prevContext: prev, nextContext: next)
            let (en, zh) = await (english, chinese)
            if zh.accepted == texts.count && en.accepted == texts.count {
                return (zip(zh.texts, en.texts).map { $0 + "\n" + $1 }, texts.count, nil)
            }
            return (texts, 0, en.error ?? zh.error)
        }
        let primary = await callAI(batch: texts, config: config, translate: translate, bilingual: bilingual, glossary: glossary,
                                   title: title, prevContext: prev, nextContext: next)
        // 若模型漏翻/错位导致返回条目数不完整，自动拆半重翻一次，避免整批错位或回退原文
        if primary.error == nil && primary.accepted < texts.count && texts.count >= 4 {
            let mid = texts.count / 2
            let leftTexts = Array(texts[..<mid])
            let rightTexts = Array(texts[mid...])
            let leftNext = Array(rightTexts.prefix(3))
            let rightPrev = Array(leftTexts.suffix(3))
            let (l, r): ((texts: [String], accepted: Int, error: String?), (texts: [String], accepted: Int, error: String?))
            if config.usesLocalEndpoint {
                // 本机模型单卡串行更稳，避免并发把队列撑爆导致卡顿或超时
                let lRes = await callAI(batch: leftTexts, config: config, translate: translate, bilingual: bilingual,
                                        glossary: glossary, title: title, prevContext: prev, nextContext: leftNext)
                let rRes = await callAI(batch: rightTexts, config: config, translate: translate, bilingual: bilingual,
                                        glossary: glossary, title: title, prevContext: rightPrev, nextContext: next)
                (l, r) = (lRes, rRes)
            } else {
                async let left = callAI(batch: leftTexts, config: config, translate: translate, bilingual: bilingual,
                                        glossary: glossary, title: title, prevContext: prev, nextContext: leftNext)
                async let right = callAI(batch: rightTexts, config: config, translate: translate, bilingual: bilingual,
                                         glossary: glossary, title: title, prevContext: rightPrev, nextContext: next)
                (l, r) = await (left, right)
            }
            if l.error == nil && r.error == nil && (l.accepted + r.accepted) > primary.accepted {
                return (l.texts + r.texts, l.accepted + r.accepted, nil)
            }
        }
        return primary
    }

    /// 本地规则体检（零耗时）：找出疑似未译、译文等于原文、或极短外文片段（易被听写错误 / 简称带偏，例如单独的 Chat、Hey）。
    static func suspiciousIndices(sources: [String], translations: [String], limit: Int = 80) -> [Int] {
        var result: [Int] = []
        for i in 0..<min(sources.count, translations.count) {
            let src = sources[i].split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let zh = String(translations[i].split(whereSeparator: \.isNewline).first ?? "").trimmingCharacters(in: .whitespaces)
            guard src.contains(where: { $0.isLetter && $0.isASCII }) else { continue }
            let hasCJK = zh.contains { $0.isCJK }
            let words = src.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.count
            if !hasCJK || zh.caseInsensitiveCompare(src) == .orderedSame || words <= 2 {
                result.append(i)
                if result.count >= limit { break }
            }
        }
        return result
    }

    /// 解析「[编号] 内容」格式的模型输出。
    static func parseNumberedLines(_ content: String) -> [Int: String] {
        var map: [Int: String] = [:]
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"),
                  let n = Int(line[line.index(after: line.startIndex)..<close]) else { continue }
            let text = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            if !text.isEmpty && map[n] == nil { map[n] = text }
        }
        return map
    }

    /// 解析稀疏反思校对返回的 JSON 补丁（只包含需要修正的键 "1".."count"），安全容错 Markdown 代码块。
    static func parseSparseJSONFixes(_ content: String, count: Int) -> [Int: String] {
        var cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: .newlines)
            let body = lines.dropFirst().prefix(while: { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") })
            cleaned = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start <= end,
              let data = String(cleaned[start...end]).data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var fixes: [Int: String] = [:]
        for (k, v) in dict {
            guard let idx = Int(k.trimmingCharacters(in: .whitespaces)), idx >= 1, idx <= count,
                  let text = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            fixes[idx] = text
        }
        return fixes
    }

    /// VideoLingo 风格稀疏反思校对：按 24 条一批复核全片初译，只让模型输出确有误听、错译或生硬直译腔的条目补丁，
    /// 速度快且不破坏时间轴对齐，能抓住上下文逻辑违和的隐蔽错误。
    private static func reflectTranslations(
        cues: [Cue], sources: [String], bilingual: Bool,
        config: SubtitlePolishConfig, glossary: [String], title: String,
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> [Cue] {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !config.model.isEmpty, !cues.isEmpty,
              let url = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else { return cues }

        let reviewBatchSize = 24
        var ranges: [Range<Int>] = []
        var cursor = 0
        while cursor < cues.count {
            let end = min(cursor + reviewBatchSize, cues.count)
            ranges.append(cursor..<end)
            cursor = end
        }
        let flat: (String) -> String = { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        let zhLine: (String) -> String = { String($0.split(whereSeparator: \.isNewline).first ?? "") }
        let glossaryBlock = glossary.isEmpty ? "" : "\n全片统一术语表（务必严格遵守）：\n" + glossary.joined(separator: "\n")
        let system = """
        你是资深影视双语字幕审校。下面给出一段连续字幕的「原文」与「初译」，请结合视频主题、术语表和前后上下文整体通读，专门揪出：
        1. 语音识别同音听错导致违背生活常识或剧情语境的离谱误译（例如把 rode three hours 听成 wrote three hours、把 letter I tore 听成 letter I tour、把人名/公司名/产品名听错），请大胆按真实语境纠正并重译；
        2. 明显的直译腔、逻辑不通、主语错位、跨行割裂导致的语义残缺；
        3. 未遵守术语表或漏翻的条目。
        只输出需要修改的条目 JSON 补丁，键为原编号（如 "3"、"14"），值为润色后的中文译文；如果本批全部准确流畅，直接输出 {}。
        中文不用句号、逗号、顿号，句中停顿用空格（仅保留问号、感叹号、引号）。\(glossaryBlock)
        只输出合法 JSON 对象，不要解释，不要输出 Markdown 代码块。
        """

        let concurrency = config.usesLocalEndpoint ? 1 : 3
        var allFixes: [Int: String] = [:]
        await withTaskGroup(of: (Range<Int>, [Int: String]).self) { group in
            var next = 0
            var doneCount = 0
            func enqueue(_ idx: Int) {
                let range = ranges[idx]
                let lines = range.enumerated().map { offset, i in
                    "\"\(offset + 1)\": {\"src\": \"\(flat(sources[i]).replacingOccurrences(of: "\"", with: "\\\""))\", \"zh\": \"\(zhLine(cues[i].text).replacingOccurrences(of: "\"", with: "\\\""))\"}"
                }.joined(separator: ",\n")
                let user = "视频主题：\(title)\n\n本批字幕（共 \(range.count) 条）：\n{\n\(lines)\n}"
                group.addTask {
                    var payload: [String: Any] = ["model": config.model]
                    var req = URLRequest(url: url, timeoutInterval: 45)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if config.provider == .anthropic {
                        req.setValue(key, forHTTPHeaderField: "x-api-key")
                        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                        payload["system"] = system
                        payload["max_tokens"] = 2000
                        payload["messages"] = [["role": "user", "content": user]]
                    } else {
                        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
                        payload["temperature"] = 0.1
                        payload["messages"] = [["role": "system", "content": system], ["role": "user", "content": user]]
                    }
                    applyLowThinkingOptions(to: &payload, provider: config.provider, model: config.model)
                    req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                    let cfg = URLSessionConfiguration.ephemeral
                    if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
                    let session = URLSession(configuration: cfg)
                    defer { session.finishTasksAndInvalidate() }
                    guard let (data, response) = try? await session.data(for: req),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          let content = responseText(data, provider: config.provider) else { return (range, [:]) }
                    return (range, parseSparseJSONFixes(content, count: range.count))
                }
            }
            while next < min(concurrency, ranges.count) { enqueue(next); next += 1 }
            while let (range, fixes) = await group.next() {
                for (localIdx, fixed) in fixes {
                    allFixes[range.lowerBound + localIdx - 1] = fixed
                }
                doneCount += range.count
                // 进度映射在总量的 80%–99% 区间
                let ratio = Double(doneCount) / Double(max(1, cues.count))
                let mapped = Int(Double(cues.count) * (0.80 + 0.19 * ratio))
                progress?(min(cues.count - 1, max(1, mapped)), cues.count)
                if next < ranges.count { enqueue(next); next += 1 }
            }
        }

        var output = cues
        for (i, fixed) in allFixes where i >= 0 && i < output.count {
            let clean = sanitizeChineseSubtitleLine(fixed)
            guard !clean.isEmpty else { continue }
            let parts = output[i].text.components(separatedBy: "\n")
            let text = bilingual && parts.count > 1 ? ([clean] + parts.dropFirst()).joined(separator: "\n") : clean
            output[i] = Cue(startMs: output[i].startMs, endMs: output[i].endMs, text: text)
        }
        return output
    }

    /// 对可疑条目做一次带语境的轻量复核：准确的原样保留，误译的替换为修正译文；失败时保持原译文不变。
    private static func reviewSuspicious(cues: [Cue], sources: [String], bilingual: Bool,
                                         config: SubtitlePolishConfig, glossary: [String], title: String) async -> [Cue] {
        let indices = suspiciousIndices(sources: sources, translations: cues.map(\.text))
        guard !indices.isEmpty else { return cues }
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !config.model.isEmpty,
              let url = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else { return cues }
        let flat: (String) -> String = { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        let zhLine: (String) -> String = { String($0.split(whereSeparator: \.isNewline).first ?? "") }
        var entries: [String] = []
        for (n, i) in indices.enumerated() {
            let ctxBefore = sources[max(0, i - 2)..<i].map(flat).joined(separator: " / ")
            let ctxAfter = sources[min(sources.count, i + 1)..<min(sources.count, i + 3)].map(flat).joined(separator: " / ")
            entries.append("""
            [\(n + 1)] 原文：\(flat(sources[i]))
            当前译文：\(zhLine(cues[i].text))
            前文：\(ctxBefore.isEmpty ? "无" : ctxBefore)
            后文：\(ctxAfter.isEmpty ? "无" : ctxAfter)
            """)
        }
        let glossaryBlock = glossary.isEmpty ? "" : "\n全片统一术语表（务必严格遵守）：\n" + glossary.joined(separator: "\n")
        let system = """
        你是资深影视字幕审校。下面是一段视频字幕中需要复核的条目，每条给出原文、当前中文译文与前后原文语境。
        请结合视频主题、术语表与语境判断译文是否准确，重点检查：自动字幕听写错误导致的误译、简称或专有名词误译、漏译、未翻译。
        准确的条目原样返回当前译文；有误的直接给出修正后的译文。中文不用句号、逗号、顿号，停顿用空格。\(glossaryBlock)
        每条一行，格式为「[编号] 译文」，每个编号恰好输出一次，不要解释。
        """
        let user = "视频主题：\(title)\n\n" + entries.joined(separator: "\n\n")
        var payload: [String: Any] = ["model": config.model]
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if config.provider == .anthropic {
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payload["system"] = system
            payload["max_tokens"] = 3000
            payload["messages"] = [["role": "user", "content": user]]
        } else {
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            payload["temperature"] = 0.1
            payload["messages"] = [["role": "system", "content": system], ["role": "user", "content": user]]
            if config.provider == .deepseek { payload["thinking"] = ["type": "disabled"] }
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let cfg = URLSessionConfiguration.ephemeral
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let content = responseText(data, provider: config.provider) else { return cues }
        let fixes = parseNumberedLines(content)
        var output = cues
        for (n, i) in indices.enumerated() {
            guard let fixed = fixes[n + 1] else { continue }
            let clean = sanitizeChineseSubtitleLine(fixed)
            guard !clean.isEmpty else { continue }
            let parts = cues[i].text.components(separatedBy: "\n")
            let text = bilingual && parts.count > 1 ? ([clean] + parts.dropFirst()).joined(separator: "\n") : clean
            output[i] = Cue(startMs: cues[i].startMs, endMs: cues[i].endMs, text: text)
        }
        return output
    }

    /// 对指定视频的字幕执行结构修整与可选 AI 润色。返回处理结果摘要（nil 表示无字幕可处理）。
    static func process(
        videoURL: URL,
        config: SubtitlePolishConfig = .current,
        mode: SubtitleMode,
        chineseEnglish: Bool = false,
        aiTranslator: (@Sendable (_ batch: [String], _ isChineseSource: Bool, _ bilingual: Bool) async -> (texts: [String], succeeded: Bool))? = nil,
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> String? {
        let path = videoURL.standardizedFileURL.path
        guard activeVideos.withLock({ $0.insert(path).inserted }) else { return L("此视频的字幕正在处理") }
        defer { activeVideos.withLock { _ = $0.remove(path) } }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let videoStem = videoURL.deletingPathExtension().lastPathComponent

        let existingBackup = findBackup(for: videoURL)
        guard let subURL = existingBackup?.original ?? findSubtitle(for: videoURL) else { return nil }
        let bakURL = existingBackup?.backup ?? backupURL(for: subURL)
        // 重复润色始终从原字幕备份开始
        let sourceURL = fm.fileExists(atPath: bakURL.path) ? bakURL : subURL
        guard let rawContent = try? String(contentsOf: sourceURL, encoding: .utf8), !rawContent.isEmpty else { return nil }
        let parsedCues = parse(rawContent)
        guard !parsedCues.isEmpty else { return nil }
        if chineseEnglish && detectLanguage(subtitleURL: subURL, videoURL: videoURL, cues: parsedCues) == "zh" {
            return L("识别到中文原声，已跳过双语字幕。")
        }

        // 备份必须先写成功，绝不在备份失败的情况下覆盖或移除原字幕
        if !fm.fileExists(atPath: bakURL.path) {
            do { try Data(rawContent.utf8).write(to: bakURL, options: .atomic) }
            catch { return nil }
        }

        var outputs = SubtitleOutputs(backup: bakURL)
        let dedupedCues = cleanRollingSubtitles(parsedCues)
        guard !dedupedCues.isEmpty else { return nil }
        // 翻译模式先按语义重断句，彻底消除 YouTube 碎片半句
        let cleanedCues = mode == .translate ? resegmentSentences(dedupedCues) : dedupedCues

        let srcLang = detectLanguage(subtitleURL: subURL, videoURL: videoURL, cues: cleanedCues)
        let isChineseSource = (srcLang == "zh")
        let cleanedSourceURL = srcLang.map { dir.appendingPathComponent("\(videoStem).\($0).srt") }
            ?? dir.appendingPathComponent("\(videoStem).srt")

        let translate = mode == .translate && !isChineseSource
        let canRunAI = mode.isAI && (aiTranslator != nil || config.isConfiguredForAI)
        if !canRunAI {
            do {
                try outputs.write(Data(renderSRT(cleanedCues).utf8), to: cleanedSourceURL, source: subURL)
                if subURL.standardizedFileURL != cleanedSourceURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
                return mode.isAI ? L("AI 字幕服务尚未配置，已保留原文") : L("已自动修整字幕结构")
            } catch {
                return nil
            }
        }

        let effectiveBilingual = translate && (config.bilingual || chineseEnglish)
        let isLocal = config.usesLocalEndpoint
        // 跨行残句合并意译：对未闭合的短英文残句先合句翻译以消除定语从句倒装腔，译后再按意群空格舒适重切
        let mergePlan = (translate && !isChineseSource && aiTranslator == nil)
            ? mergeBrokenClausesForTranslation(cleanedCues)
            : (cues: cleanedCues, splits: Array(repeating: nil as MergedSplitAnchor?, count: cleanedCues.count))
        let workingCues = mergePlan.cues
        // 本机小模型跳过耗时的前置术语表（短视频直接把标题传作上下文即可），消除卡在 5% 的等待
        let glossary: [String] = (translate && !isChineseSource && !isLocal && workingCues.count >= 45 && aiTranslator == nil)
            ? await extractGlossary(title: videoStem, cues: workingCues, config: config)
            : []
        var aiCuesAccepted = 0
        var serviceError: String?
        let sourceTexts = workingCues.map(\.text)
        // 本机模型用 5 条小批次，JSON 严丝合缝、零串行且响应更丝滑；云端大模型保持 12 条高吞吐
        let effectiveBatchSize = (isLocal && aiTranslator == nil) ? 5 : batchSize
        // 云端并发池：6 路高并发（长视频/电影提速 2 倍）；本机模型和测试注入保持串行
        let concurrency = (aiTranslator != nil || isLocal) ? 1 : 6
        let srcIsEnglish = srcLang == "en"
        let ranges = buildSceneBatches(cues: workingCues, targetSize: effectiveBatchSize)
        var batchTexts = [[String]?](repeating: nil, count: ranges.count)
        await withTaskGroup(of: (Int, [String], Int, String?).self) { group in
            var next = 0
            var completed = 0
            var stopped = false
            func enqueue(_ i: Int) {
                let range = ranges[i]
                let texts = Array(sourceTexts[range])
                let prev = Array(sourceTexts[max(0, range.lowerBound - 3)..<range.lowerBound])
                let nextCtx = Array(sourceTexts[range.upperBound..<min(sourceTexts.count, range.upperBound + 3)])
                group.addTask {
                    let r = await translateBatch(texts: texts, prev: prev, next: nextCtx, config: config, translate: translate,
                                                 bilingual: effectiveBilingual, chineseEnglish: chineseEnglish,
                                                 srcIsEnglish: srcIsEnglish, isChineseSource: isChineseSource,
                                                 glossary: glossary, title: videoStem, aiTranslator: aiTranslator)
                    return (i, r.texts, r.accepted, r.error)
                }
            }
            while next < min(concurrency, ranges.count) { enqueue(next); next += 1 }
            let willSelectivePolish = translate && aiTranslator == nil
            while let (i, texts, accepted, error) = await group.next() {
                batchTexts[i] = texts
                aiCuesAccepted += accepted
                completed += ranges[i].count
                if let error {
                    if serviceError == nil { serviceError = error }
                    stopped = true
                } else if completed < workingCues.count || willSelectivePolish {
                    let mapped = willSelectivePolish ? max(1, Int(Double(completed) * 0.88)) : completed
                    progress?(min(workingCues.count - 1, mapped), workingCues.count)
                }
                if !stopped && next < ranges.count { enqueue(next); next += 1 }
            }
        }
        var updated: [Cue] = []
        for (i, range) in ranges.enumerated() {
            let texts = batchTexts[i] ?? []
            for (k, index) in range.enumerated() {
                let cue = workingCues[index]
                updated.append(Cue(startMs: cue.startMs, endMs: cue.endMs, text: k < texts.count ? texts[k] : cue.text))
            }
        }

        // 精准问题句精修（Selective Polish）：零耗时本地体检挑出漏翻/超长/明显翻译腔的少数问题句，只精修这 5%～10%，兼顾极速与顶配质量
        if translate && aiTranslator == nil && serviceError == nil && aiCuesAccepted > 0 {
            let problematic = findProblematicTranslationIndices(
                sources: sourceTexts,
                translations: updated.map(\.text),
                bilingual: effectiveBilingual,
                limit: isLocal ? 10 : 30
            )
            if !problematic.isEmpty {
                for idx in problematic {
                    let prev = Array(sourceTexts[max(0, idx - 2)..<idx])
                    let nextCtx = Array(sourceTexts[min(sourceTexts.count, idx + 1)..<min(sourceTexts.count, idx + 3)])
                    let retry = await callAI(batch: [sourceTexts[idx]], config: config, translate: true,
                                             bilingual: effectiveBilingual, glossary: glossary, title: videoStem,
                                             prevContext: prev, nextContext: nextCtx)
                    if retry.error == nil, retry.accepted == 1, let fixed = retry.texts.first {
                        updated[idx].text = fixed
                    }
                }
            }
        }

        // 译后按意群空格舒适重切：将合并意译后过长（> 24 汉字）的中文行顺滑还原到原时间锚点，保证单行观影舒适度
        if translate && aiTranslator == nil && aiCuesAccepted > 0 {
            updated = splitMergedTranslationsIfNeeded(updated, splits: mergePlan.splits, bilingual: effectiveBilingual)
        }

        let outputTargetURL: URL
        if !translate {
            outputTargetURL = cleanedSourceURL
        } else if effectiveBilingual {
            // 双语字幕只输出带影视字号样式的 .ass，避免文件夹同时出现 .srt 和 .ass 让人不知选哪个
            outputTargetURL = dir.appendingPathComponent("\(videoStem).zh-\(chineseEnglish ? "en" : srcLang ?? "orig").ass")
        } else {
            outputTargetURL = dir.appendingPathComponent("\(videoStem).zh.srt")
        }

        do {
            if !translate {
                try outputs.write(Data(renderSRT(updated).utf8), to: outputTargetURL, source: subURL)
                if subURL.standardizedFileURL != outputTargetURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
            } else if aiCuesAccepted > 0 {
                // 选翻译时文件夹内只保留这一份最终字幕（避免和原英文字幕并存导致播放器默认挂错轨）；原字幕仍在隐藏备份中可随时恢复
                if effectiveBilingual {
                    try outputs.write(Data(renderASS(updated, bilingual: true).utf8), to: outputTargetURL, source: subURL)
                    let legacySRT = outputTargetURL.deletingPathExtension().appendingPathExtension("srt")
                    try? fm.removeItem(at: legacySRT)
                } else {
                    try outputs.write(Data(renderSRT(updated).utf8), to: outputTargetURL, source: subURL)
                }
                if subURL.standardizedFileURL != outputTargetURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
                if cleanedSourceURL.standardizedFileURL != outputTargetURL.standardizedFileURL {
                    try? fm.removeItem(at: cleanedSourceURL)
                }
                // 把译文封装为视频默认字幕轨，替换旧的内嵌原文轨：QuickTime 等不读外挂字幕的播放器双击也能直接看到译文
                if aiTranslator == nil {
                    let target = outputTargetURL
                    await Task.detached(priority: .utility) { embedSubtitle(subtitleURL: target, into: videoURL) }.value
                }
            } else {
                // AI 未返回有效译文时兜底保留清理后的原语种字幕
                try outputs.write(Data(renderSRT(cleanedCues).utf8), to: cleanedSourceURL, source: subURL)
                if subURL.standardizedFileURL != cleanedSourceURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
            }

            if aiCuesAccepted == workingCues.count {
                if chineseEnglish { return L("已生成中英双语字幕") }
                return translate ? L("已生成中文字幕") : L("AI 字幕校对完成")
            }
            let summary = aiCuesAccepted > 0
                ? L("部分字幕已完成 AI 处理，其余保留原文")
                : L("未生成 AI 字幕，已保留原文")
            return serviceError.map { summary + " · " + $0 } ?? summary
        } catch {
            return nil
        }
    }
}

private extension Character {
    var isCJK: Bool {
        unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }
}

/// 本机 Ollama 翻译模型管理：探测服务状态、读取已装模型列表、通过原生 `/api/pull` 流式下载模型并汇报进度。
@MainActor
final class OllamaModelManager: ObservableObject {
    static let shared = OllamaModelManager()

    struct PresetModel: Identifiable, Sendable {
        let id: String
        let title: String
        let sizeText: String
        let subtitle: String
        let recommended: Bool

        static let presets: [PresetModel] = [
            PresetModel(
                id: "qwen2.5:3b",
                title: "qwen2.5:3b",
                sizeText: "1.9 GB",
                subtitle: "体积小、速度快，8 GB 内存就能流畅用",
                recommended: false
            ),
            PresetModel(
                id: "translategemma:4b",
                title: "translategemma:4b",
                sizeText: "3.3 GB",
                subtitle: "专做翻译的轻量模型，速度快、准确度高",
                recommended: false
            ),
            PresetModel(
                id: "qwen3:8b",
                title: "qwen3:8b",
                sizeText: "5.2 GB",
                subtitle: "16 GB 内存首选，中文自然顺口，质量接近 DeepSeek",
                recommended: true
            ),
            PresetModel(
                id: "translategemma:12b",
                title: "translategemma:12b",
                sizeText: "8.1 GB",
                subtitle: "翻译质量更高，适合电影和长视频（需 24 GB 以上内存）",
                recommended: false
            ),
        ]
    }

    @Published var checking = false
    @Published var reachable: Bool? = nil
    @Published var installedModels: [String] = []
    @Published var installedSizes: [String: Int64] = [:]
    @Published var activePullModel: String? = nil
    @Published var deletingModel: String? = nil
    @Published var pullProgress: Double = 0
    @Published var status: (ok: Bool, message: String)? = nil

    private var pullTask: Task<Void, Never>?

    private nonisolated static let baseAPI = "http://127.0.0.1:11434"

    var totalInstalledBytes: Int64 {
        installedSizes.values.reduce(0, +)
    }

    func formattedSize(for modelID: String) -> String? {
        let bytes = installedSizes[modelID] ?? installedSizes["\(modelID):latest"]
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func isInstalled(_ modelID: String) -> Bool {
        installedModels.contains { $0 == modelID || $0 == "\(modelID):latest" }
    }

    var extraInstalledModels: [String] {
        let presetIDs = Set(PresetModel.presets.map(\.id))
        return installedModels.filter { name in
            !presetIDs.contains(name) && !presetIDs.contains(name.replacingOccurrences(of: ":latest", with: ""))
        }
    }

    func refresh() {
        guard !checking else { return }
        checking = true
        Task {
            let result = await Self.fetchInstalledModels()
            self.checking = false
            self.reachable = result.reachable
            self.installedModels = result.models
            self.installedSizes = result.sizes
            if result.reachable && !result.models.isEmpty {
                var cfg = SubtitlePolishConfig.current
                cfg.fetchedModels[SubtitlePolishConfig.Provider.ollama.rawValue] = result.models
                SubtitlePolishConfig.current = cfg
            }
        }
    }

    func pull(_ rawName: String, onCompleted: @escaping @MainActor (String) -> Void) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, activePullModel == nil else { return }
        activePullModel = name
        pullProgress = 0
        status = nil
        pullTask?.cancel()
        pullTask = Task {
            let outcome = await Self.streamPull(model: name) { [weak self] progress in
                Task { @MainActor in
                    self?.pullProgress = progress
                }
            }
            self.activePullModel = nil
            self.pullTask = nil
            if Task.isCancelled {
                self.status = (false, L("已取消模型下载"))
                return
            }
            if outcome.ok {
                let refreshed = await Self.fetchInstalledModels()
                self.reachable = refreshed.reachable
                self.installedModels = refreshed.models
                self.installedSizes = refreshed.sizes
                self.pullProgress = 1
                self.status = (true, String(format: L("模型 %@ 已下载并切换使用"), name))
                onCompleted(name)
            } else {
                self.status = (false, outcome.message)
            }
        }
    }

    func cancelPull() {
        pullTask?.cancel()
        pullTask = nil
        activePullModel = nil
        pullProgress = 0
        status = (false, L("已取消模型下载"))
    }

    func delete(_ rawName: String, onDeleted: @escaping @MainActor ([String]) -> Void) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, activePullModel == nil, deletingModel == nil else { return }
        deletingModel = name
        status = nil
        Task {
            let ok = await Self.deleteModel(name: name)
            let refreshed = await Self.fetchInstalledModels()
            self.deletingModel = nil
            self.reachable = refreshed.reachable
            self.installedModels = refreshed.models
            self.installedSizes = refreshed.sizes
            if ok {
                var cfg = SubtitlePolishConfig.current
                cfg.fetchedModels[SubtitlePolishConfig.Provider.ollama.rawValue] = refreshed.models
                SubtitlePolishConfig.current = cfg
                self.status = (true, String(format: L("已删除本机模型 %@"), name))
                onDeleted(refreshed.models)
            } else {
                self.status = (false, String(format: L("删除模型 %@ 失败，请确认 Ollama 正在运行"), name))
            }
        }
    }

    private nonisolated static func deleteModel(name: String) async -> Bool {
        guard let url = URL(string: "\(baseAPI)/api/delete") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name])
        let session = localSession(timeout: 15)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private nonisolated static func localSession(timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }

    private nonisolated static func fetchInstalledModels() async -> (reachable: Bool, models: [String], sizes: [String: Int64]) {
        guard let url = URL(string: "\(baseAPI)/api/tags") else { return (false, [], [:]) }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "GET"
        let session = localSession(timeout: 4)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["models"] as? [[String: Any]] else {
                return (false, [], [:])
            }
            var names: [String] = []
            var sizes: [String: Int64] = [:]
            for item in arr {
                guard let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                names.append(name)
                if let size = item["size"] as? NSNumber {
                    sizes[name] = size.int64Value
                }
            }
            return (true, names, sizes)
        } catch {
            return (false, [], [:])
        }
    }

    private nonisolated static func streamPull(model: String, onProgress: @escaping @Sendable (Double) -> Void) async -> (ok: Bool, message: String) {
        guard let url = URL(string: "\(baseAPI)/api/pull") else {
            return (false, L("无法连接本机 Ollama 服务"))
        }
        var req = URLRequest(url: url, timeoutInterval: 3600)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": model, "stream": true])
        let session = localSession(timeout: 3600)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                return (false, L("本机 Ollama 拒绝拉取请求，请确认模型名称正确"))
            }
            var finished = false
            for try await line in bytes.lines {
                if Task.isCancelled { return (false, L("已取消模型下载")) }
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let err = obj["error"] as? String, !err.isEmpty {
                    return (false, String(format: L("模型下载失败：%@"), err))
                }
                if let total = obj["total"] as? Double, total > 0,
                   let completed = obj["completed"] as? Double {
                    onProgress(min(0.99, max(0, completed / total)))
                }
                if (obj["status"] as? String) == "success" {
                    finished = true
                    onProgress(1.0)
                }
            }
            return finished ? (true, "OK") : (false, L("模型下载未完成，请检查网络后重试"))
        } catch is CancellationError {
            return (false, L("已取消模型下载"))
        } catch {
            return (false, L("连接本机 Ollama 失败，请先确认 Ollama 正在运行"))
        }
    }
}
