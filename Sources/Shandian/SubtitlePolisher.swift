import AVFoundation
import Foundation
import CryptoKit
import CoreText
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
    /// 服务清单对齐 SuiTone / 电影下载。模型名各家常改，这里只给最新默认值，点「测试连接」会读模型列表，并对所选模型发起小请求。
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

        static let localGeneralModel = "qwen3:8b"
        static let localFastModel = "hf.co/tencent/Hy-MT3-1.8B-GGUF:Q4_K_M"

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
            case .deepseek: ["deepseek-flash", "deepseek-v4-pro", "deepseek-chat", "deepseek-reasoner"]
            case .kimi: ["kimi-latest"]
            case .qwen: ["qwen-plus", "qwen-turbo", "qwen-max"]
            case .doubao: ["doubao-seed-1-6-flash-250615", "doubao-seed-1-6-250615"]
            case .zhipu: ["glm-4.5-flash", "glm-4.5"]
            case .openai: ["gpt-5.5-mini", "gpt-5.5"]
            case .gemini: ["gemini-3-flash", "gemini-3-pro"]
            case .anthropic: ["claude-haiku-5-5", "claude-sonnet-5-5"]
            case .ollama: [Self.localGeneralModel, Self.localFastModel]
            case .custom: []
            }
        }

        var defaultModel: String { presetModels.first ?? "" }
        var needsAPIKey: Bool { self != .ollama }
        var needsBaseURLInput: Bool { self == .custom }
    }

    var genre: SubtitleGenre?
    var detailedSubtitles: Bool?
    var detailed: Bool { detailedSubtitles ?? true }
    var autoCleanStructure = true
    var aiEnabled = false
    var provider: Provider = .deepseek
    var baseURL = Provider.deepseek.defaultBaseURL
    var apiKey = ""
    var apiKeys: [String: String] = [:]
    var secureKeyRefs: [String: String]? = nil
    var customKeyEndpoint: String?
    // Runtime flags, opaque grants and the request's secret never participate in Codable.
    var legacyProviders = Set<String>()
    var sessionTokens: [String: UUID] = [:]
    var sessionEndpoint: String?
    var skippedOnline = false
    private var requestKey: String?
    private var requestScope: String?
    // Keep the 253 schema readable. Never include process-only properties above.
    private enum CodingKeys: CodingKey {
        case genre, detailedSubtitles, autoCleanStructure, aiEnabled, provider, baseURL, apiKey, apiKeys, secureKeyRefs, customKeyEndpoint
        case fetchedModels, selectedModels, model, bilingual, verifiesPublicSubtitleTerms, allowsDeepSeekSubtitleReview
    }
    var fetchedModels: [String: [String]] = [:]
    var selectedModels: [String: String] = [:]
    var model = Provider.deepseek.defaultModel
    var bilingual = true
    var verifiesPublicSubtitleTerms: Bool?
    var allowsDeepSeekSubtitleReview: Bool?

    var effectiveBaseURL: String {
        provider.needsBaseURLInput ? baseURL : provider.defaultBaseURL
    }

    var effectiveAPIKey: String {
        if let requestKey, requestScope == consentScope { return requestKey }
        if let saved = apiKeys[provider.rawValue], !saved.isEmpty { return saved }
        return ""
    }

    var serviceEndpoint: String? {
        let raw = effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains(where: \.isWhitespace), !raw.contains("\\"),
              var parts = URLComponents(string: raw), let host = parts.host?.lowercased(), !host.isEmpty,
              let scheme = parts.scheme?.lowercased(), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              scheme == "https" || (scheme == "http" && usesLocalEndpoint),
              (1...65535).contains(parts.port ?? 443) else { return nil }
        parts.scheme = scheme
        parts.host = host
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let resolved = parts.url, resolved.host?.lowercased() == URL(string: raw)?.host?.lowercased() else { return nil }
        return resolved.absoluteString
    }

    var serviceName: String {
        guard provider == .custom else { return L(provider.displayName) }
        guard let endpoint = serviceEndpoint, let url = URL(string: endpoint), let host = url.host else {
            return L("自定义服务（请核对地址）")
        }
        return host + (url.port.map { ":" + String($0) } ?? "")
    }

    var consentScope: String { provider.rawValue + "|" + (serviceEndpoint ?? "") }
    var sessionToken: UUID? { serviceEndpoint == sessionEndpoint ? sessionTokens[provider.rawValue] : nil }
    var hasStoredKey: Bool {
        secureKeyRefs?[provider.rawValue]?.isEmpty == false || legacyProviders.contains(provider.rawValue)
    }
    var canUseSavedKey: Bool {
        hasStoredKey && (provider != .custom || (customKeyEndpoint != nil && customKeyEndpoint == serviceEndpoint))
    }
    var isLegacyKey: Bool { canUseSavedKey && secureKeyRefs?[provider.rawValue] == nil }
    var canRequestKey: Bool {
        aiEnabled && provider.needsAPIKey && serviceEndpoint != nil && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var isKeylessLocal: Bool { provider == .custom && usesLocalEndpoint && !hasStoredKey && sessionToken == nil }
    func hasKey(for target: Provider) -> Bool {
        let id = target.rawValue
        if target == .custom { return provider == .custom && (canUseSavedKey || sessionToken != nil || isKeylessLocal) }
        return target.needsAPIKey && (sessionTokens[id] != nil || secureKeyRefs?[id]?.isEmpty == false
            || legacyProviders.contains(id))
    }

    var credentialExplanation: String {
        if usesLocalEndpoint {
            return String(format: L("你选择了本机接口 %@。需要验证时请填写服务的 API 密钥，不是 Mac 密码。"), serviceName)
        }
        return String(format: L("你选了 %@ 在线翻译。请填 %@ 的 API 密钥，不是 Mac 密码。字幕和密钥只发给你选的服务，不经过闪电服务器。跳过后，视频照常下载，有原字幕也会保留。"), serviceName, serviceName) + " " + L("翻译时可能附带视频标题帮助识别专名，不发送视频文件。")
    }

    var storageExplanation: String {
        if hasStoredKey && !canUseSavedKey {
            return L("旧密钥未匹配此地址，不会发送。请核对接口并另填密钥。")
        }
        if isLegacyKey {
            return L("旧版在本机设置中保存过密钥。本次使用不会搬移；勾选「记住在这台 Mac」并验证成功后才会转入钥匙串。")
        }
        if canUseSavedKey {
            return L("可选择使用已存密钥，macOS 可能请求授权。输入新密钥只在本次有效，勾选记住才会替换旧密钥。")
        }
        return L("默认仅本次打开有效，退出后失效。勾选记住后才存入本机钥匙串，macOS 可能请求授权。")
    }

    /// Resolve once per selected service request; never open Keychain on a background task.
    func forServiceRequest(using store: SubtitleCredentialStore? = .live) -> Self? {
        guard serviceEndpoint != nil else { return nil }
        var run = self
        run.apiKey = ""
        run.apiKeys = [:]
        run.requestKey = nil
        run.requestScope = nil
        run.secureKeyRefs = nil
        run.legacyProviders = []
        run.sessionTokens = [:]
        run.sessionEndpoint = nil
        run.verifiesPublicSubtitleTerms = false
        run.allowsDeepSeekSubtitleReview = false
        guard provider.needsAPIKey else { return run }
        if isKeylessLocal && effectiveAPIKey.isEmpty { return run }
        let secret = effectiveAPIKey.isEmpty ? store?.sessionKey(self) : effectiveAPIKey
        guard let secret, !secret.isEmpty else { return nil }
        run.requestKey = secret
        run.requestScope = consentScope
        return run
    }

    static var permissionHint: String {
        L("未进行在线翻译，原字幕不变。请在「视频字幕」中使用密钥后重试。")
    }

    var storageWarning: Bool { SubtitleCredentialStore.live?.hasWarning(for: self) == true }
    @MainActor func notifyCredentialChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// 严格只返回当前服务商自己的模型列表，绝不混入其他服务商的旧模型。
    var availableModels: [String] {
        let fetched = fetchedModels[provider.rawValue] ?? []
        return fetched.isEmpty ? provider.presetModels : fetched
    }

    var isConfiguredForAI: Bool {
        guard aiEnabled, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              serviceEndpoint != nil else { return false }
        return !provider.needsAPIKey || isKeylessLocal || sessionToken != nil || !effectiveAPIKey.isEmpty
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
            : String(format: L("字幕和密钥只发给 %@，不经过闪电服务器，服务商可能按用量计费。"), serviceName)
    }

    var usageLabel: String {
        usesLocalEndpoint ? L("本机模型") : L("API 可能计费")
    }

    var menuServiceLabel: String {
        usesLocalEndpoint ? L("本机模型") : serviceName
    }

    var newTaskServiceLabel: String {
        let selectedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let service = usesLocalEndpoint ? L("本机模型") : serviceName
        return selectedModel.isEmpty ? service : service + " · " + selectedModel
    }

    func matchesMenuService(_ other: Self) -> Bool {
        aiEnabled == other.aiEnabled && provider == other.provider && model == other.model
            && effectiveBaseURL == other.effectiveBaseURL && isConfiguredForAI == other.isConfiguredForAI
            && sessionToken == other.sessionToken
    }

    static let didChangeNotification = Notification.Name("SubtitlePolishConfigDidChange")

    @discardableResult static func persist(_ value: Self) -> Bool {
        guard SubtitleCredentialStore.live?.save(value) == true else { return false }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return true
    }
    static var current: SubtitlePolishConfig {
        get {
            if let live = SubtitleCredentialStore.live { return live.load() }
            // Non-app tools may opt into a keyless loopback model for this process only.
            // Never open the installed app's preferences or Keychain from a CLI/test host.
            let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            guard let data = args[SubtitleCredentialStore.key] as? Data,
                  let value = try? JSONDecoder().decode(Self.self, from: data),
                  value.provider == .ollama, value.usesLocalEndpoint, value.apiKeys.isEmpty, value.apiKey.isEmpty,
                  value.secureKeyRefs?.isEmpty != false, value.verifiesPublicSubtitleTerms != true,
                  value.allowsDeepSeekSubtitleReview != true else { return .init() }
            return value
        }
        set { persist(newValue) }
    }
}

/// Authentication headers and subtitle request bodies must never cross origins or downgrade.
final class SubtitleOriginGuard: NSObject, URLSessionTaskDelegate {
    static func permits(_ original: URL, _ destination: URL) -> Bool {
        guard let scheme = original.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = original.host?.lowercased(), !host.isEmpty,
              scheme == destination.scheme?.lowercased(), host == destination.host?.lowercased(),
              destination.user == nil, destination.password == nil else { return false }
        let standardPort = scheme == "https" ? 443 : 80
        return (original.port ?? standardPort) == (destination.port ?? standardPort)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let target = request.url, Self.permits(original, target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    static func makeSession(_ configuration: URLSessionConfiguration) -> URLSession {
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: SubtitleOriginGuard(), delegateQueue: nil)
    }
}

enum SubtitlePolisher {
    struct Cue: Equatable, Sendable {
        var startMs: Int
        var endMs: Int
        var text: String
        var secondaryText: String? = nil
        var alignment: Int? = nil
    }

    private static let subtitleExts: Set<String> = ["vtt", "srt", "ass"]
    private static let batchSize = 12
    private static let activeVideos = OSAllocatedUnfairLock(initialState: Set<String>())
    private static let cloudTranslationSession = SubtitleOriginGuard.makeSession(.ephemeral)
    private static let subtitleReviewSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 8
        return SubtitleOriginGuard.makeSession(configuration)
    }()
    private static let localTranslationSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return SubtitleOriginGuard.makeSession(config)
    }()

    // MARK: - 字幕文件定位、语言识别与隐藏备份

    /// 判断文件名尾部（去掉 `<videoStem>.` 之后）是否为生成的双语轨道（如 `zh-en.srt`、`zh-ja.srt`、`zh-orig.srt`）。
    private static func isBilingualTail(_ tail: String) -> Bool {
        let lower = tail.lowercased()
        guard lower.hasPrefix("zh-") else { return false }
        let tag = lower.split(separator: ".").first.map(String.init) ?? lower
        let zhOnly: Set<String> = ["zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "zh-sg", "zh-mo"]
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
        let parts = rest.split(separator: ".")
        let firstSegment = (parts.first == "embedded" ? parts.dropFirst().first : parts.first).map(String.init) ?? rest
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
    static func findSubtitle(for videoURL: URL, preferForeign: Bool = false) -> URL? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        guard !sharesSubtitleName(videoURL, entries: entries) else { return nil }
        let outputs = preferForeign ? nil : findBackup(for: videoURL).map { SubtitleOutputs(backup: $0.backup) }
        var candidates: [(rank: Int, url: URL)] = []
        for url in entries {
            let rawName = url.lastPathComponent
            guard !rawName.hasPrefix(".") else { continue }
            let ext = url.pathExtension.lowercased()
            guard subtitleExts.contains(ext) else { continue }
            let name = rawName.lowercased()
            let matchesStem = url.deletingPathExtension().lastPathComponent.lowercased() == stem
            guard (matchesStem || name.hasPrefix(prefix)), matchesSidecar(url, video: videoURL), isRegularSubtitle(url) else { continue }
            let tail = matchesStem ? ext : String(name.dropFirst(prefix.count))
            let rank: Int
            if outputs?.owns(url) == true && (isBilingualTail(tail) || tail.hasPrefix("zh.")) {
                rank = -1
            } else if isBilingualTail(tail) {
                rank = 3
            } else if tail.hasPrefix("zh.") || tail.hasPrefix("zh-hans.") || tail.hasPrefix("zh-cn.") || tail.hasPrefix("zh-hant.") || tail.hasPrefix("zh-tw.") || tail.hasPrefix("ai-zh.") {
                rank = preferForeign ? 4 : 0
            } else if tail.hasPrefix("en.") || tail.hasPrefix("en-") {
                rank = 1
            } else {
                rank = 2
            }
            candidates.append((rank, url))
        }
        return candidates.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.url.lastPathComponent < $1.url.lastPathComponent }.first?.url
    }

    /// 只挑同目录、同视频名的双语 ASS，不把原始单语轨误当成译文。
    static func editingSRTSource(for videoURL: URL) -> URL? {
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased() + "."
        let entries = (try? FileManager.default.contentsOfDirectory(at: videoURL.deletingLastPathComponent(),
                                                                    includingPropertiesForKeys: nil)) ?? []
        guard !sharesSubtitleName(videoURL, entries: entries) else { return nil }
        let candidates = entries.filter { url in
            let name = url.lastPathComponent.lowercased()
            return name.hasPrefix(stem) && matchesSidecar(url, video: videoURL) && url.pathExtension.lowercased() == "ass"
                && isBilingualTail(String(name.dropFirst(stem.count))) && isRegularSubtitle(url)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let chosen = findSubtitle(for: videoURL), candidates.contains(chosen) { return chosen }
        return candidates.first(where: { $0.lastPathComponent.lowercased() == stem + "zh-en.ass" }) ?? candidates.first
    }

    /// 播放打开时的首选双语字幕：仅在同目录同时存在其他竞争外挂字幕时返回，
    /// 让 IINA 等按文件名排序的播放器在存在 `.it.srt` / `.en.srt` 等原轨时也能默认选中双语 `.zh-*.ass`。
    static func preferredPlaybackSubtitle(for videoURL: URL) -> URL? {
        guard let bilingual = editingSRTSource(for: videoURL) else { return nil }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = stem + "."
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
              !sharesSubtitleName(videoURL, entries: entries) else { return nil }
        let hasCompetingSidecar = entries.contains { url in
            let raw = url.lastPathComponent
            guard !raw.hasPrefix("."), subtitleExts.contains(url.pathExtension.lowercased()) else { return false }
            let lower = raw.lowercased()
            let matchesStem = url.deletingPathExtension().lastPathComponent.lowercased() == stem
            guard (matchesStem || lower.hasPrefix(prefix)), matchesSidecar(url, video: videoURL),
                  isRegularSubtitle(url) else { return false }
            return url.standardizedFileURL != bilingual.standardizedFileURL
        }
        return hasCompetingSidecar ? bilingual : nil
    }

    static func editingSRT(from ass: String) -> String? {
        let cues = parseASSPlainText(ass, preserveTimestamps: true).map { cue in
            var copy = cue
            copy.text = cue.text.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            return copy
        }
        guard !cues.isEmpty else { return nil }
        return renderSRT(cues)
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
            guard name.hasPrefix(prefix), matchesSidecar(url, video: videoURL), isRegularSubtitle(url) else { return false }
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
        guard !sharesSubtitleName(videoURL, entries: entries) else { return nil }
        let outputs = findBackup(for: videoURL).map { SubtitleOutputs(backup: $0.backup) }
        var candidates: [(rank: Int, url: URL)] = []
        for url in entries {
            let rawName = url.lastPathComponent
            guard !rawName.hasPrefix(".") else { continue }
            let ext = url.pathExtension.lowercased()
            guard subtitleExts.contains(ext) else { continue }
            let name = rawName.lowercased()
            guard name.hasPrefix(prefix), matchesSidecar(url, video: videoURL), isRegularSubtitle(url) else { continue }
            let tail = String(name.dropFirst(prefix.count))
            let isZh = tail.hasPrefix("zh.") || tail.hasPrefix("zh-hans.") || tail.hasPrefix("zh-cn.") || tail.hasPrefix("zh-hant.") || tail.hasPrefix("zh-tw.") || tail.hasPrefix("ai-zh.")
            let rank: Int
            if ext == "ass" && isBilingualTail(tail) { rank = outputs?.owns(url) == true ? -1 : 0 }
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
            ["-y", "-nostdin", "-v", "info", "-stats", "-abort_on", "empty_output", "-i", videoURL.path, "-vf", vf, "-sn",
             "-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p",
             "-c:a", "copy", "-movflags", "+faststart", tempOut.path],
            ["-y", "-nostdin", "-v", "info", "-stats", "-abort_on", "empty_output", "-i", videoURL.path, "-vf", vf, "-sn",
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
                   size > 0 {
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

    static var nameConflictMessage: String { L("同一文件夹中有同名视频，请先给其中一个改名，再处理字幕。") }

    /// 两个不同格式的视频共用同一个字幕文件名，无法安全判断原文归属。
    static func sharesSubtitleName(_ video: URL, entries: [URL]? = nil) -> Bool {
        let names = entries ?? (try? FileManager.default.contentsOfDirectory(
            at: video.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        return names.contains { other in
            FileSelection.videoExt.contains(other.pathExtension.lowercased())
                && other.lastPathComponent != video.lastPathComponent
                && other.deletingPathExtension().lastPathComponent.lowercased() == stem
        }
    }

    /// 同名只允许字幕后缀；例如「旅途.第二集.en.srt」不是「旅途.mp4」的字幕。
    static func matchesSidecar(_ url: URL, video: URL) -> Bool {
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        guard subtitleExts.contains(url.pathExtension.lowercased()), !stem.isEmpty else { return false }
        if name == stem { return true }
        guard name.hasPrefix(stem + ".") else { return false }
        var tags = name.dropFirst(stem.count + 1).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if let last = tags.last, last == "processed" || last.hasPrefix("processed-") { tags.removeLast() }
        if tags.first == "embedded" {
            tags.removeFirst()
            if let first = tags.first, first.count == 8, first.allSatisfy(\.isHexDigit) { tags.removeFirst() }
            if tags.isEmpty { return true }
        }
        if let last = tags.last, ["sdh", "forced", "cc"].contains(last) { tags.removeLast() }
        guard tags.count == 1, let language = tags.first else { return false }
        return language == "orig" || normalizeLanguageTag(language) != nil || isBilingualTail(language)
    }

    private static func archivableForeignSource(_ source: URL, video: URL) -> Bool {
        guard matchesSidecar(source, video: video),
              ["srt", "vtt"].contains(source.pathExtension.lowercased()) else { return false }
        let videoStem = video.deletingPathExtension().lastPathComponent
        let subStem = source.deletingPathExtension().lastPathComponent
        let prefix = videoStem.lowercased() + "."
        guard subStem.lowercased().hasPrefix(prefix) else { return false }
        let rest = String(subStem.dropFirst(videoStem.count + 1)).lowercased()
        let parts = rest.split(separator: ".")
        let firstSegment = (parts.first == "embedded" ? parts.dropFirst().first : parts.first).map(String.init) ?? rest
        if firstSegment == "orig" { return true }
        guard let tag = extractLanguageTag(subtitleURL: source, videoURL: video) else { return false }
        return tag != "zh"
    }

    /// 仅在本任务确认新建外文单语原字幕时发放凭据。文件名和内容相同也不能代替创建凭据。
    struct GeneratedEnglish: Sendable {
        let source: URL
        private let inode: UInt64
        private let device: UInt64
        private let digest: Data

        init?(video: URL, created source: URL) {
            guard source.deletingLastPathComponent().standardizedFileURL == video.deletingLastPathComponent().standardizedFileURL,
                  archivableForeignSource(source, video: video), let id = Self.identity(source),
                  let bytes = try? Data(contentsOf: source) else { return nil }
            self.source = source
            (inode, device) = id
            digest = Data(SHA256.hash(data: bytes))
        }

        private static func identity(_ url: URL) -> (UInt64, UInt64)? {
            guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  (info[.referenceCount] as? NSNumber)?.intValue == 1,
                  let inode = info[.systemFileNumber] as? NSNumber,
                  let device = info[.systemNumber] as? NSNumber else { return nil }
            return (inode.uint64Value, device.uint64Value)
        }

        private func unchanged(_ url: URL) -> Bool {
            guard let id = Self.identity(url), id == (inode, device), let data = try? Data(contentsOf: url) else { return false }
            return Data(SHA256.hash(data: data)) == digest
        }

        /// 隐藏备份是原文唯一归档。只收起本次生成的、未编辑的副本；不枚举清理其他字幕。
        fileprivate func archive(video: URL, input: URL, backup: URL, output: URL) {
            let fm = FileManager.default
            let base = video.deletingPathExtension()
            let sourceLang = extractLanguageTag(subtitleURL: source, videoURL: video) ?? "orig"
            let expectedBilingual = base.appendingPathExtension("zh-\(sourceLang).ass").standardizedFileURL
            let expectedChineseEnglish = base.appendingPathExtension("zh-en.ass").standardizedFileURL
            let matchesExpectedOutput = output.standardizedFileURL == expectedBilingual
                || output.standardizedFileURL == expectedChineseEnglish
            guard !Task.isCancelled, !sharesSubtitleName(video), input.standardizedFileURL == source.standardizedFileURL,
                  backup.standardizedFileURL == backupURL(for: source).standardizedFileURL,
                  matchesExpectedOutput,
                  isRegularSubtitle(backup), SubtitleOutputs(backup: backup).owns(output),
                  unchanged(source), fm.contentsEqual(atPath: source.path, andPath: backup.path) else { return }
            // 将核对与收起之间可能被替换的文件移到唯一临时名，再核对一次，决不删除替换件。
            let staged = source.deletingLastPathComponent().appendingPathComponent(".shandian-\(UUID()).original")
            do {
                try fm.moveItem(at: source, to: staged)
                guard unchanged(staged), isRegularSubtitle(backup), !Task.isCancelled,
                      fm.contentsEqual(atPath: staged.path, andPath: backup.path) else {
                    try? fm.moveItem(at: staged, to: source)
                    return
                }
                try fm.removeItem(at: staged)
            } catch {
                try? fm.moveItem(at: staged, to: source)
            }
        }
    }

    static func originalSourceName(for video: URL) -> String? {
        guard let pair = findBackup(for: video), archivableForeignSource(pair.original, video: video) else { return nil }
        return pair.original.lastPathComponent
    }

    static func exportOriginalSource(for video: URL, to destination: URL) throws {
        guard let pair = findBackup(for: video), archivableForeignSource(pair.original, video: video),
              destination.pathExtension.lowercased() == pair.original.pathExtension.lowercased() else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try Data(contentsOf: pair.backup).write(to: destination, options: .withoutOverwriting)
    }

    static func originalEnglishName(for video: URL) -> String? {
        originalSourceName(for: video)
    }

    static func exportEnglishOriginal(for video: URL, to destination: URL) throws {
        try exportOriginalSource(for: video, to: destination)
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
        guard !sharesSubtitleName(videoURL, entries: entries) else { return nil }
        var legacyMatch: (original: URL, backup: URL)?
        for bak in entries.filter({ $0.lastPathComponent.lowercased().hasSuffix(".original.bak") }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = bak.lastPathComponent
            let lower = name.lowercased()
            guard isRegularSubtitle(bak) else { continue }
            if lower.hasPrefix(hiddenPrefix) {
                let origName = String(name.dropFirst(1).dropLast(".original.bak".count))
                guard matchesSidecar(dir.appendingPathComponent(origName), video: videoURL) else { continue }
                return (dir.appendingPathComponent(origName), bak)
            } else if lower.hasPrefix(prefix), legacyMatch == nil {
                let origName = String(name.dropLast(".original.bak".count))
                guard matchesSidecar(dir.appendingPathComponent(origName), video: videoURL) else { continue }
                legacyMatch = (dir.appendingPathComponent(origName), bak)
            }
        }
        return legacyMatch
    }

    static func hasBackup(for videoURL: URL) -> Bool {
        findBackup(for: videoURL) != nil
    }

    /// Each video gets its own archive folder even if several videos share a directory.
    private static func translationHistoryPath(for video: URL) -> URL {
        video.deletingLastPathComponent().appendingPathComponent("字幕历史", isDirectory: true)
            .appendingPathComponent(video.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    static func translationHistoryFolder(for video: URL) -> URL? {
        let folder = translationHistoryPath(for: video)
        guard safeHistoryDirectory(folder), safeHistoryDirectory(folder.deletingLastPathComponent()),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
              files.contains(where: { ["ass", "srt"].contains($0.pathExtension.lowercased()) && isRegularSubtitle($0) })
        else { return nil }
        return folder
    }

    private static func safeHistoryDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private enum TranslationReplacementError: Error {
        case unmanagedSubtitle, archiveUnavailable, activeSubtitleChanged
    }

    /// 只清理本次处理写入、并且之后未被编辑的字幕文件。
    private struct SubtitleOutputs {
        let manifest: URL
        var hashes: [String: String]

        init(backup: URL) {
            manifest = backup.appendingPathExtension("outputs.json")
            hashes = (isRegularSubtitle(manifest) ? try? Data(contentsOf: manifest) : nil).flatMap {
                try? JSONDecoder().decode([String: String].self, from: $0)
            } ?? [:]
        }

        func owns(_ url: URL) -> Bool {
            guard let fingerprint = hashes[url.lastPathComponent],
                  SubtitlePolisher.isRegularSubtitle(url),
                  let data = try? Data(contentsOf: url) else { return false }
            return fingerprint == Data(SHA256.hash(data: data)).base64EncodedString()
        }

        /// Commit only a complete retranslation. Copy old tracks to history first
        /// so a failed export never takes the current track away from the player.
        mutating func replaceTranslation(_ data: Data, to preferred: URL, video: URL, source: URL) throws -> URL {
            let fm = FileManager.default
            let dir = video.deletingLastPathComponent()
            let stem = video.deletingPathExtension().lastPathComponent
            let prefix = stem.lowercased() + "."
            let tracked = hashes.keys.sorted().compactMap { name -> URL? in
                let url = dir.appendingPathComponent(name)
                guard url.lastPathComponent == name, name.lowercased().hasPrefix(prefix),
                      ["ass", "srt"].contains(url.pathExtension.lowercased()), url != source,
                      fm.fileExists(atPath: url.path) else { return nil }
                let tail = String(name.lowercased().dropFirst(prefix.count))
                guard SubtitlePolisher.isBilingualTail(tail) || tail == "zh.srt" || tail.hasPrefix("zh.processed")
                else { return nil }
                return url
            }
            let adjacent = (try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)).filter { url in
                let name = url.lastPathComponent.lowercased()
                return url != source && name.hasPrefix(prefix) && ["ass", "srt"].contains(url.pathExtension.lowercased())
                    && SubtitlePolisher.isBilingualTail(String(name.dropFirst(prefix.count)))
            }
            if preferred == source || tracked.contains(where: { !owns($0) })
                || adjacent.contains(where: { !owns($0) })
                || (fm.fileExists(atPath: preferred.path) && !owns(preferred)) {
                throw TranslationReplacementError.unmanagedSubtitle
            }
            let old = try Dictionary(uniqueKeysWithValues: tracked.map { url in (url, try Data(contentsOf: url)) })
            if old.count == 1, old[preferred] == data { return preferred }

            if !old.isEmpty {
                let history = SubtitlePolisher.translationHistoryPath(for: video)
                for folder in [history.deletingLastPathComponent(), history] {
                    if !fm.fileExists(atPath: folder.path) { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
                    guard SubtitlePolisher.safeHistoryDirectory(folder) else { throw TranslationReplacementError.archiveUnavailable }
                }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd HHmmss"
                let stamp = formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(6)
                for (url, bytes) in old {
                    let shortName = String(url.lastPathComponent.dropFirst(prefix.count))
                    try bytes.write(to: history.appendingPathComponent("\(stamp) · \(shortName)"), options: .withoutOverwriting)
                }
            }
            guard old.allSatisfy({ url, bytes in
                owns(url) && (try? Data(contentsOf: url)) == bytes
            }), old[preferred] != nil || !fm.fileExists(atPath: preferred.path) else {
                throw TranslationReplacementError.activeSubtitleChanged
            }

            var written = false
            var removed: [URL] = []
            var updatedHashes = hashes
            do {
                if old[preferred] == nil { try data.write(to: preferred, options: .withoutOverwriting) }
                else { try data.write(to: preferred, options: .atomic) }
                written = true
                for (url, bytes) in old where url != preferred {
                    guard owns(url), (try? Data(contentsOf: url)) == bytes else { throw TranslationReplacementError.activeSubtitleChanged }
                    try fm.removeItem(at: url)
                    removed.append(url)
                    updatedHashes[url.lastPathComponent] = nil
                }
                updatedHashes[preferred.lastPathComponent] = Data(SHA256.hash(data: data)).base64EncodedString()
                try JSONEncoder().encode(updatedHashes).write(to: manifest, options: .atomic)
                hashes = updatedHashes
                return preferred
            } catch {
                for url in removed {
                    if let bytes = old[url] { try? bytes.write(to: url, options: .withoutOverwriting) }
                }
                if written, (try? Data(contentsOf: preferred)) == data {
                    if let bytes = old[preferred] { try? bytes.write(to: preferred, options: .atomic) }
                    else { try? fm.removeItem(at: preferred) }
                }
                throw error
            }
        }

        @discardableResult
        mutating func write(_ data: Data, to preferred: URL, source: URL, preserveSource: Bool = false) throws -> URL {
            let fm = FileManager.default
            var target = preferred
            if (target != source || preserveSource), fm.fileExists(atPath: target.path), !owns(target) {
                let ext = target.pathExtension.isEmpty ? "srt" : target.pathExtension
                let base = target.deletingPathExtension()
                target = base.appendingPathExtension("processed.\(ext)")
                while fm.fileExists(atPath: target.path) && !owns(target) {
                    target = base.appendingPathExtension("processed-\(UUID().uuidString).\(ext)")
                }
            }
            guard !fm.fileExists(atPath: manifest.path) || isRegularSubtitle(manifest) else {
                throw TranslationReplacementError.unmanagedSubtitle
            }
            let replacing = fm.fileExists(atPath: target.path) && (owns(target) || (target == source && !preserveSource))
            try data.write(to: target, options: replacing ? .atomic : .withoutOverwriting)
            hashes[target.lastPathComponent] = Data(SHA256.hash(data: data)).base64EncodedString()
            try JSONEncoder().encode(hashes).write(to: manifest, options: .atomic)
            return target
        }
    }

    @discardableResult
    static func restoreOriginal(for videoURL: URL) -> Bool {
        restoreOriginalWithReceipt(for: videoURL).restored
    }

    /// 恢复原字幕，并为恢复出的外文单语原轨签发一次性凭据；
    /// 随后再次触发双语翻译且用户未编辑该原轨时，可在校验一致后重新自动收起。
    static func restoreOriginalWithReceipt(for videoURL: URL) -> (restored: Bool, receipt: GeneratedEnglish?) {
        let path = videoURL.standardizedFileURL.path
        guard activeVideos.withLock({ $0.insert(path).inserted }) else { return (false, nil) }
        defer { activeVideos.withLock { _ = $0.remove(path) } }
        guard let pair = findBackup(for: videoURL),
              let data = try? Data(contentsOf: pair.backup) else { return (false, nil) }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let prefix = videoURL.deletingPathExtension().lastPathComponent.lowercased() + "."
        let outputs = SubtitleOutputs(backup: pair.backup)
        do {
            if fm.fileExists(atPath: pair.original.path) {
                guard isRegularSubtitle(pair.original) else { return (false, nil) }
                if !fm.contentsEqual(atPath: pair.original.path, andPath: pair.backup.path) {
                    guard outputs.owns(pair.original) else { return (false, nil) }
                    try data.write(to: pair.original, options: .atomic)
                }
            } else {
                try data.write(to: pair.original, options: .withoutOverwriting)
            }
            for name in outputs.hashes.keys where name.lowercased().hasPrefix(prefix) {
                let file = dir.appendingPathComponent(name)
                guard file.lastPathComponent == name, matchesSidecar(file, video: videoURL),
                      ["srt", "ass"].contains(file.pathExtension.lowercased()),
                      file != pair.original, outputs.owns(file) else { continue }
                try? fm.removeItem(at: file)
            }
            try? fm.removeItem(at: outputs.manifest)
            try? fm.removeItem(at: pair.backup)
            return (true, GeneratedEnglish(video: videoURL, created: pair.original))
        } catch {
            return (false, nil)
        }
    }

    /// 无外挂字幕时，按语言和字幕轨类型的优先顺序抽取可用文本字幕。
    struct EmbeddedSimplifiedTrack: Sendable, Equatable {
        let index: Int
        let title: String
    }

    private static let exportableTextCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text"]

    static func pickEmbeddedSimplifiedTrack(_ streams: [[String: Any]]) -> EmbeddedSimplifiedTrack? {
        let qualified = streams.compactMap { stream -> (EmbeddedSimplifiedTrack, rank: Int)? in
            guard let index = stream["index"] as? Int,
                  let codec = stream["codec_name"] as? String, exportableTextCodecs.contains(codec) else { return nil }
            let tags = stream["tags"] as? [String: String] ?? [:]
            let language = (tags["language"] ?? "").lowercased().replacingOccurrences(of: "_", with: "-")
            let title = tags["title"] ?? ""
            let display = title.lowercased()
            let disposition = stream["disposition"] as? [String: Int] ?? [:]
            let forcedTitle = display.range(of: #"\bforced\b|强制|强制字幕|僅強制"#,
                                            options: .regularExpression) != nil
            guard disposition["forced"] != 1, !forcedTitle else { return nil }
            // An ambiguous "Chinese", an English track with a conflicting title,
            // or a track marked both Simplified and Traditional cannot be assumed Hans.
            guard ["", "und", "zh", "zho", "chi", "cmn", "zh-hans", "zh-cn", "cmn-hans"].contains(language),
                  !["traditional", "hant", "繁體", "繁体"].contains(where: display.contains) else { return nil }
            let explicitLanguage = ["zh-hans", "zh-cn", "cmn-hans"].contains(language)
            let explicitTitle = display.range(of: #"\bsimplified\b|\bhans\b|简体|簡體|简中|簡中"#,
                                              options: .regularExpression) != nil
            guard explicitLanguage || explicitTitle else { return nil }
            return (.init(index: index, title: title), disposition["hearing_impaired"] == 1 ? 1 : 0)
        }
        return qualified.min(by: { ($0.rank, $0.0.index) < ($1.rank, $1.0.index) })?.0
    }

    static func embeddedSimplifiedTrack(for videoURL: URL) -> EmbeddedSimplifiedTrack? {
        embeddedSubtitleStreams(for: videoURL).flatMap(pickEmbeddedSimplifiedTrack)
    }

    static func exportEmbeddedSimplifiedSubtitle(for videoURL: URL) -> URL? {
        guard let track = embeddedSimplifiedTrack(for: videoURL) else { return nil }
        return extractEmbeddedSubtitle(for: videoURL, selectedSimplifiedTrack: track)
    }

    static func extractEmbeddedSubtitle(for videoURL: URL, preferForeign: Bool = false,
                                        selectedSimplifiedTrack: EmbeddedSimplifiedTrack? = nil,
                                        requireNewFile: Bool = false,
                                        isCancelled: () -> Bool = { Task.isCancelled }) -> URL? {
        guard let ffmpeg = Thumbnails.ffmpeg else { return nil }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let candidateTracks: [(index: Int?, language: String?)]
        if let selectedSimplifiedTrack {
            candidateTracks = [(index: selectedSimplifiedTrack.index, language: "zh-Hans")]
        } else {
            candidateTracks = embeddedTextTracks(for: videoURL, preferForeign: preferForeign)
                ?? [(index: nil, language: nil)]
        }
        let temp = dir.appendingPathComponent(".subtitle-extract-\(UUID().uuidString).srt")
        defer { try? fm.removeItem(at: temp) }
        for track in candidateTracks {
            guard !isCancelled() else { return nil }
            let target = dir.appendingPathComponent("\(stem).embedded\(track.language.map { "." + $0 } ?? "").srt")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            let map = track.index.map { "0:\($0)" } ?? "0:s:0"
            proc.arguments = ["-y", "-nostdin", "-v", "error", "-i", videoURL.path, "-map", map, temp.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0,
                      let content = try? String(contentsOf: temp, encoding: .utf8),
                      !parse(content).isEmpty else { continue }
                if selectedSimplifiedTrack != nil,
                   !isChineseContent(parse(content)) { continue }
                let extracted = Data(content.utf8)
                if fm.fileExists(atPath: target.path) {
                    // Repeated extraction must not fall through to a lower-priority language.
                    if (try? Data(contentsOf: target)) == extracted { return requireNewFile ? nil : target }
                    // Keep any previous/user-edited sidecar untouched.
                    let alternate = dir.appendingPathComponent(
                        "\(stem).embedded.\(UUID().uuidString.prefix(8))\(track.language.map { "." + $0 } ?? "").srt"
                    )
                    guard !isCancelled() else { return nil }
                    try extracted.write(to: alternate, options: [.withoutOverwriting])
                    return alternate
                }
                guard !isCancelled() else { return nil }
                try extracted.write(to: target, options: [.withoutOverwriting])
                return target
            } catch {
                continue
            }
        }
        return nil
    }

    private static func embeddedSubtitleStreams(for videoURL: URL) -> [[String: Any]]? {
        guard let ffprobe = MediaRuntime.ffprobePath else { return nil }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-select_streams", "s", "-show_entries",
                             "stream=index,codec_name:stream_tags=language,title:stream_disposition=forced,hearing_impaired",
                             "-of", "json", videoURL.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = payload["streams"] as? [[String: Any]] else { return nil }
        return streams
    }

    private static func embeddedTextTracks(for videoURL: URL, preferForeign: Bool) -> [(index: Int?, language: String?)]? {
        guard let streams = embeddedSubtitleStreams(for: videoURL) else { return nil }
        let textCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text"]
        let tracks = streams.compactMap { stream -> (index: Int, language: String?, rank: Int)? in
            guard let index = stream["index"] as? Int, let codec = stream["codec_name"] as? String,
                  textCodecs.contains(codec) else { return nil }
            let tags = stream["tags"] as? [String: String]
            let language = tags?["language"].flatMap(normalizeLanguageTag)
            let disposition = stream["disposition"] as? [String: Int]
            let rank = (preferForeign && language == "zh" ? 4 : 0)
                + (disposition?["forced"] == 1 ? 2 : 0) + (disposition?["hearing_impaired"] == 1 ? 1 : 0)
            return (index, language, rank)
        }
        return tracks.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map { ($0.index, $0.language) }
    }

    /// 可显式为 MKV 封装 ASS。日常翻译写出外挂字幕，不重写媒体容器。
    static func embedSubtitle(subtitleURL: URL, into videoURL: URL) {
        guard let ffmpeg = Thumbnails.ffmpeg else { return }
        let ext = videoURL.pathExtension.lowercased()
        guard ext == "mkv" else { return }
        let fm = FileManager.default
        guard let origSize = (try? videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), origSize >= 65_536,
              fm.fileExists(atPath: subtitleURL.path) else { return }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let tmp = dir.appendingPathComponent(".\(stem).submux.\(UUID().uuidString.prefix(8)).\(ext)")
        defer { try? fm.removeItem(at: tmp) }

        let title = "闪电全能下载 AI 字幕"
        let previousTracks = embeddedSubtitleStreams(for: videoURL)?.compactMap { stream -> Int? in
            guard (stream["tags"] as? [String: String])?["title"] == title else { return nil }
            return stream["index"] as? Int
        } ?? []
        let args = [
            "-y", "-nostdin", "-v", "error",
            "-i", videoURL.path,
            "-i", subtitleURL.path,
            "-map", "0:v",
            "-map", "0:a?",
            "-map", "1:0",
            "-map", "0:s?",
            "-map", "0:t?",
            "-map", "0:d?",
        ] + previousTracks.flatMap { ["-map", "-0:\($0)"] } + [
            "-c", "copy",
            "-disposition:s", "-default",
            "-metadata:s:s:0", "language=chi",
            "-metadata:s:s:0", "title=\(title)",
            "-disposition:s:0", "default",
            tmp.path,
        ]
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
    static func parseASSPlainText(_ content: String, preserveTimestamps: Bool = false) -> [Cue] {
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
            if !text.isEmpty, !preserveTimestamps || endMs > startMs {
                cues.append(Cue(startMs: startMs, endMs: preserveTimestamps ? endMs : max(endMs, startMs + 100), text: text))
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

    private static let assOverride = #"\{(?:\\[a-zA-Z][^{}\\]*)+\}"#
    private static let assAlignment = #"\\an([1-9])(?=\\|\})"#

    static func stripTags(_ text: String) -> String {
        var out = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: assOverride, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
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
    static func parse(_ content: String, preferChineseInBilingual: Bool = false) -> [Cue] {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var rawEntries: [(start: Int, end: Int, lines: [String], alignment: Int?)] = []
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
                    var alignment: Int?
                    while i < lines.count {
                        let t = lines[i].trimmingCharacters(in: .whitespaces)
                        if t.isEmpty { break }
                        if alignment == nil,
                           let tag = t.range(of: Self.assOverride, options: .regularExpression),
                           let position = t[tag].range(of: Self.assAlignment, options: .regularExpression) {
                            alignment = Int(String(t[position].last ?? " "))
                        }
                        let clean = stripTags(t)
                        if !clean.isEmpty { textLines.append(clean) }
                        i += 1
                    }
                    if !textLines.isEmpty {
                        rawEntries.append((start, max(end, start), textLines, alignment))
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
                text = entry.lines[preferChineseInBilingual ? 0 : 1]
            } else {
                let separator = dialogueLines(entry.lines.joined(separator: "\n")) == nil ? " " : "\n"
                text = entry.lines.joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !text.isEmpty {
                cues.append(Cue(startMs: entry.start, endMs: entry.end, text: text, alignment: entry.alignment))
            }
        }
        return cues
    }

    // 只去掉明确标记的配乐，不匹配对白中裸写的 music / 音乐，也不删歌词。
    static func withoutMusicMarkers(_ text: String) -> String {
        let noun = #"(?:music|background\s+music|instrumental(?:\s+music)?|音乐|背景音乐|纯音乐|配乐)"#
        let action = #"(?:\s+(?:plays?|playing|continues?|fades?(?:\s+(?:in|out))?|stops?|ends?)|[\s　]*(?:响起|播放|持续|渐入|渐出|停止|结束))?"#
        let marker = #"[\[（(【［]"# + #"\s*"# + noun + action + #"\s*[.!。…]?\s*[\]）)】］]"#
        let stripped = text.replacingOccurrences(of: marker, with: "", options: [.regularExpression, .caseInsensitive])
        let substance = stripped.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "♪♫♬♩♭♮♯🎵🎶.。…-–—")))
        guard !substance.isEmpty else { return "" }
        guard stripped != text else { return text }
        return stripped.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
                     .replacingOccurrences(of: #"\s+([,.!?，。！？；])"#, with: "$1", options: .regularExpression)
                     .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // YouTube 自动 SRT/VTT 把每条对白多留到后续一两条。双语不叠加旧句，但保留各句开始时间和原话。
    // 独立位置（如顶部的标识）和同一刻开始的真实并行字幕不强行改写。
    static func prepareTranslationCues(_ cues: [Cue], resolveRollingOverlap: Bool) -> [Cue] {
        var adjusted = cues
        if resolveRollingOverlap {
            let sorted = cues.indices.sorted { (cues[$0].startMs, $0) < (cues[$1].startMs, $1) }
            var laterStart: [Int: Int] = [:]
            var blockers: [Int: Int] = [:]
            for index in sorted.reversed() {
                let cue = cues[index]
                let alignment = cue.alignment ?? 2
                if let later = laterStart[alignment], later > cue.startMs {
                    blockers[alignment] = later
                    laterStart[alignment] = cue.startMs
                } else if laterStart[alignment] == nil {
                    laterStart[alignment] = cue.startMs
                }
                if let next = blockers[alignment], next - cue.startMs >= 10 {
                    adjusted[index].endMs = min(cue.endMs, next)
                }
            }
        }
        return adjusted.compactMap { original in
            var cue = original
            cue.text = withoutMusicMarkers(cue.text)
            guard !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if let secondary = cue.secondaryText {
                let speech = withoutMusicMarkers(secondary)
                cue.secondaryText = speech.isEmpty ? nil : speech
            }
            return cue
        }
    }

    /// 去除 YouTube 自动字幕的滚动重复行、合并碎片短句、清理行首孤立标点。
    static func cleanRollingSubtitles(_ raw: [Cue], mergeFragments: Bool = true) -> [Cue] {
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
            if mergeFragments, let last = merged.last,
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

    static func splitTextNaturally(_ text: String, maxChars: Int, isCJK: Bool) -> [String] {
        var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var chunks: [String] = []
        let softBreaks: Set<Character> = [",", ";", ":", "，", "；", "：", "、", "。", "？", "！"]
        let clauseWords: Set<String> = ["and", "but", "so", "or", "which", "that", "because", "when", "while", "where", "who", "if", "to", "for"]
        let newSentenceWords: Set<String> = ["I", "I'm", "I'll", "I'd", "I've", "Instead", "Now", "So", "But", "First", "Second", "Let's", "Hey", "Oh", "Oh,", "Okay", "Okay,", "If", "Then"]
        let clauseStarts = ["you can ", "we're ", "and it can ", "this is "]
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
                        let startsClause = clauseStarts.contains { prefix in
                            let end = min(chars.count, idx + 1 + prefix.count)
                            return String(chars[(idx + 1)..<end]).lowercased() == prefix
                        }
                        if (newSentenceWords.contains(word) || startsClause) && !isAwkwardEnglishSplit(chars, at: idx) {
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
                } else if let space = (minIdx...maxIdx).filter({ chars[$0].isWhitespace })
                    .min(by: { abs($0 - target) < abs($1 - target) }) {
                    splitAt = space
                } else {
                    splitAt = (minIdx...maxIdx).reversed().first { idx in
                        let prev = chars[idx - 1]
                        let next = chars[idx]
                        return (next.isWhitespace || prev.isWhitespace || prev.isCJK || next.isCJK)
                            && !"，。？！」』、；：）".contains(next)
                            && !"「『（".contains(prev)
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

    private static func dialogueLines(_ text: String) -> [String]? {
        let lines = text.components(separatedBy: "\n")
        // A speaker change can start only on the second line when the first
        // is the previous speaker's continuation from the preceding cue.
        guard lines.count == 2,
              lines[0].contains(where: \.isLetter),
              lines[1].range(of: #"^\s*[-–—－][\s\p{P}]*[\p{L}\p{N}]"#, options: .regularExpression) != nil
        else { return nil }
        return lines
    }

    private static func displayLinesPreservingSpeakers(_ text: String, secondary: Bool) -> [String] {
        if let speakers = dialogueLines(text) {
            return speakers.flatMap { subtitleDisplayLines($0, secondary: secondary) }
        }
        return subtitleDisplayLines(text, secondary: secondary)
    }

    private static let subtitleDisplayAddress = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?://|www\.)[a-z0-9][a-z0-9./_?=&%+~#:@-]*"#
    )

    /// 双语优先每种语言一行；宽度不足时保持字号和字形，按字体实际宽度断行。
    private static func bilingualASSLine(_ text: String, secondary: Bool, fontSize: Int,
                                         availableWidth: Int) -> String {
        let separator = dialogueLines(text) == nil ? " " : "  /  "
        var line = text.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .joined(separator: separator)
        if !secondary {
            line = normalizeChineseInterruption(line)
        }
        let size = CGFloat(fontSize)
        let name = (secondary ? "Helvetica Neue" : "PingFang SC") as CFString
        let regular = CTFontCreateWithName(name, size, nil)
        let font = secondary ? regular :
            CTFontCreateCopyWithSymbolicTraits(regular, size, nil, .boldTrait, .boldTrait) ?? regular
        let attributed = NSAttributedString(string: line, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil)
        guard width > CGFloat(availableWidth), attributed.length > 0 else { return escapeASS(line) }

        if let lines = SubtitlePhraseLayout.balanced(line, font: font, width: availableWidth) {
            return lines.map(escapeASS).joined(separator: #"\N"#)
        }

        // Core Text finds natural word/punctuation boundaries; cluster fallback
        // also handles unusually long single tokens without dropping characters.
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let utf16 = line as NSString
        let addresses = subtitleDisplayAddress.matches(in: line, range: NSRange(location: 0, length: utf16.length)).map(\.range)
        var offset = 0
        var lines: [String] = []
        while offset < attributed.length {
            let remaining = attributed.length - offset
            let suggested = CTTypesetterSuggestLineBreak(typesetter, offset, Double(availableWidth))
            let candidate = suggested > 0 ? suggested :
                CTTypesetterSuggestClusterBreak(typesetter, offset, Double(availableWidth))
            var length = candidate > 0 ? min(candidate, remaining) :
                utf16.rangeOfComposedCharacterSequence(at: offset).length
            let end = offset + length
            if let address = addresses.first(where: { $0.location < end && end < NSMaxRange($0) }),
               address.location > offset {
                // Give the address its own intact line if the remaining space cannot fit it.
                // Exceptional tokens wider than a whole line can still wrap rather than get clipped.
                length = address.location - offset
            }
            let part = utf16.substring(with: NSRange(location: offset, length: length))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { lines.append(escapeASS(part)) }
            offset += length
        }
        return lines.joined(separator: #"\N"#)
    }

    static func normalizeChineseInterruption(_ text: String) -> String {
        guard text.contains(where: \.isCJK) else { return text }
        return text.replacingOccurrences(of: #"(?<=[\p{Han}A-Za-z0-9”」])\s*[-–—－]{1,3}$"#,
                                         with: "…", options: .regularExpression)
    }

    /// 影视中文字幕规范：
    /// 折叠内部换行；以空格替换中文句号、逗号与分号，保留列举项之间的顿号。
    static func sanitizeChineseSubtitleLine(_ text: String) -> String {
        // Decode only explicit format escapes from an AI translation. Preserve ordinary Latin words
        // and backslashes in paths. Genuine ASS styling is added later by renderASS.
        var line = text
            .replacingOccurrences(of: assOverride, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\+(?:[NnRr](?![A-Za-z0-9_])|h(?=\s|\p{Han}|$))"#,
                                  with: " ", options: .regularExpression)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.contains(where: \.isCJK) else { return line }
        // 清除模型在单行译文前添加的列表或分隔符，保留词内连字符与负数。
        line = line.replacingOccurrences(of: #"^(?:[-–—－]{1,3}\s+|[–—－]{1,3}(?=[\p{Han}“「]))"#,
                                         with: "", options: .regularExpression)
        for mark in ["。", "，", "；"] {
            line = line.replacingOccurrences(of: mark, with: " ")
        }
        // 转折词与正文可分开；序数词若没有显式标点，不拆「第一个」「第一阶段」等完整词。
        line = line.replacingOccurrences(
            of: #"^(首先|其次|最后|此外|另外|同时|不过|但是|所以|因此|于是|其实)(?=[\p{Han}])"#,
            with: "$1 ",
            options: .regularExpression
        )
        // 中英文与数字之间自动留出半角空格（在wandering.app免费 → 在 wandering.app 免费）
        line = line.replacingOccurrences(
            of: #"([\p{Han}])([A-Za-z0-9])"#,
            with: "$1 $2",
            options: .regularExpression
        )
        line = line.replacingOccurrences(
            of: #"([A-Za-z0-9])([\p{Han}])"#,
            with: "$1 $2",
            options: .regularExpression
        )
        line = line.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let trailingRemovable: Set<Character> = [",", ";", "、"]
        while let last = line.last, trailingRemovable.contains(last) {
            line.removeLast()
        }
        return normalizeChineseInterruption(line.trimmingCharacters(in: .whitespaces))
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
            let placement = cue.alignment.map { "{\\an\($0)}" } ?? ""
            return "\(idx + 1)\n\(formatSRTTimestamp(cue.startMs)) --> \(formatSRTTimestamp(cue.endMs))\n\(placement)\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    private static func subtitlePresentationWidth(for video: URL) async -> Int {
        guard FileManager.default.fileExists(atPath: video.path),
              let track = try? await AVURLAsset(url: video).loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return 1920 }
        let frame = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0 else { return 1920 }
        return Int(min(1920, max(360, (frame.width / frame.height * 1080).rounded())))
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
    /// 双语各一行优先，超宽时自然换行；每条字幕仍保留原时间。
    /// 两个字体均为 macOS libass / CoreText 100% 公开可命中字体，避免私有字体回退导致字形怪异。
    static func renderASS(_ cues: [Cue], bilingual: Bool, allowCombinedText: Bool = true,
                          presentationWidth: Int = 1920) -> String {
        let playWidth = min(1920, max(360, presentationWidth))
        let compact = playWidth < 1080
        let primarySize = compact ? 40 : 70
        let secondarySize = compact ? 27 : 44
        let margin = compact ? 28 : 60
        let availableWidth = min(1640, playWidth - 2 * margin - 24)
        let header = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playWidth)
        PlayResY: 1080
        ScaledBorderAndShadow: yes
        WrapStyle: \(bilingual ? 2 : 0)

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,PingFang SC,\(primarySize),&H00FFFFFF,&H000000FF,&H00181818,&H64000000,1,0,0,0,100,100,0,0,1,2.6,1.2,2,\(margin),\(margin),48,1
        Style: Secondary,Helvetica Neue,\(secondarySize),&H00E8E8E8,&H000000FF,&H00181818,&H64000000,0,0,0,0,100,100,0,0,1,2.0,0.9,2,\(margin),\(margin),48,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        """
        let lines = cues.map { cue -> String in
            let start = formatASSTimestamp(cue.startMs)
            let end = formatASSTimestamp(max(cue.endMs, cue.startMs + 10))
            let body: String
            let topText: String
            let bottomText: String?
            if let secondary = cue.secondaryText, bilingual {
                topText = cue.text
                bottomText = secondary
            } else if bilingual, allowCombinedText, dialogueLines(cue.text) == nil, let nl = cue.text.firstIndex(of: "\n") {
                topText = String(cue.text[..<nl])
                bottomText = String(cue.text[cue.text.index(after: nl)...])
            } else {
                topText = cue.text
                bottomText = nil
            }
            if let bottomText {
                let top = bilingualASSLine(topText, secondary: false, fontSize: primarySize, availableWidth: availableWidth)
                let bottom = bilingualASSLine(bottomText, secondary: true, fontSize: secondarySize, availableWidth: availableWidth)
                body = "\(top)\\N{\\rSecondary}\(bottom)"
            } else if bilingual {
                body = bilingualASSLine(topText, secondary: false, fontSize: primarySize, availableWidth: availableWidth)
            } else {
                body = displayLinesPreservingSpeakers(topText, secondary: false)
                    .map(escapeASS).joined(separator: #"\N"#)
            }
            let placement = cue.alignment.map { "{\\an\($0)}" } ?? ""
            return "Dialogue: 0,\(start),\(end),Default,,0,0,0,,\(placement)\(body)"
        }
        return header + "\n" + lines.joined(separator: "\n") + "\n"
    }

    private static func subtitleDisplayLines(_ text: String, secondary: Bool) -> [String] {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let isCJK = line.contains(where: \.isCJK)
        let limit = isCJK ? (secondary ? 36 : 23) : (secondary ? 66 : 38)
        if isCJK {
            let width = line.reduce(0) { $0 + ($1.isASCII ? 2 : 3) }
            if width <= limit * 3 { return [line] }
        }
        return splitTextNaturally(line, maxChars: limit, isCJK: isCJK)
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
        let session = SubtitleOriginGuard.makeSession(cfg)
        defer { session.finishTasksAndInvalidate() }
        guard !Task.isCancelled, let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let content = responseText(data, provider: config.provider) else { return [] }
        return content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.contains("=") && $0.count <= 80 }
            .prefix(20)
            .map { $0 }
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

    private static let subtitleNumberPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[0-9]+(?:[.,][0-9]+)*(?![A-Za-z0-9])"#
    )

    private static func subtitleNumberTokens(_ text: String) -> [String] {
        guard let subtitleNumberPattern, text.contains(where: { $0.isASCII && $0.isNumber }) else { return [] }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        return subtitleNumberPattern.matches(in: text, range: full).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]).replacingOccurrences(of: ",", with: "") }
        }
    }

    /// Scan the whole subtitle track before applying the review budget.
    static func findProblematicTranslationIndices(sources: [String], translations: [String], bilingual: Bool,
                                                  limit: Int, durationsMs: [Int] = [], minimumSeverity: Int = 1, lineTarget: Int = SubtitleStyleStandard.chineseLineTarget) -> [Int] {
        guard limit > 0 else { return [] }
        let topLines = zip(sources, translations).map { source, translated in
            let lineCount = dialogueLines(source) == nil ? 1 : 2
            let top = bilingual ? translated.components(separatedBy: "\n").prefix(lineCount).joined(separator: " ") : translated
            return top.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let semanticFlags = SubtitleReviewEvidence.flags(sources: sources, translations: topLines)
        // Explicit numbers provide a low-cost signal for content pulled forward from the next cue.
        // English and Chinese can legitimately express numbers differently, so this only triggers review.
        let sourceNumbers = sources.map { Set(subtitleNumberTokens($0)) }
        let sourceWords = sources.map { $0.lowercased().split { !$0.isLetter && !$0.isNumber } }
        let chineseText = topLines.map { String($0.filter(\.isCJK)) }
        var problems: [(index: Int, severity: Int)] = []
        for i in 0..<min(sources.count, topLines.count) {
            let src = sources[i].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard src.contains(where: { $0.isLetter && $0.isASCII }),
                  subtitleWithoutModel(src) == nil else { continue }
            let top = topLines[i]
            let cjkCount = top.count(where: \.isCJK)
            let asciiLetters = top.count(where: { $0.isASCII && $0.isLetter })
            let heavilyMixed = cjkCount > 0 && asciiLetters > max(18, cjkCount * 2) && src.count > 16
            let overlong = cjkCount > max(32, src.split(separator: " ").count * 2 + 8)
            let repeated = i > 0 && cjkCount >= 2 && chineseText[i] == chineseText[i - 1]
                && sourceWords[i] != sourceWords[i - 1]
                && (cjkCount >= 8 || sourceWords[i].count >= 5)
            let translationNumbers = Set(subtitleNumberTokens(top))
            let addsNumber = sourceNumbers[i].isEmpty && !translationNumbers.isEmpty
            let changesNumber = !sourceNumbers[i].isEmpty && !translationNumbers.isEmpty
                && sourceNumbers[i].isDisjoint(with: translationNumbers)
                && top.range(of: #"[0-9]\s*[万萬亿億千百]"#, options: .regularExpression) == nil
            let orphanedParticle = cjkCount == 1 && src.split(whereSeparator: \.isWhitespace).count >= 4
            // Count longer Chinese lines and fast speech separately. The English source is
            // preserved, even when its timings are too dense for the viewing guide.
            let units = SubtitleStyleStandard.halfUnits(top)
            let overLineTarget = units > 2 * lineTarget
            let tooFast = i < durationsMs.count && cjkCount > 0 && units * 500 > max(1, durationsMs[i]) * SubtitleStyleStandard.adultCharactersPerSecond
            // A very dense line can look plausible to the model while borrowing from its neighbors.
            // Promote only the clear outliers into the local model's small review budget.
            let severeExpansion = i < durationsMs.count && cjkCount >= 24
                && cjkCount * 1000 > max(1, durationsMs[i]) * 13
                && cjkCount > src.split(whereSeparator: \.isWhitespace).count * 5 / 2 + 6
            let stutter = top.range(of: #"(?:^|\s)(?:但但|我我|是的\s*是的)(?=\s|$)"#,
                                    options: .regularExpression) != nil
            let anticipatesNumber = i + 1 < sourceNumbers.count && !translationNumbers
                .subtracting(sourceNumbers[i]).isDisjoint(with: sourceNumbers[i + 1])
            let severity = (semanticFlags[i] ? 8 : 0) + (cjkCount == 0 ? 8 : 0) + (heavilyMixed || orphanedParticle ? 4 : 0)
                + (anticipatesNumber || addsNumber || changesNumber ? 4 : 0) + (repeated ? 6 : 0)
                + (severeExpansion || units > 3 * lineTarget ? 4 : (overlong || overLineTarget || tooFast || stutter ? 2 : 0))
            if severity >= minimumSeverity { problems.append((i, severity)) }
        }
        return problems.sorted { lhs, rhs in
            lhs.severity == rhs.severity ? lhs.index < rhs.index : lhs.severity > rhs.severity
        }.prefix(limit).map(\.index)
    }

    /// A standalone identifier can be shown unchanged. The narrow patterns keep
    /// ordinary words, speaker tags and ambiguous spoken amounts in translation.
    static func subtitleWithoutModel(_ source: String) -> String? {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\n") else { return nil }
        let literal = #"^(?:[+]?\d(?:[\d ()-]*\d)?[.!?。！？]?|[$€£¥][ \t]*\d[\d,.]*(?:[!?。！？])?|https?://\S+|[A-Z][a-z]+(?:[A-Z][A-Za-z0-9]+)+[.!?。！？]?)$"#
        if text.range(of: literal, options: .regularExpression) != nil {
            return text
        }

        // Spoken currency shorthand has a fixed thousand multiplier when the
        // whole utterance is an amount such as “Nineteen grand?”.
        let words = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?。！？"))
            .split { $0 == " " || $0 == "-" }
        guard words.last == "grand", (2...3).contains(words.count) else { return nil }
        let small = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                     "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                     "eighteen", "nineteen"]
        let tens = ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        let value: Int
        if words.count == 2, let units = small.firstIndex(of: String(words[0])), units > 0 {
            value = units
        } else if let decade = tens.firstIndex(of: String(words[0])) {
            let units = words.count == 3 ? small.firstIndex(of: String(words[1])) : 0
            guard let units, units < 10 else { return nil }
            value = (decade + 2) * 10 + units
        } else {
            return nil
        }
        let punctuation = text.hasSuffix("?") || text.hasSuffix("？") ? "？" : text.hasSuffix("!") ? "！" : ""
        return "\(value),000" + punctuation
    }

    /// 判断一句字幕是否完全由逗号分隔的专有名词/品牌名列表组成（如 "TikTok, Twitter, LinkedIn, Substack?"）。
    /// 模型若原样保留这类品牌名列表，不应被误判为「未翻译」。
    static func isProperNounList(_ source: String) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }
        let body = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?。！？…"))
        let segments = body.split(whereSeparator: { $0 == "," || $0 == "、" || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard segments.count >= 2 else { return false }

        let commonWords: Set<String> = [
            "i", "you", "we", "they", "he", "she", "it", "the", "a", "an",
            "this", "that", "these", "those", "what", "why", "how", "when", "where", "who",
            "yes", "no", "not", "ok", "okay", "yeah", "wait", "stop", "look", "come", "go",
            "get", "make", "take", "see", "know", "think", "want", "like", "just", "now", "here", "there"
        ]
        let tokenPattern = #"^[A-Z][A-Za-z0-9.+#-]*$"#
        var hasBrandShape = false
        for segment in segments {
            let words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            guard (1...2).contains(words.count) else { return false }
            for word in words {
                guard word.range(of: tokenPattern, options: .regularExpression) != nil else { return false }
                if commonWords.contains(word.lowercased()) { return false }
                if word.dropFirst().contains(where: { $0.isUppercase || $0.isNumber }) || word.count >= 4 {
                    hasBrandShape = true
                }
            }
        }
        return hasBrandShape
    }

    /// 按实际翻译完成度给出更准确的状态与具体句数提示：
    /// - 占比 >= 90% 且无服务报错：视为正常完成，写明少数保留原文的句数，不弹出误导性警告感叹号；
    /// - 占比 < 90% 或发生服务报错：保持警告状态，写明已处理句数/总句数，方便决定是否重试。
    static func partialCompletionNotice(accepted: Int, total: Int, translate: Bool,
                                        bilingual: Bool, chineseEnglish: Bool,
                                        serviceError: String?) -> (message: String, status: ProcessingResult.Status, clearCheckpoint: Bool) {
        guard accepted > 0, total > 0 else {
            let summary = L("未生成 AI 字幕，已保留原文")
            return (serviceError.map { summary + " · " + $0 } ?? summary, .warning, false)
        }
        let remaining = max(0, total - accepted)
        if serviceError == nil, Double(accepted) / Double(total) >= 0.9 {
            let base: String
            if chineseEnglish { base = L("已生成中英双语字幕") }
            else if bilingual { base = L("已生成双语字幕") }
            else { base = translate ? L("已生成中文字幕") : L("AI 字幕校对完成") }
            let suffix = String(format: L("（%d 句保留原文）"), remaining)
            return (base + suffix, .success, true)
        }
        let summary = translate
            ? String(format: L("已翻译 %d/%d 句，其余保留原文"), accepted, total)
            : String(format: L("已处理 %d/%d 句，其余保留原文"), accepted, total)
        return (serviceError.map { summary + " · " + $0 } ?? summary, .warning, false)
    }

    static func isPlausibleChineseTranslation(_ translation: String, source: String) -> Bool {
        guard translation.contains(where: \.isCJK) else { return false }
        // A short utterance can legitimately expand in translation. Block only extreme
        // expansion, which often means the model copied context or its own commentary.
        let sourceWords = source.split(whereSeparator: \.isWhitespace).count
        let sourceCJK = source.count(where: \.isCJK)
        let maximum = max(48, sourceWords * 4 + 8, sourceCJK * 2 + 12)
        let visibleLength = translation.count { !$0.isWhitespace }
        return visibleLength <= maximum
    }

    private static func callAI(batch: [String], config: SubtitlePolishConfig, translate: Bool, bilingual: Bool,
                               glossary: [String] = [], toEnglish: Bool = false, englishFragments: Bool = false,
                               title: String = "", prevContext: [String] = [], nextContext: [String] = [], revising: Bool = false, shortReview: Bool = false, wholePhrase: Bool = false, plan: SubtitleTranslationPlan? = nil) async -> (texts: [String], accepted: Int, error: String?) {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHunyuan = translate && usesHunyuanTemplate(config, model: config.model)
        let route = config.provider == .anthropic ? "/messages" : "/chat/completions"
        // Ollama's compatibility route can still generate a reasoning trace for Qwen3.
        let isNativeQwen = translate && config.provider == .ollama && config.model.lowercased().contains("qwen3")
        let endpoint = isHunyuan ? ollamaGenerateEndpoint(base)
            : isNativeQwen ? ollamaNativeEndpoint(base, path: "/api/chat") : base + route
        guard !base.isEmpty, !config.model.isEmpty,
              let url = URL(string: endpoint) else { return (batch, 0, L("AI 字幕服务尚未配置")) }
        if isHunyuan, !toEnglish, batch.count == 1, let speakers = dialogueLines(batch[0]) {
            var translated: [String] = []
            for line in speakers {
                let source = line.replacingOccurrences(of: #"^\s*[-–—－]\s*"#, with: "", options: .regularExpression)
                if let literal = subtitleWithoutModel(source) {
                    translated.append("-" + literal)
                    continue
                }
                let result = await callAI(batch: [source], config: config, translate: true, bilingual: false,
                                          glossary: glossary, title: title, revising: revising, plan: plan)
                guard result.accepted == 1, let text = result.texts.first else {
                    return (batch, 0, result.error)
                }
                translated.append("-" + text)
            }
            let top = translated.joined(separator: "\n")
            return ([bilingual ? top + "\n" + batch[0] : top], 1, nil)
        }
        // Translate two speakers as separate numbered entries, then restore the
        // original cue boundary and exact source timestamps after validation.
        let requestGroups = batch.map { cue -> [String] in
            guard translate, !toEnglish, let lines = dialogueLines(cue) else { return [cue] }
            return lines.map { $0.replacingOccurrences(
                of: #"^\s*[-–—－]\s*"#, with: "", options: .regularExpression
            ) }
        }
        let requestCues = requestGroups.flatMap { $0 }
        let plainWholePhrase = wholePhrase && isNativeQwen && !toEnglish && requestCues.count == 1
        let jsonItems = requestCues.enumerated().map { index, text -> String in
            let clean: String
            if let speakers = dialogueLines(text) {
                clean = speakers.map {
                    $0.range(of: #"^\s*[-–—－]\s*\p{L}"#, options: .regularExpression) == nil
                        ? "-" + $0 : $0
                }.joined(separator: "\n")
            } else {
                clean = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            }
            let escaped = (try? JSONSerialization.data(withJSONObject: [clean]))
                .flatMap { String(data: $0, encoding: .utf8) }
                .map { String($0.dropFirst().dropLast()) } ?? "\"\(clean)\""
            return "  \"\(index + 1)\": \(escaped)"
        }.joined(separator: ",\n")
        let numberedJSON = "{\n\(jsonItems)\n}"
        var userBlocks: [String] = []
        if !title.isEmpty { userBlocks.append("视频文件名（仅供辨认术语，可能含作者或标题文案，严禁当成对白翻译）：\(title)") }
        if !prevContext.isEmpty {
            let ctx = prevContext.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n")
            userBlocks.append("前文语境（仅供参考，绝不要输出到 JSON 中）：\n\(ctx)")
        }
        userBlocks.append("待处理字幕 JSON（共 \(requestCues.count) 条，键为 \"1\" 到 \"\(requestCues.count)\"）：\n\(numberedJSON)")
        if !nextContext.isEmpty {
            let ctx = nextContext.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n")
            userBlocks.append("后文语境（仅供参考，用来理解跨行未完的句子，绝不要输出到 JSON 中）：\n\(ctx)")
        }
        var guidance = ""
        if translate && !toEnglish {
            guidance = plan?.guidance(groups: requestGroups) ?? ""
            if plan?.genre == .tutorial, requestCues.contains(where: {
                $0.range(of: #"(?i)\b(?:drop|skip|remov)\w*\s+(?:a single|any|the|some)?\s*tests?\b"#, options: .regularExpression) != nil
            }) {
                guidance += " drop/skip tests 指删减或跳过测试，保留原文否定，不能理解成测试失败。"
            }
            let commands = requestCues.flatMap { SubtitleReviewEvidence.commands(in: $0) }
            if !commands.isEmpty {
                guidance += " 仅在命令出现的条目里原样保留命令及斜杠：" + commands.joined(separator: "、")
            }
        }
        if revising {
            userBlocks.append("复核本段字幕：先看前后文，再核对专名、时间、数量上限、否定和动作属于哪一条。对照原文，不补入前后条才出现的内容，不猜未说出的事实。")
        }
        if wholePhrase {
            userBlocks.append("本条是同一段连续原话，可能包含多个分句或句子。必须译完每个分句，尤其不要漏最后一个动作、转折、比较或限制；不能只概括开头。可用两行的总长度表达，仍以单个 JSON 值返回，由软件换行。输出前从句尾向前核对最后一句也在译文里。")
        }
        if !guidance.isEmpty { userBlocks.append(guidance) }
        let userContent = userBlocks.joined(separator: "\n\n")
        let needle = ((revising ? prevContext.suffix(1) : []) + requestCues).joined(separator: " ")
        let glossaryBlock: String
        if config.usesLocalEndpoint {
            let matches = glossary.filter { entry in
                guard let delimiter = entry.firstIndex(of: "=") else {
                    return needle.localizedCaseInsensitiveContains(entry)
                }
                let term = entry[..<delimiter].trimmingCharacters(in: .whitespaces)
                return SubtitleTerminology.containsTerm(term, in: needle)
            }.prefix(6)
            if matches.contains(where: { $0.contains("=") }) {
                glossaryBlock = "\n专名参考（只在指代明确时采用词条中的译名或拼写；勿加入原文没有的名称）：\n"
                    + matches.joined(separator: "\n")
            } else {
                glossaryBlock = matches.isEmpty ? "" :
                    "\n原文中可能出现的专名（仅供辨认，若指片名或人名优先采用常见译名，勿加入原文没有的名称）：\n"
                    + matches.joined(separator: "、")
            }
        } else {
            glossaryBlock = glossary.isEmpty ? "" : "\n全片统一术语表（务必严格遵守）：\n" + glossary.joined(separator: "\n")
        }
        let systemPrompt = toEnglish
            ? """
            Translate each entry of the input JSON object into natural, concise English. Preserve names, facts, and numbers.
            If an entry has two speaker lines starting with a hyphen, preserve both lines and their speaker hyphens.
            Return ONLY a valid JSON object with the exact same string keys "1" through "\(requestCues.count)", strictly 1-to-1 with no shifting, merging, or extra text.
            """
            : translate
            ? """
            你是一名专业影视字幕组翻译。请结合视频主题与前文语境，先识别并纠正自动字幕中明显的语音听写错误（同音误听、专有名词拼写偏差、口语简称误识），再将下面 JSON 对象中每条外语字幕意译为地道、自然、简练的简体中文口语，去掉生硬翻译腔，保留数字与原意。不能为了简短省掉目的、条件、否定、人物或物件。采访和口语里的纯填充词、无意义口吃可以略过。保留有意的强调、犹豫和情绪。
            严格遵守以下两条铁律：
            1. 严格一一对应：每个键 "k" 的值只能翻译原 JSON 中键 "k" 对应的那句话，绝不能跳行、合并、拆分，也绝不能把下一条的内容提前挪到上一条。
            2. 字幕使用简洁自然的简体中文口语。上下文只用来判断指代、术语和句法。原文是半句时，只译本条已经说出的信息；不得提前翻译参考段落中才出现的动作、对象或判断。原文已出现的同一产品名称请保持一致。停顿用空格，问号、感叹号、引号可保留。仅当原条目有两行且每行带说话人短横杠时，译文也用两行短横杠分别标记，保持说话顺序。其余条目禁止添加行首横杠或换行。\(glossaryBlock)
            \(SubtitleStyleStandard.translationGuidance)
            只输出一个合法 JSON 对象，键必须与输入完全一致（"1" 到 "\(requestCues.count)"），不要输出 Markdown 代码块或任何解释。
            """
            : """
            你是一名专业影视字幕校对。逐条检查下面 JSON 对象中的字幕，修正错别字、确定的听写错误、标点与大小写，原语种与原意照留，正确的条目照原样返回。
            只输出一个合法 JSON 对象，键必须与输入完全一致（"1" 到 "\(requestCues.count)"），严格一一对应，不要输出任何解释。
            """
        var payload: [String: Any] = ["model": config.model]
        let timeout: TimeInterval = shortReview ? 8 : (isHunyuan ? 420 : (config.usesLocalEndpoint ? 180 : 90))
        var req = URLRequest(url: url, timeoutInterval: timeout)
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
            if isHunyuan {
                // A matched glossary already carries the useful title clue. Keep
                // uploader names and title copy out of this utterance's prompt.
                let titleContext = glossaryBlock.contains("=") ? "" : title
                let background = [titleContext, prevContext.last ?? "", nextContext.first ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                let target = toEnglish ? "英语" : "简体中文"
                let revision = revising ? "\n4、先读懂完整意思，再核对每个动作、人物和否定出现的位置；用简短口语表达。" : ""
                let prompt = """
                〖背景信息（仅供理解，不翻译）〗
                \(background)
                〖待翻译文本〗
                \(numberedJSON)
                〖翻译任务〗
                1、将 JSON 的值翻译成简短自然的\(target)字幕，只输出对应的 JSON，保留全部键名。
                2、逐键读取待翻译文本。即使本条是半句，也只译这一键说出的话。背景只用于理解指代和术语，不能把背景或其他键的对白写进本条。保留否定、数字、人物及有意义的重复。
                3、保留双人对白的换行；其余值为一行纯文本。单独出现的称呼可保留原名或音译；不要凭空加“歌名”“片名”等标签。交易中只说了数字时，先用上下文判断计价单位，证据不足就保留数字，不加量词。不加解释、标记或控制字符。\(glossaryBlock)\(revision)\(guidance)
                """
                // The Ollama template inferred from some Hy-MT imports drops the user message.
                // Use the official single-turn template and the native Generate API.
                payload = hunyuanPayload(model: config.model, prompt: prompt, count: requestCues.count)
            } else if plainWholePhrase {
                payload["think"] = false
                payload["stream"] = false
                payload["options"] = ["temperature": 0, "num_predict": 220]
                payload["messages"] = [
                    ["role": "system", "content": "你是忠实的英语到简体中文翻译。不是摘要。把原话全部译完，尤其不可漏掉末尾转折、否定、条件和最后一句。只输出中文译文，不解释。\(guidance)\(glossaryBlock)"],
                    ["role": "user", "content": requestCues[0]],
                ]
            } else if isNativeQwen {
                payload["think"] = false
                payload["stream"] = false
                payload["format"] = numberedSubtitleSchema(count: requestCues.count)
                let concise = englishFragments && !toEnglish && !shortReview && !wholePhrase
                // Preserve the full item and context labels. A short instruction alone can
                // shift relative clauses by one key even with schema-constrained JSON.
                let instructions = "将编号字幕逐条翻成自然简练的简体中文，每项必须有中文。保留人名、术语、数量、否定和条件。逐键对齐，原文是半句就只译半句，禁止把下条信息提前，禁止补全句子或重复邻句。斜杠命令保留原文。上下文只供参考。只返回同键 JSON，每项一行。" + SubtitleStyleStandard.translationGuidance
                payload["options"] = ["temperature": 0.2, "num_predict": max(192, requestCues.count * 100)]
                payload["messages"] = [
                    ["role": "system", "content": concise ? instructions + glossaryBlock : systemPrompt],
                    ["role": "user", "content": userContent],
                ]
            } else {
                payload["temperature"] = 0.2
                applyTranslationOutputOptions(to: &payload, config: config)
                payload["messages"] = [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": userContent],
                ]
            }
        }
        if !isNativeQwen {
            applyLowThinkingOptions(to: &payload, provider: config.provider, model: config.model)
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let session = shortReview ? subtitleReviewSession
            : (config.usesLocalEndpoint ? localTranslationSession : cloudTranslationSession)
        do {
            var data = Data()
            var response: URLResponse?
            // 云端 429 限流或本机 Ollama 瞬时 500 时自动退避重试 1 次
            for attempt in 0..<(shortReview ? 1 : 2) {
                try Task.checkCancellation()
                let (d, r) = try await session.data(for: req)
                data = d
                response = r
                if let http = r as? HTTPURLResponse, !shortReview, attempt == 0,
                   (http.statusCode == 429 && !config.usesLocalEndpoint) || (http.statusCode >= 500 && config.usesLocalEndpoint) {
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
            let responseContent = isHunyuan
                ? (try? JSONDecoder().decode(OllamaGenerateReply.self, from: data))?.response
                : isNativeQwen ? (try? JSONDecoder().decode(OllamaChatReply.self, from: data))?.message.content
                : responseText(data, provider: config.provider)
            guard let content = responseContent,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // A successful HTTP response can contain empty JSON output. Keep this
                // batch repairable without treating the entire service as unavailable.
                return (batch, 0, nil)
            }
            let result: (texts: [String], accepted: Int)
            if plainWholePhrase {
                let line = RollingEnglishPhrases.cleanModelControlSuffix(content, source: requestCues[0])
                guard !line.contains(where: \.isNewline),
                      !line.contains("```"), !line.hasPrefix("{"),
                      line.range(of: #"^(?:翻译|译文|说明)[：:]"#, options: .regularExpression) == nil else {
                    return (batch, 0, nil)
                }
                result = ([line], 1)
            } else {
                result = mergeAIResponse(content, originals: requestCues, bilingual: false)
            }
            guard translate && !toEnglish else { return (result.texts, result.accepted, nil) }
            var accepted = 0
            var offset = 0
            let formatted = zip(batch, requestGroups).map { source, originals -> String in
                let start = offset
                offset += originals.count
                let translations = Array(result.texts[start..<offset])
                let chinese = zip(translations, originals).compactMap { line, original -> String? in
                    if let literal = subtitleWithoutModel(original) { return literal }
                    if line == original { return isProperNounList(original) ? original : nil }
                    let content = originals.count == 2
                        ? line.replacingOccurrences(of: #"^\s*[-–—－]\s*(?=\p{L})"#, with: "", options: .regularExpression)
                        : line
                    let commands = SubtitleReviewEvidence.restoreCommand(sanitizeChineseSubtitleLine(content), source: original)
                    let normalized = SubtitleComparison.restoreDirection(commands, source: original)
                    let sanitized = plainWholePhrase
                        ? RollingEnglishPhrases.cleanModelControlSuffix(normalized, source: original)
                        : normalized
                    return isPlausibleChineseTranslation(sanitized, source: original) ? sanitized : nil
                }
                guard chinese.count == originals.count else { return source }
                let top = chinese.count == 2 ? chinese.map { "-" + $0 }.joined(separator: "\n") : chinese[0]
                accepted += 1
                return bilingual ? "\(top)\n\(source)" : top
            }
            return (formatted, accepted, nil)
        } catch let error as URLError where error.code == .timedOut {
            return (batch, 0, L("AI 字幕服务响应超时"))
        } catch {
            return (batch, 0, L("连不上 AI 字幕服务，请检查网络"))
        }
    }

    private static func usesHunyuanTemplate(_ config: SubtitlePolishConfig, model: String) -> Bool {
        config.usesLocalEndpoint && model.lowercased().contains("/hy-mt")
    }

    private static func ollamaGenerateEndpoint(_ base: String) -> String {
        ollamaNativeEndpoint(base, path: "/api/generate")
    }

    private static func ollamaNativeEndpoint(_ base: String, path: String) -> String {
        (base.hasSuffix("/v1") ? String(base.dropLast(3)) : base) + path
    }

    private static func hunyuanPayload(model: String, prompt: String, count: Int) -> [String: Any] {
        let start = "<｜hy_begin▁of▁sentence｜><｜hy_User｜>"
        let end = "<｜hy_Assistant｜>"
        let sanitized = prompt.replacingOccurrences(of: #"<｜hy_[^｜]*｜>"#, with: "", options: .regularExpression)
        return [
            "model": model, "prompt": start + sanitized + end, "raw": true, "stream": false,
            "options": ["temperature": 0, "num_predict": min(4096, max(192, count * 100))],
            "format": numberedSubtitleSchema(count: count),
        ]
    }

    private struct OllamaChatReply: Decodable {
        struct Message: Decodable {
            let content: String
        }
        let message: Message
    }

    private struct OllamaGenerateReply: Decodable {
        let response: String
    }

    private static func numberedSubtitleSchema(count: Int) -> [String: Any] {
        let keys = (0..<count).map { String($0 + 1) }
        return [
            "type": "object", "required": keys, "additionalProperties": false,
            "properties": Dictionary(uniqueKeysWithValues: keys.map { ($0, ["type": "string"]) }),
        ]
    }

    static func applyTranslationOutputOptions(to payload: inout [String: Any], config: SubtitlePolishConfig) {
        let isDeepSeekChat = config.provider == .deepseek && !config.model.lowercased().contains("reasoner")
        if config.usesLocalEndpoint || config.provider == .ollama || isDeepSeekChat {
            payload["response_format"] = ["type": "json_object"]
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
                payload["reasoning_effort"] = "none"
            }
        case .custom:
            break
        }
    }

    /// 设置窗口「测试连接」：同步服务商最新模型列表（去重），并用当前选中模型发一条极短探测请求真正验证可用性。
    static func testAndFetchModels(config: SubtitlePolishConfig, overrideKey: String? = nil) async -> (ok: Bool, models: [String], message: String) {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard config.serviceEndpoint != nil, let modelsURL = URL(string: base + "/models"), modelsURL.host != nil else {
            return (false, [], L("请先填写有效的接口地址"))
        }
        guard !Task.isCancelled else { return (false, [], L("已取消")) }
        let key = config.provider.needsAPIKey
            ? (overrideKey ?? config.forServiceRequest()?.effectiveAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        if key.contains(where: \.isNewline) || (config.provider.needsAPIKey && !config.isKeylessLocal && key.isEmpty) {
            return (false, [], L("请先粘贴 API 密钥"))
        }
        let cfg = URLSessionConfiguration.ephemeral
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = SubtitleOriginGuard.makeSession(cfg)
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
                    if !key.isEmpty && id.contains(key) { continue }
                    if seen.insert(lower).inserted { ids.append(id) }
                }
                sorted = ids.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            case 401: return (false, [], L("服务拒绝了这把密钥（401），请确认密钥有效且已复制完整"))
            case 403: return (false, [], L("没有权限（403），请确认密钥权限或当前代理节点"))
            case 402: return (false, [], L("账户余额不足（402）。请在服务商处检查余额与用量限额。"))
            case 429: return (false, [], L("请求太频繁，稍后再试"))
            case 404: break
            default: return (false, [], String(format: L("%@。请检查服务状态，稍后再试。"), String(localized: "服务返回错误（\(modelsStatus)）")))
            }
        } catch {
            return (false, [], L("连接不上，请检查接口地址和网络"))
        }

        let probeModel = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probeModel.isEmpty else { return (false, sorted, L("服务未提供模型列表。请手动填写模型名称。")) }
        let isHunyuan = usesHunyuanTemplate(config, model: probeModel)
        let probeEndpoint = isHunyuan ? ollamaGenerateEndpoint(base) :
            base + (config.provider == .anthropic ? "/messages" : "/chat/completions")
        guard !probeModel.isEmpty, let chatURL = URL(string: probeEndpoint) else {
            let msg = sorted.isEmpty ? L("连接成功") : String(localized: "连接成功，已同步 \(sorted.count) 个最新模型")
            return (true, sorted, msg)
        }
        var probeReq = URLRequest(url: chatURL, timeoutInterval: isHunyuan ? 420 : (config.usesLocalEndpoint ? 30 : 15))
        probeReq.httpMethod = "POST"
        probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "model": probeModel,
            "max_tokens": 8,
            "messages": [["role": "user", "content": "Reply OK"]],
        ]
        if isHunyuan {
            payload = hunyuanPayload(model: probeModel, prompt: #"只翻译 JSON 的值为简体中文，返回相同的 JSON 结构。{"1":"Good morning."}"#, count: 1)
        }
        if config.provider == .anthropic {
            probeReq.setValue(key, forHTTPHeaderField: "x-api-key")
            probeReq.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            if !key.isEmpty { probeReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            if !isHunyuan { payload["temperature"] = 0 }
        }
        applyLowThinkingOptions(to: &payload, provider: config.provider, model: probeModel)
        probeReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, resp) = try await session.data(for: probeReq)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                if isHunyuan {
                    let reply = try? JSONDecoder().decode(OllamaGenerateReply.self, from: data)
                    let line = reply.flatMap { parseJSONTranslationMap($0.response, expectedCount: 1)?[0] }
                    guard line?.contains(where: \.isCJK) == true else {
                        return (false, sorted, L("模型未返回可用文字。请确认它支持文本对话，或选择其他模型。"))
                    }
                }
                let msg = sorted.isEmpty
                    ? String(localized: "连接成功，模型 \(probeModel) 已验证可用")
                    : String(localized: "连接成功，模型 \(probeModel) 已验证可用（已同步 \(sorted.count) 个模型）")
                return (true, sorted, msg)
            }
            if code == 401 { return (false, sorted, L("服务拒绝了这把密钥（401），请确认密钥有效且已复制完整")) }
            if code == 402 { return (false, sorted, L("账户余额不足（402）。请在服务商处检查余额与用量限额。")) }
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
        chineseEnglish: Bool, srcIsEnglish: Bool, isChineseSource: Bool, glossary: [String], title: String, revising: Bool = false, wholePhrase: Bool = false, plan: SubtitleTranslationPlan? = nil,
        aiTranslator: (@Sendable (_ batch: [String], _ isChineseSource: Bool, _ bilingual: Bool) async -> (texts: [String], succeeded: Bool))?
    ) async -> (texts: [String], accepted: Int, error: String?) {
        guard !Task.isCancelled else { return (texts, 0, L("已取消")) }
        if let aiTranslator {
            let r = await aiTranslator(texts, isChineseSource, bilingual)
            return (r.texts, r.succeeded ? min(r.texts.count, texts.count) : 0, nil)
        }
        if translate {
            let prepared = texts.map(subtitleWithoutModel)
            let remaining = texts.indices.filter { prepared[$0] == nil }
            if remaining.count < texts.count {
                var output = zip(texts, prepared).map { source, literal in
                    guard let literal else { return source }
                    return bilingual && literal != source ? literal + "\n" + source : literal
                }
                guard !remaining.isEmpty else { return (output, output.count, nil) }
                let translated = await translateBatch(
                    texts: remaining.map { texts[$0] }, prev: prev, next: next, config: config,
                    translate: true, bilingual: bilingual, chineseEnglish: chineseEnglish,
                    srcIsEnglish: srcIsEnglish, isChineseSource: isChineseSource, glossary: glossary,
                    title: title, revising: revising, wholePhrase: wholePhrase, plan: plan?.selecting(remaining), aiTranslator: nil
                )
                for (offset, index) in remaining.enumerated() {
                    output[index] = translated.texts[offset]
                }
                return (output, texts.count - remaining.count + translated.accepted, translated.error)
            }
        }
        if chineseEnglish && isChineseSource {
            let english = await callAI(batch: texts, config: config, translate: true, bilingual: false, toEnglish: true,
                                       title: title, prevContext: prev, nextContext: next, revising: revising)
            var accepted = 0
            let output = zip(texts, english.texts).map { source, target in
                guard target != source else { return source }
                accepted += 1
                return source + "\n" + target
            }
            return (output, accepted, english.error)
        }
        if chineseEnglish && !srcIsEnglish {
            async let english = callAI(batch: texts, config: config, translate: true, bilingual: false, toEnglish: true,
                                       title: title, prevContext: prev, nextContext: next, revising: revising)
            async let chinese = callAI(batch: texts, config: config, translate: true, bilingual: false, glossary: glossary,
                                       title: title, prevContext: prev, nextContext: next, revising: revising, plan: plan)
            let (en, zh) = await (english, chinese)
            if zh.accepted == texts.count && en.accepted == texts.count {
                return (zip(zh.texts, en.texts).map { $0 + "\n" + $1 }, texts.count, nil)
            }
            return (texts, 0, en.error ?? zh.error)
        }
        let primary = await callAI(batch: texts, config: config, translate: translate, bilingual: bilingual, glossary: glossary,
                                   englishFragments: srcIsEnglish && texts.allSatisfy { $0.count <= 100 && dialogueLines($0) == nil },
                                   title: title, prevContext: prev, nextContext: next, revising: revising, wholePhrase: wholePhrase, plan: plan)
        guard translate, !revising, primary.error == nil, primary.accepted < texts.count else { return primary }

        // Retry only missing entries in their original neighborhood. Keep translations that
        // already passed validation, including the good half of a partly successful batch.
        var repaired = primary.texts
        var accepted = primary.accepted
        for index in texts.indices where repaired[index] == texts[index] {
            guard !Task.isCancelled else { break }
            let before = Array((prev + texts[..<index]).suffix(2))
            let retry = await callAI(batch: [texts[index]], config: config, translate: true, bilingual: bilingual,
                                     glossary: glossary, englishFragments: srcIsEnglish && dialogueLines(texts[index]) == nil, title: title, prevContext: before, revising: true, wholePhrase: wholePhrase, plan: plan?.selecting([index]))
            if retry.accepted == 1, let fixed = retry.texts.first, fixed != texts[index] {
                repaired[index] = fixed
                accepted += 1
            }
            if retry.error != nil { break }
        }
        return (repaired, accepted, nil)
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
        \(SubtitleStyleStandard.translationGuidance)\(glossaryBlock)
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
                    let session = SubtitleOriginGuard.makeSession(cfg)
                    defer { session.finishTasksAndInvalidate() }
                    guard !Task.isCancelled, let (data, response) = try? await session.data(for: req),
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
        准确的条目原样返回当前译文；有误的直接给出修正后的译文。\(SubtitleStyleStandard.translationGuidance)\(glossaryBlock)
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
        let session = SubtitleOriginGuard.makeSession(cfg)
        defer { session.finishTasksAndInvalidate() }
        guard !Task.isCancelled, let (data, response) = try? await session.data(for: req),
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
    struct ProcessingResult: Sendable {
        enum Status: String, Codable, Sendable { case success, warning, skipped }
        let message: String
        let status: Status
        let translated: Bool
        let outputURL: URL?
        var playsTranslationSound: Bool { status == .success && translated }

        init(_ message: String, _ status: Status, translated: Bool = false, outputURL: URL? = nil) {
            self.message = message
            self.status = status
            self.translated = translated
            self.outputURL = outputURL
        }
    }

    static func isLongLocalTranslation(for video: URL) async -> Bool {
        let backup = findBackup(for: video)
        if let url = backup?.backup ?? findSubtitle(for: video, preferForeign: true),
           let contents = try? String(contentsOf: url, encoding: .utf8) {
            let ext = (backup?.original ?? url).pathExtension.lowercased()
            let cues = ext == "ass" ? parseASSPlainText(contents) : parse(contents)
            if !cues.isEmpty {
                return cues.count >= 300 || cues.reduce(0) { $0 + $1.text.utf8.count } >= 24_000
            }
        }
        let duration = try? await AVURLAsset(url: video).load(.duration)
        return (duration?.seconds ?? 0) >= 20 * 60
    }

    static func parseChineseSubtitleTrack(_ content: String, fileExtension: String) -> [Cue] {
        guard fileExtension == "ass" else { return parse(content, preferChineseInBilingual: true) }

        var cues = parseASSPlainText(content)
        let pairs = cues.indices.filter { index in
            let lines = cues[index].text.components(separatedBy: "\n")
            return lines.count == 2 && isChineseContent([Cue(startMs: 0, endMs: 0, text: lines[0])])
                && !lines[1].contains(where: \.isCJK)
                && lines[1].contains(where: { $0.isASCII && $0.isLetter })
        }
        if pairs.count >= 2 && pairs.count * 2 >= cues.count {
            for index in pairs {
                cues[index].text = cues[index].text.components(separatedBy: "\n")[0]
            }
        }
        return cues
    }

    /// Reuse a local Chinese track only if its cue boundaries align throughout
    /// the video. Retimed or differently cut editions go through normal translation.
    static func alignedChineseSubtitle(_ chinese: [Cue], with source: [Cue]) -> [Cue]? {
        guard source.count >= 3, chinese.count == source.count, isChineseContent(chinese) else { return nil }
        var matched: [Cue] = []
        var chineseLines = 0
        for (foreign, target) in zip(source, chinese) {
            guard abs(foreign.startMs - target.startMs) <= 120,
                  abs(foreign.endMs - target.endMs) <= 120,
                  (dialogueLines(foreign.text) != nil) == (dialogueLines(target.text) != nil)
            else { return nil }
            if target.text.contains(where: \.isCJK) {
                chineseLines += 1
                guard isPlausibleChineseTranslation(target.text, source: foreign.text) else { return nil }
            } else {
                guard subtitleWithoutModel(foreign.text) == target.text else { return nil }
            }
            // Catch an obvious edition/translation mismatch when both tracks show a
            // standalone explicit amount or identifier. Leave ambiguous prose alone.
            if let original = subtitleWithoutModel(foreign.text),
               let displayed = subtitleWithoutModel(target.text) {
                let lhs = original.filter(\.isNumber)
                let rhs = displayed.filter(\.isNumber)
                guard lhs.isEmpty || rhs.isEmpty || lhs == rhs else { return nil }
            }
            var cue = foreign
            cue.text = target.text
            cue.secondaryText = target.text == foreign.text ? nil : foreign.text
            matched.append(cue)
        }
        guard chineseLines * 100 >= source.count * 75 else { return nil }
        return matched
    }

    typealias SubtitleReviewer = @Sendable (_ source: String, _ contextBefore: [String], _ contextAfter: [String],
                                           _ config: SubtitlePolishConfig) async -> String?

    private static func requestSubtitleReview(_ source: String, _ before: [String], _ after: [String],
                                              _ config: SubtitlePolishConfig) async -> String? {
        let result = await callAI(batch: [source], config: config, translate: true, bilingual: false,
                                  prevContext: before, nextContext: after, revising: true, shortReview: true)
        return result.accepted == 1 ? result.texts.first : nil
    }

    private static func validatedSubtitleReview(_ candidate: String, for source: String) -> String? {
        let originals = dialogueLines(source) ?? [source]
        let lines = candidate.components(separatedBy: "\n")
        guard lines.count == originals.count else { return nil }
        let cleaned = zip(lines, originals).compactMap { line, original -> String? in
            let body = line.replacingOccurrences(of: #"^\s*[-–—－]\s*"#, with: "", options: .regularExpression)
            let chinese = sanitizeChineseSubtitleLine(body)
            guard isPlausibleChineseTranslation(chinese, source: original),
                  !chinese.contains("\n"),
                  subtitleNumberTokens(chinese).sorted() == subtitleNumberTokens(original).sorted() else { return nil }
            return chinese
        }
        guard cleaned.count == originals.count else { return nil }
        return originals.count == 2 ? cleaned.map { "-" + $0 }.joined(separator: "\n") : cleaned[0]
    }

    private struct TranslationCheckpoint: Codable {
        let fingerprint: String
        var completed: [Int: [String]] = [:]
        var glossary: [String]?
        var reviewedSubtitles: [Int: String]?

        static func url(for video: URL) -> URL? {
            let fm = FileManager.default
            guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
            let directory = caches.appendingPathComponent("io.github.chenmozhe008.shandian/SubtitleTranslation", isDirectory: true)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let pathID = hash(video.standardizedFileURL.path)
            return directory.appendingPathComponent(pathID + ".json")
        }

        static func hash(_ string: String) -> String {
            SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        static func load(from url: URL?, fingerprint: String) -> Self {
            if let url, let data = try? Data(contentsOf: url),
               let saved = try? JSONDecoder().decode(Self.self, from: data), saved.fingerprint == fingerprint {
                return saved
            }
            return Self(fingerprint: fingerprint)
        }

        func save(to url: URL?) {
            guard let url, let data = try? JSONEncoder().encode(self) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func process(
        videoURL: URL,
        config: SubtitlePolishConfig = .current,
        mode: SubtitleMode,
        chineseEnglish: Bool = false,
        translateChineseSource: Bool = false,
        preservePreviousTranslation: Bool = false,
        generatedEnglish: GeneratedEnglish? = nil,
        movieSubtitleLookup: MovieSubtitleLookup = .live,
        reuseOnlineChineseWithOriginal: Bool = false,
        subtitleReviewer: SubtitleReviewer? = nil,
        aiTranslator: (@Sendable (_ batch: [String], _ isChineseSource: Bool, _ bilingual: Bool) async -> (texts: [String], succeeded: Bool))? = nil,
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) async -> ProcessingResult? {
        guard !Task.isCancelled else { return nil }
        let path = videoURL.standardizedFileURL.path
        guard activeVideos.withLock({ $0.insert(path).inserted }) else { return ProcessingResult(L("此视频的字幕正在处理"), .skipped) }
        defer { activeVideos.withLock { _ = $0.remove(path) } }
        let fm = FileManager.default
        let dir = videoURL.deletingLastPathComponent()
        let videoStem = videoURL.deletingPathExtension().lastPathComponent

        guard !sharesSubtitleName(videoURL) else { return ProcessingResult(nameConflictMessage, .warning) }
        let existingBackup = findBackup(for: videoURL)
        guard let subURL = existingBackup?.original ?? findSubtitle(for: videoURL, preferForeign: mode == .translate) else { return nil }
        if preservePreviousTranslation {
            let prefix = videoStem.lowercased() + "."
            let originalName = subURL.lastPathComponent.lowercased()
            if originalName.hasPrefix(prefix), isBilingualTail(String(originalName.dropFirst(prefix.count))) {
                return ProcessingResult(L("未找到原字幕，未重新翻译；上一版字幕未改动。"), .warning)
            }
        }
        let bakURL = existingBackup?.backup ?? backupURL(for: subURL)
        // 重复润色始终从原字幕备份开始
        guard existingBackup != nil || !fm.fileExists(atPath: bakURL.path) else { return nil }
        let sourceURL = existingBackup?.backup ?? subURL
        guard let rawContent = try? String(contentsOf: sourceURL, encoding: .utf8), !rawContent.isEmpty else { return nil }
        let parsedCues = subURL.pathExtension.lowercased() == "ass"
            ? parseASSPlainText(rawContent)
            : parse(rawContent)
        guard !parsedCues.isEmpty else { return nil }
        if chineseEnglish && detectLanguage(subtitleURL: subURL, videoURL: videoURL, cues: parsedCues) == "zh" {
            return ProcessingResult(L("识别到中文原声，已跳过双语字幕。"), .skipped)
        }

        // 备份必须先写成功，绝不在备份失败的情况下覆盖或移除原字幕
        guard !Task.isCancelled else { return nil }
        if existingBackup == nil {
            do { try Data(contentsOf: subURL).write(to: bakURL, options: .withoutOverwriting) }
            catch { return nil }
        }

        func archiveCompletedBilingual(_ output: URL?) {
            guard existingBackup == nil, let output else { return }
            generatedEnglish?.archive(video: videoURL, input: subURL, backup: bakURL, output: output)
        }
        var outputs = SubtitleOutputs(backup: bakURL)
        if preservePreviousTranslation, let current = editingSRTSource(for: videoURL), !outputs.owns(current) {
            return ProcessingResult(L("现有字幕已编辑或不由闪电管理，未替换。"), .warning)
        }
        // 翻译跟随清理后的原文时间轴，单条过长时只换显示行。
        let isRolling = subURL.pathExtension.lowercased() == "vtt"
            && rawContent.range(of: #"<\d{2}:\d{2}(?::\d{2})?\.\d{3}>"#, options: .regularExpression) != nil
        let inputCues = mode == .translate
            ? prepareTranslationCues(parsedCues, resolveRollingOverlap: subURL.pathExtension.lowercased() != "ass")
            : parsedCues
        if mode == .translate, inputCues.isEmpty {
            return ProcessingResult(L("未发现需要翻译的对白，已保留原字幕"), .skipped)
        }
        var cleanedCues = mode == .translate && !isRolling
            ? inputCues
            : cleanRollingSubtitles(inputCues, mergeFragments: mode != .translate)
        if mode == .translate,
           let duration = try? await AVURLAsset(url: videoURL).load(.duration).seconds,
           duration.isFinite, duration > 0, duration < Double(Int.max / 1000) {
            let endMs = Int(duration * 1000)
            cleanedCues = cleanedCues.compactMap { cue in
                guard cue.startMs < endMs else { return nil }
                var bounded = cue
                bounded.endMs = min(endMs, cue.endMs)
                return bounded
            }
        }
        guard !cleanedCues.isEmpty else { return nil }
        let srcLang = detectLanguage(subtitleURL: subURL, videoURL: videoURL, cues: cleanedCues)
        let rollingEnglish = mode == .translate && srcLang == "en"
            && subURL.pathExtension.lowercased() != "ass"
            ? RollingEnglishPhrases.join(cleanedCues, original: parsedCues)
            : (cues: cleanedCues, didJoin: false)
        if rollingEnglish.didJoin {
            let words: [RollingSubtitlePlayback.Word]
            if let timingTools = SubtitleTranscriber.configuredTools, aiTranslator == nil {
                words = await RollingSubtitlePlayback.audioWords(for: videoURL, tools: timingTools,
                    durationMs: cleanedCues.last?.endMs ?? 0)
            } else {
                words = []
            }
            if Task.isCancelled { return nil }
            cleanedCues = RollingSubtitlePlayback.timed(rollingEnglish.cues, original: cleanedCues, audio: words)
        }
        let isChineseSource = (srcLang == "zh")
        let cleanedSourceURL = srcLang.map { dir.appendingPathComponent("\(videoStem).\($0).srt") }
            ?? dir.appendingPathComponent("\(videoStem).srt")

        let addEnglishToChinese = translateChineseSource && isChineseSource
        let effectiveChineseEnglish = chineseEnglish || addEnglishToChinese
        let translate = mode == .translate && (!isChineseSource || addEnglishToChinese)
        let checkedMovie = reuseOnlineChineseWithOriginal && MovieSubtitleLookup.Release(videoURL.lastPathComponent) != nil
        if checkedMovie && mode == .original && !isChineseSource,
           let embedded = exportEmbeddedSimplifiedSubtitle(for: videoURL) {
            return ProcessingResult(L("已使用已有中文字幕"), .success, outputURL: embedded)
        }
        if translate, !preservePreviousTranslation, !isChineseSource, aiTranslator == nil, let srcLang {
            // A user-exported embedded Chinese sidecar is a local candidate,
            // not permission to skip alignment for bilingual output.
            var locals = ["zh-Hans", "zh", "zh-CN", "embedded.zh-Hans"].map {
                dir.appendingPathComponent("\(videoStem).\($0).srt")
            }
            var inspected = Set<URL>()
            while true {
                // Probe only once, after existing sidecars have failed, and only
                // for a checked movie, not every web video.
                let local: URL
                if !locals.isEmpty {
                    local = locals.removeFirst()
                } else if checkedMovie, !inspected.contains(videoURL) {
                    inspected.insert(videoURL)
                    guard let embedded = exportEmbeddedSimplifiedSubtitle(for: videoURL) else { break }
                    local = embedded
                } else { break }
                guard inspected.insert(local).inserted,
                      local != subURL, isRegularSubtitle(local), !outputs.owns(local),
                      let content = try? String(contentsOf: local, encoding: .utf8),
                      let paired = alignedChineseSubtitle(parse(content, preferChineseInBilingual: true), with: cleanedCues)
                else { continue }
                var artifact: URL?
                if config.bilingual || effectiveChineseEnglish {
                    let destination = dir.appendingPathComponent("\(videoStem).zh-\(srcLang).ass")
                    let width = await subtitlePresentationWidth(for: videoURL)
                    let data = Data(renderASS(paired, bilingual: true, allowCombinedText: false,
                                              presentationWidth: width).utf8)
                    do {
                        guard !Task.isCancelled else { return nil }
                        artifact = try outputs.write(data, to: destination, source: subURL, preserveSource: true)
                    } catch {
                        break
                    }
                }
                archiveCompletedBilingual(artifact)
                return ProcessingResult(L("已使用已有中文字幕"), .success, outputURL: artifact)
            }
        }
        let reuseChineseOnly = mode == .original && reuseOnlineChineseWithOriginal && !isChineseSource
        if !Task.isCancelled, (translate || reuseChineseOnly), !preservePreviousTranslation, !isChineseSource, let srcLang, !isRolling,
           let paired = await movieSubtitleLookup.matchedChinese(for: videoURL, source: cleanedCues),
           !Task.isCancelled {
            let bilingual = translate && (config.bilingual || effectiveChineseEnglish)
            let destination = dir.appendingPathComponent(
                bilingual ? "\(videoStem).zh-\(srcLang).ass" : "\(videoStem).zh.srt"
            )
            let result: String
            if bilingual {
                let width = await subtitlePresentationWidth(for: videoURL)
                result = renderASS(paired, bilingual: true, allowCombinedText: false, presentationWidth: width)
            } else {
                result = renderSRT(paired)
            }
            guard !Task.isCancelled else { return nil }
            if let artifact = try? outputs.write(Data(result.utf8), to: destination, source: subURL, preserveSource: true) {
                archiveCompletedBilingual(artifact)
                return ProcessingResult(L("已使用已有中文字幕"), .success, outputURL: artifact)
            }
        }
        guard !Task.isCancelled else { return nil }
        if mode == .original && reuseOnlineChineseWithOriginal && !config.autoCleanStructure {
            return ProcessingResult(L("已保留原字幕"), .success, outputURL: subURL)
        }
        let canRunAI = mode.isAI && (aiTranslator != nil || config.isConfiguredForAI)
        if !canRunAI {
            if mode.isAI && (config.canRequestKey || config.skippedOnline) {
                return ProcessingResult(SubtitlePolishConfig.permissionHint, .warning)
            }
            if mode == .translate {
                return ProcessingResult(L("AI 字幕服务尚未配置，已保留原文"), .warning)
            }
            do {
                guard !Task.isCancelled else { return nil }
                try outputs.write(Data(renderSRT(cleanedCues).utf8), to: cleanedSourceURL, source: subURL)
                if subURL.standardizedFileURL != cleanedSourceURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
                return mode.isAI
                    ? ProcessingResult(L("AI 字幕服务尚未配置，已保留原文"), .warning)
                    : ProcessingResult(L("已自动修整字幕结构"), .success)
            } catch {
                return nil
            }
        }

        // Only an explicitly selected, current session may make a translation request.
        guard !Task.isCancelled else { return nil }
        guard let config = aiTranslator == nil ? config.forServiceRequest() : config else {
            return ProcessingResult(SubtitlePolishConfig.permissionHint, .warning)
        }
        let effectiveBilingual = translate && (config.bilingual || effectiveChineseEnglish)
        let isLocal = config.usesLocalEndpoint
        var aiCuesAccepted = 0
        var serviceError: String?
        let width = translate ? await subtitlePresentationWidth(for: videoURL) : 1920
        let genre = (config.genre ?? .automatic).resolved(title: videoURL.lastPathComponent, sources: cleanedCues.map(\.text))
        if translate, config.autoCleanStructure, srcLang == "en", genre != .dialogue,
           !rollingEnglish.didJoin, ["srt", "vtt"].contains(subURL.pathExtension.lowercased()),
           zip(parsedCues, parsedCues.dropFirst()).allSatisfy({ $0.endMs <= $1.startMs }) {
            cleanedCues = await SubtitleShotCheck.group(cleanedCues, width: width, video: videoURL, detailed: config.detailed)
        }
        guard !Task.isCancelled else { return nil }
        let plan = SubtitleTranslationPlan(genre: genre, width: width, cues: cleanedCues)
        let sourceTexts = cleanedCues.map(\.text)
        let titleSpelling = translate && srcLang == "en" && aiTranslator == nil
            ? SubtitleTerminology.titleSpelling(title: videoStem, cues: sourceTexts) : nil
        let verifyPublicTerms = translate && srcLang == "en" && aiTranslator == nil
            && config.verifiesPublicSubtitleTerms == true
        // 短英文片段按场景分批，长对白沿用小批次。
        let translateCueIndividually = rollingEnglish.didJoin || (translate && aiTranslator == nil
            && usesHunyuanTemplate(config, model: config.model)
            && config.model.lowercased().contains("/hy-mt3-1.8b"))
        let shortQwen = translate && srcLang == "en" && config.provider == .ollama
            && config.model.lowercased().contains("qwen3")
            && sourceTexts.allSatisfy { $0.count <= 100 && dialogueLines($0) == nil }
        let effectiveBatchSize = (isLocal && aiTranslator == nil) ? (shortQwen ? 6 : 5) : batchSize
        // 云端最多 6 批并行；本机模型和测试注入保持串行。
        let concurrency = (aiTranslator != nil || isLocal) ? 1 : 6
        let srcIsEnglish = srcLang == "en"
        var deepSeekConfig = SubtitlePolishConfig()
        deepSeekConfig.aiEnabled = true
        deepSeekConfig.apiKeys[SubtitlePolishConfig.Provider.deepseek.rawValue] =
            config.apiKeys[SubtitlePolishConfig.Provider.deepseek.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mayReviewWithDeepSeek = !preservePreviousTranslation && translate && srcIsEnglish && isLocal
            && config.allowsDeepSeekSubtitleReview == true && deepSeekConfig.isConfiguredForAI
        // This model can shift complete lines between keys in a batch. Keep
        // adjacent dialogue as context while requesting only the current cue.
        let sceneRanges = translateCueIndividually ? cleanedCues.indices.map { $0..<($0 + 1) }
            : buildSceneBatches(cues: cleanedCues, targetSize: effectiveBatchSize)
        let ranges: [Range<Int>] = translate ? sceneRanges.flatMap { range -> [Range<Int>] in
            var result: [Range<Int>] = []
            var start = range.lowerBound
            for index in range where dialogueLines(sourceTexts[index]) != nil {
                if start < index { result.append(start..<index) }
                result.append(index..<(index + 1))
                start = index + 1
            }
            if start < range.upperBound { result.append(start..<range.upperBound) }
            return result
        } : sceneRanges

        func forwardContext(after range: Range<Int>) -> [String] {
            if rollingEnglish.didJoin { return [] }
            let next = sourceTexts[range.upperBound..<min(sourceTexts.count, range.upperBound + 3)]
            // Don't disclose a later speaker change to the previous block: small
            // models otherwise sometimes translate the new cue before its time.
            return translate ? Array(next.prefix { dialogueLines($0) == nil }) : Array(next)
        }
        let checkpointURL = translate && aiTranslator == nil ? TranslationCheckpoint.url(for: videoURL) : nil
        let checkpointVersion: String
        if rollingEnglish.didJoin {
            checkpointVersion = "subtitle-translation-v8-rolling-playback"
        } else if translateCueIndividually {
            checkpointVersion = "subtitle-translation-v4"
        } else if config.provider == .ollama && config.model.lowercased().contains("qwen3") {
            checkpointVersion = "subtitle-translation-v5-qwen-native"
        } else {
            checkpointVersion = "subtitle-translation-v3"
        }
        let checkpointIdentity = [
            checkpointVersion, "timed-v12", genre.rawValue, String(config.detailed), String(plan.lineTarget),
            config.provider.rawValue, config.effectiveBaseURL, config.model,
            srcLang ?? "", String(effectiveBilingual), String(effectiveChineseEnglish),
            TranslationCheckpoint.hash(rawContent),
            cleanedCues.map { "\($0.startMs):\($0.endMs)" }.joined(separator: ","),
            ranges.map { "\($0.lowerBound):\($0.upperBound)" }.joined(separator: ","),
        ].joined(separator: "\n") + (titleSpelling.map { "\n" + $0.glossaryLine } ?? "")
            + (verifyPublicTerms ? "\nwikipedia-terminology-v1" : "")
        var checkpoint = TranslationCheckpoint.load(from: checkpointURL, fingerprint: TranslationCheckpoint.hash(checkpointIdentity))
        var batchTexts = [[String]?](repeating: nil, count: ranges.count)
        for (batchIndex, texts) in checkpoint.completed where ranges.indices.contains(batchIndex) {
            guard texts.count == ranges[batchIndex].count else { continue }
            batchTexts[batchIndex] = texts
            aiCuesAccepted += texts.count
        }
        let pending = ranges.indices.filter { batchTexts[$0] == nil }
        let glossary: [String]
        if let saved = checkpoint.glossary {
            glossary = saved
        } else if translate && !isChineseSource && aiTranslator == nil {
            guard !Task.isCancelled else { return nil }
            let candidates = isLocal || verifyPublicTerms ? extractCandidateEntities(from: cleanedCues) : []
            async let publicReferences = verifyPublicTerms ? SubtitleTerminology.lookup(candidates) : []
            let coreTerms: [String]
            if isLocal {
                coreTerms = candidates
            } else if cleanedCues.count >= 45 && config.detailed {
                coreTerms = await extractGlossary(title: videoStem, cues: cleanedCues, config: config)
            } else {
                coreTerms = []
            }
            let references = await publicReferences
            guard !Task.isCancelled else { return nil }
            let preferred = (titleSpelling.map { [$0.glossaryLine] } ?? []) + references.map(\.glossaryLine) + genre.terms(for: sourceTexts)
            var seen = Set<String>()
            glossary = (preferred + coreTerms).filter { line in
                let key = line.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces).lowercased()
                return !key.isEmpty && seen.insert(key).inserted
            }
            if !glossary.isEmpty && (!isLocal || verifyPublicTerms || titleSpelling != nil) {
                checkpoint.glossary = glossary
                checkpoint.save(to: checkpointURL)
            }
        } else {
            glossary = []
        }
        await withTaskGroup(of: (Int, [String], Int, String?).self) { group in
            var next = 0
            var completed = aiCuesAccepted
            var stopped = false
            if completed > 0 { progress?(min(cleanedCues.count - 1, completed), cleanedCues.count) }
            func enqueue(_ i: Int) {
                let range = ranges[i]
                let texts = Array(sourceTexts[range])
                let prev = rollingEnglish.didJoin ? [] : Array(sourceTexts[max(0, range.lowerBound - 3)..<range.lowerBound])
                let nextCtx = forwardContext(after: range)
                group.addTask {
                    let r = await translateBatch(texts: texts, prev: prev, next: nextCtx, config: config, translate: translate,
                                                 bilingual: effectiveBilingual, chineseEnglish: effectiveChineseEnglish,
                                                 srcIsEnglish: srcIsEnglish, isChineseSource: isChineseSource,
                                                 glossary: glossary, title: videoStem, wholePhrase: rollingEnglish.didJoin, plan: plan.selecting(range), aiTranslator: aiTranslator)
                    return (i, r.texts, r.accepted, r.error)
                }
            }
            while next < min(concurrency, pending.count) { enqueue(pending[next]); next += 1 }
            let willSelectivePolish = translate && aiTranslator == nil
            while let (i, texts, accepted, error) = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); break }
                batchTexts[i] = texts
                aiCuesAccepted += accepted
                completed += ranges[i].count
                if checkpointURL != nil, error == nil, accepted == ranges[i].count {
                    checkpoint.completed[i] = texts
                    checkpoint.save(to: checkpointURL)
                }
                if let error {
                    if serviceError == nil { serviceError = error }
                    stopped = true
                } else if completed < cleanedCues.count || willSelectivePolish {
                    let mapped = willSelectivePolish ? max(1, Int(Double(completed) * 0.88)) : completed
                    progress?(min(cleanedCues.count - 1, mapped), cleanedCues.count)
                }
                if !stopped && !Task.isCancelled && next < pending.count {
                    enqueue(pending[next])
                    next += 1
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        var updated: [Cue] = []
        for (i, range) in ranges.enumerated() {
            let texts = batchTexts[i] ?? []
            for (k, index) in range.enumerated() {
                var cue = cleanedCues[index]
                if k < texts.count { cue.text = texts[k] }
                updated.append(cue)
            }
        }

        let durationsMs = cleanedCues.map { $0.endMs - $0.startMs }
        if translate && aiTranslator == nil && serviceError == nil && aiCuesAccepted > 0 {
            let detailed = config.detailed
            let budget = isLocal ? min(8, max(3, cleanedCues.count / 75)) : min(90, max(3, cleanedCues.count / 10))
            let problematic = findProblematicTranslationIndices(
                sources: sourceTexts, translations: updated.map(\.text), bilingual: effectiveBilingual,
                limit: detailed ? budget : max(1, budget / 2), durationsMs: durationsMs,
                minimumSeverity: detailed ? (isLocal ? 4 : 1) : 6, lineTarget: plan.lineTarget
            )
            // Only request the affected cue, with read-only context. Apply in severity order,
            // independent of response order. Do not send more requests than the original batch budget.
            let requests = problematic.map { index in
                let prev = rollingEnglish.didJoin ? [] : Array(sourceTexts[max(0, index - 2)..<index])
                return (index, prev, forwardContext(after: index..<(index+1)))
            }
            let fixes = await withTaskGroup(of: (Int, String?).self, returning: [Int: String].self) { group in
                func submit(_ position: Int) {
                    let (index, prev, next) = requests[position]
                    let source = sourceTexts[index]
                    let hints = SubtitleReviewEvidence.glossary(source: source, previous: prev.last) + glossary
                    group.addTask {
                        guard !Task.isCancelled else { return (index, nil) }
                        let retry = await translateBatch(texts: [source], prev: prev, next: next, config: config,
                            translate: true, bilingual: effectiveBilingual, chineseEnglish: effectiveChineseEnglish,
                            srcIsEnglish: srcIsEnglish, isChineseSource: isChineseSource, glossary: hints,
                            title: videoStem, revising: true, wholePhrase: rollingEnglish.didJoin,
                            plan: plan.selecting([index]), aiTranslator: nil)
                        return (index, retry.error == nil && retry.accepted == 1 ? retry.texts.first : nil)
                    }
                }
                var cursor = 0
                while cursor < min(concurrency, requests.count) { submit(cursor); cursor += 1 }
                var results: [Int: String] = [:]
                while let (index, text) = await group.next() {
                    if Task.isCancelled { group.cancelAll(); break }
                    results[index] = text
                    if cursor < requests.count { submit(cursor); cursor += 1 }
                }
                return results
            }
            for index in problematic {
                guard let fixed = fixes[index], fixed != sourceTexts[index], fixed != updated[index].text else { continue }
                let window = max(0, index - 1)..<min(index + 2, sourceTexts.count)
                var candidates = updated[window].map(\.text)
                let offset = index - window.lowerBound
                let missing = candidates[offset] == sourceTexts[index]
                candidates[offset] = fixed
                let remaining = findProblematicTranslationIndices(
                    sources: Array(sourceTexts[window]), translations: candidates,
                    bilingual: effectiveBilingual, limit: candidates.count, durationsMs: Array(durationsMs[window]),
                    minimumSeverity: missing || isLocal ? 4 : 1, lineTarget: plan.lineTarget
                )
                guard !remaining.contains(offset) else { continue }
                if missing { aiCuesAccepted += 1 }
                updated[index].text = fixed
            }
        }

        if mayReviewWithDeepSeek && serviceError == nil && !Task.isCancelled {
            var reviews = checkpoint.reviewedSubtitles ?? [:]
            let reviewBudget = min(6, max(2, cleanedCues.count / 120))
            let candidates = findProblematicTranslationIndices(
                sources: sourceTexts, translations: updated.map(\.text), bilingual: effectiveBilingual,
                limit: reviewBudget + reviews.count, durationsMs: durationsMs, minimumSeverity: 4
            )
            let pending = candidates.filter { reviews[$0] == nil }.prefix(max(0, reviewBudget - reviews.count))
            let review = subtitleReviewer ?? requestSubtitleReview
            let reviewConfig = deepSeekConfig
            await withTaskGroup(of: (Int, String?).self) { group in
                for index in pending {
                    let source = sourceTexts[index]
                    guard source.count <= 500 else { continue }
                    let before = index > 0 ? [String(sourceTexts[index - 1].prefix(160))] : []
                    let after = index + 1 < sourceTexts.count ? [String(sourceTexts[index + 1].prefix(160))] : []
                    group.addTask {
                        guard !Task.isCancelled else { return (index, nil) }
                        return (index, await review(source, before, after, reviewConfig))
                    }
                }
                for await (index, candidate) in group {
                    if Task.isCancelled { continue }
                    reviews[index] = candidate.flatMap { validatedSubtitleReview($0, for: sourceTexts[index]) } ?? ""
                    checkpoint.reviewedSubtitles = reviews
                    if checkpointURL != nil { checkpoint.save(to: checkpointURL) }
                }
            }
            for index in candidates.sorted() {
                guard let chinese = reviews[index], !chinese.isEmpty else { continue }
                let source = sourceTexts[index]
                let fixed = effectiveBilingual ? chinese + "\n" + source : chinese
                let first = max(0, index - 1)
                let last = min(index + 2, sourceTexts.count)
                var window = updated[first..<last].map(\.text)
                window[index - first] = fixed
                let remaining = findProblematicTranslationIndices(
                    sources: Array(sourceTexts[first..<last]), translations: window, bilingual: effectiveBilingual,
                    limit: window.count, durationsMs: Array(durationsMs[first..<last]), minimumSeverity: 4
                )
                guard !remaining.contains(index - first) else { continue }
                if updated[index].text == source { aiCuesAccepted += 1 }
                updated[index].text = fixed
            }
        }

        if effectiveBilingual {
            for index in updated.indices where updated[index].text != sourceTexts[index] {
                let parts = updated[index].text.components(separatedBy: "\n")
                let topCount = dialogueLines(sourceTexts[index]) == nil ? 1 : 2
                guard parts.count > topCount else { continue }
                updated[index].text = parts.prefix(topCount).joined(separator: "\n")
                updated[index].secondaryText = parts.dropFirst(topCount).joined(separator: "\n")
            }
        }
        if translate && srcLang == "en" {
            SubtitleCueAlignment.repair(&updated, sources: sourceTexts, genre: genre)
        }
        if translate && !effectiveBilingual {
            updated = updated.map { cue in
                var laidOut = cue
                laidOut.text = dialogueLines(cue.text) == nil ? SubtitleStyleStandard.wrapChineseOnly(cue.text) : cue.text
                return laidOut
            }
        }

        if let titleSpelling {
            for index in updated.indices where updated[index].text != sourceTexts[index] {
                updated[index].text = titleSpelling.applying(to: updated[index].text, source: sourceTexts[index])
            }
        }

        guard !Task.isCancelled else { return nil }
        if translate && effectiveBilingual && srcLang == "en" {
            updated = SubtitleMeaningLayout.apply(sources: sourceTexts, to: updated)
        }

        if translate, srcLang == "en", aiCuesAccepted > 0 {
            // Bound local OCR work even when a long video contains repeated links.
            var framesByTime: [Int: [[String]]] = [:]
            for index in updated.indices {
                if updated.indices.contains(index + 1),
                   (0...180).contains(updated[index + 1].startMs - updated[index].endMs),
                   let borrowed = SubtitleSpokenURL.borrowedAddress(source: sourceTexts[index],
                        following: sourceTexts[index + 1], target: updated[index].text, nextTarget: updated[index + 1].text) {
                    let end = updated[index].endMs
                    if framesByTime[end] == nil, framesByTime.count < 3 {
                        framesByTime[end] = await SubtitleSpokenURL.scan(videoURL, endingAt: end)
                    }
                    if let observations = framesByTime[end],
                       let valid = SubtitleSpokenURL.restoreBorrowedAddress(borrowed, target: updated[index].text,
                                     nextTarget: updated[index + 1].text, frames: observations) {
                        updated[index].text = valid.first
                        updated[index + 1].text = valid.second
                        continue
                    }
                }
                guard let candidate = SubtitleSpokenURL.candidate(source: sourceTexts[index], target: updated[index].text) else { continue }
                let end = updated[index].endMs
                if framesByTime[end] == nil, framesByTime.count < 3 {
                    framesByTime[end] = await SubtitleSpokenURL.scan(videoURL, endingAt: end)
                }
                if let observations = framesByTime[end],
                   let verified = SubtitleSpokenURL.apply(updated[index].text, using: candidate, frames: observations) {
                    updated[index].text = verified
                }
            }
        }

        var renderReviewTimes: [Int] = []
        func exportNotice(_ message: String) -> String {
            guard translate, !effectiveChineseEnglish, aiCuesAccepted > 0 else { return message }
            return SubtitleExportCaution.appending(to: message, sources: sourceTexts, cues: updated, renderTimes: renderReviewTimes, details: true)
        }

        let outputTargetURL: URL
        if !translate {
            outputTargetURL = cleanedSourceURL
        } else if effectiveBilingual {
            // 双语字幕只输出带影视字号样式的 .ass，避免文件夹同时出现 .srt 和 .ass 让人不知选哪个
            outputTargetURL = dir.appendingPathComponent("\(videoStem).zh-\(effectiveChineseEnglish ? "en" : srcLang ?? "orig").ass")
        } else {
            outputTargetURL = dir.appendingPathComponent("\(videoStem).zh.srt")
        }

        if preservePreviousTranslation && (!translate || serviceError != nil || aiCuesAccepted != cleanedCues.count) {
            let message = L("重新翻译未完整完成，上一版字幕未改动。")
            return ProcessingResult(serviceError.map { message + " · " + $0 } ?? message, .warning)
        }

        guard !Task.isCancelled else { return nil }
        var actualOutputURL = outputTargetURL
        do {
            if !translate {
                actualOutputURL = try outputs.write(Data(renderSRT(updated).utf8), to: outputTargetURL, source: subURL)
                if subURL.standardizedFileURL != outputTargetURL.standardizedFileURL {
                    try? fm.removeItem(at: subURL)
                }
            } else if aiCuesAccepted > 0 {
                let content: String
                if effectiveBilingual {
                    content = renderASS(updated, bilingual: true, allowCombinedText: false, presentationWidth: width)
                    renderReviewTimes = SubtitleASSAudit.reviewTimes(in: content, expected: updated)
                } else {
                    content = renderSRT(updated)
                }
                guard !Task.isCancelled else { return nil }
                if preservePreviousTranslation {
                    actualOutputURL = try outputs.replaceTranslation(Data(content.utf8), to: outputTargetURL, video: videoURL, source: subURL)
                } else {
                    actualOutputURL = try outputs.write(Data(content.utf8), to: outputTargetURL, source: subURL, preserveSource: true)
                }
            }

            if aiCuesAccepted == cleanedCues.count {
                if translate && effectiveBilingual && serviceError == nil { archiveCompletedBilingual(actualOutputURL) }
                if let checkpointURL { try? fm.removeItem(at: checkpointURL) }
                if effectiveChineseEnglish { return ProcessingResult(L("已生成中英双语字幕"), .success, translated: translate, outputURL: actualOutputURL) }
                if effectiveBilingual { return ProcessingResult(exportNotice(L("已生成双语字幕")), .success, translated: true, outputURL: actualOutputURL) }
                return ProcessingResult(exportNotice(translate ? L("已生成中文字幕") : L("AI 字幕校对完成")),
                                        .success, translated: translate, outputURL: translate ? actualOutputURL : nil)
            }
            let partial = partialCompletionNotice(accepted: aiCuesAccepted, total: cleanedCues.count,
                                                  translate: translate, bilingual: effectiveBilingual,
                                                  chineseEnglish: effectiveChineseEnglish, serviceError: serviceError)
            if partial.clearCheckpoint, let checkpointURL { try? fm.removeItem(at: checkpointURL) }
            return ProcessingResult(exportNotice(partial.message), partial.status,
                                    translated: translate && partial.status == .success,
                                    outputURL: aiCuesAccepted > 0 ? actualOutputURL : nil)
        } catch TranslationReplacementError.unmanagedSubtitle {
            return ProcessingResult(L("现有字幕已编辑或不由闪电管理，未替换。"), .warning)
        } catch {
            return preservePreviousTranslation ? ProcessingResult(L("无法安全归档或替换，请核对当前字幕与字幕历史。"), .warning) : nil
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
                id: SubtitlePolishConfig.Provider.localGeneralModel,
                title: "Qwen3 8B",
                sizeText: "5.2 GB",
                subtitle: "适合日常翻译和较复杂的对白",
                recommended: true
            ),
            PresetModel(
                id: SubtitlePolishConfig.Provider.localFastModel,
                title: "混元 Hy-MT3 1.8B",
                sizeText: "1.3 GB",
                subtitle: "模型小，适合优先考虑速度和空间的短视频",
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

    nonisolated static func fetchInstalledModels() async -> (reachable: Bool, models: [String], sizes: [String: Int64]) {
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
