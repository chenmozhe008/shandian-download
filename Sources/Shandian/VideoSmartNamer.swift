import Foundation

/// 视频下载智能命名（两层设计）：
/// 1. 规则清洗（离线、零耗时、默认开启）：针对 X / 抖音 / 小红书 / 微博等“正文即标题”的平台，
///    去除网址、#标签、全角乱符号与多余空格，按词/句边界截断（绝不腰斩英文单词），统一成「核心内容 - 作者」。
/// 2. 可选 AI 提炼标题：若用户已在设置里配置大模型，对长正文自动提炼 10–22 字的清爽标题「核心内容 - 作者」，
///    失败或未配置时自动无缝回退到第一层规则清洗。
enum VideoSmartNamer {
    private static let postPlatformHosts = [
        "x.com", "twitter.com", "douyin.com", "xiaohongshu.com", "xhslink.com",
        "weibo.com", "instagram.com", "facebook.com", "fb.watch"
    ]

    static func isPostPlatform(_ rawURL: String) -> Bool {
        guard let host = URL(string: rawURL)?.host?.lowercased() else { return false }
        return postPlatformHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// 拆出「作者」与「正文」（适配 yt-dlp 对 X/社媒输出的 `Author - body` 或 `Author：body`）。
    static func splitAuthorAndBody(_ rawTitle: String) -> (author: String?, body: String) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " - ") {
            let author = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !author.isEmpty, author.count <= 32, !body.isEmpty {
                return (author, body)
            }
        }
        return (nil, trimmed)
    }

    /// 第一层：离线规则清洗，输出可直接作文件名的干净标题（不含扩展名），格式为「核心内容 - 作者」。
    static func cleanFileStem(rawTitle: String, url: String) -> String? {
        guard isPostPlatform(url) else { return nil }
        let (author, rawBody) = splitAuthorAndBody(rawTitle)
        var body = rawBody
            .replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:^|\s)#[^\s#]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "＂", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "“", with: "")
            .replacingOccurrences(of: "”", with: "")
            .replacingOccurrences(of: "：", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 优先取第一句完整语义（遇到明显句末标点且前段已有足够内容时收口）
        if let end = firstSentenceEnd(in: body, minChars: 14, maxChars: 48) {
            body = String(body[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            body = smartTruncate(body, limit: 48)
        }

        // 去掉末尾残余的未闭合左括号或孤立标点
        body = body.replacingOccurrences(of: #"[(\[（【《\-—·,:;、，。]+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !body.isEmpty else { return nil }
        let combined = author.map { "\(body) - \($0)" } ?? body
        let sanitized = sanitizeFilename(combined)
        return sanitized.isEmpty ? nil : sanitized
    }

    /// 第二层：可选 AI 提炼清爽标题（仅对社媒长正文触发，10 秒超时，失败自动回退第一层）。
    static func smartFileStem(rawTitle: String, url: String, config: SubtitlePolishConfig) -> String? {
        guard isPostPlatform(url) else { return nil }
        let fallback = cleanFileStem(rawTitle: rawTitle, url: url)
        guard shouldUseAI(rawTitle: rawTitle, config: config) else { return fallback }
        if let ai = refineWithAI(rawTitle: rawTitle, config: config) {
            return ai
        }
        return fallback
    }

    static func shouldUseAI(rawTitle: String, config: SubtitlePolishConfig) -> Bool {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !config.model.isEmpty, (!key.isEmpty || config.usesLocalEndpoint) else { return false }
        return rawTitle.count >= 24
    }

    /// 同步等待轻量 AI 标题提炼（运行在 VideoSiteRunner 后台下载线程中，最长 10 秒）。
    private static func refineWithAI(rawTitle: String, config: SubtitlePolishConfig) -> String? {
        let base = config.effectiveBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = config.effectiveAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + (config.provider == .anthropic ? "/messages" : "/chat/completions")) else { return nil }

        let (author, body) = splitAuthorAndBody(rawTitle)
        let authorHint = author.map { "作者：\($0)\n" } ?? ""
        let systemPrompt = """
        你是视频文件命名助手。把下面社交媒体视频的原始标题/正文，提炼成一个干净、易懂的中文文件名。
        规则：
        1. 格式严格为「核心内容 - 作者」（如果没有明确作者，只输出「核心内容」）；
        2. 核心内容必须用简洁自然的中文概括重点（8 到 22 个字），专有名词与版本号保留英文（如 Wondy、Three.js、OpenAI），绝不要整句照搬英文或使用下划线连接单词；
        3. 不要包含扩展名、引号、书名号、下划线、换行、斜杠、冒号或任何解释说明，只输出最终文件名一行。
        """
        let userContent = "\(authorHint)原始内容：\(String(body.prefix(320)))"

        var payload: [String: Any] = ["model": config.model]
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if config.provider == .anthropic {
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payload["system"] = systemPrompt
            payload["max_tokens"] = 80
            payload["messages"] = [["role": "user", "content": userContent]]
        } else {
            if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            payload["temperature"] = 0.2
            payload["max_tokens"] = 80
            payload["messages"] = [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent],
            ]
        }
        SubtitlePolisher.applyLowThinkingOptions(to: &payload, provider: config.provider, model: config.model)
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 10
        if config.usesLocalEndpoint { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, response, _ in
            defer { sem.signal() }
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = SubtitlePolisher.responseText(data, provider: config.provider) else { return }
            box.value = text
        }.resume()
        _ = sem.wait(timeout: .now() + 10)

        guard let raw = box.value else { return nil }
        let firstLine = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let cleaned = sanitizeFilename(firstLine)
            .replacingOccurrences(of: #"\.(?:mp4|mkv|mov|webm|m4a|mp3)$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 4, cleaned.count <= 70 else { return nil }
        return cleaned
    }

    private final class ResultBox: @unchecked Sendable {
        var value: String?
    }

    /// 安全重命名下载完成的视频文件（如有同名文件自动追加 `(2)`、`(3)`，绝不覆盖已有文件）。
    /// 当视频位于 yt-dlp 创建的同名专属子目录（如带字幕视频）且提供了 `rootDir` 时，同步重命名外层专属文件夹及同前缀字幕文件，确保内外名称一致。
    static func renameIfNeeded(video: URL, newStem: String, rootDir: URL? = nil) -> URL {
        let sanitized = sanitizeFilename(newStem)
        guard !sanitized.isEmpty else { return video }
        let fm = FileManager.default
        let dir = video.deletingLastPathComponent()
        let ext = video.pathExtension
        let currentStem = video.deletingPathExtension().lastPathComponent

        var currentVideo = video
        if currentStem != sanitized {
            var target = dir.appendingPathComponent(ext.isEmpty ? sanitized : "\(sanitized).\(ext)")
            var suffix = 2
            while fm.fileExists(atPath: target.path), target.path != video.path {
                let numbered = "\(sanitized) (\(suffix))"
                target = dir.appendingPathComponent(ext.isEmpty ? numbered : "\(numbered).\(ext)")
                suffix += 1
            }
            let finalStem = target.deletingPathExtension().lastPathComponent
            do {
                try fm.moveItem(at: video, to: target)
                currentVideo = target
                // 同步重命名同目录下与原视频同前缀的外挂字幕文件
                if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for entry in entries where entry.standardizedFileURL != target.standardizedFileURL {
                        let name = entry.lastPathComponent
                        if name.hasPrefix(currentStem + ".") {
                            let rest = String(name.dropFirst(currentStem.count))
                            let dest = dir.appendingPathComponent(finalStem + rest)
                            if !fm.fileExists(atPath: dest.path) {
                                try? fm.moveItem(at: entry, to: dest)
                            }
                        }
                    }
                }
            } catch {
                return video
            }
        }

        // 若视频位于 yt-dlp 自动创建的同名专属子文件夹（dir != rootDir），同步把外层文件夹重命名为一致的干净标题
        if let rootDir,
           dir.standardizedFileURL != rootDir.standardizedFileURL,
           dir.deletingLastPathComponent().standardizedFileURL == rootDir.standardizedFileURL,
           dir.lastPathComponent == currentStem || dir.lastPathComponent != sanitized {
            let folderStem = currentVideo.deletingPathExtension().lastPathComponent
            var targetDir = rootDir.appendingPathComponent(folderStem, isDirectory: true)
            var suffix = 2
            while fm.fileExists(atPath: targetDir.path), targetDir.standardizedFileURL != dir.standardizedFileURL {
                targetDir = rootDir.appendingPathComponent("\(folderStem) (\(suffix))", isDirectory: true)
                suffix += 1
            }
            if targetDir.standardizedFileURL != dir.standardizedFileURL,
               (try? fm.moveItem(at: dir, to: targetDir)) != nil {
                return targetDir.appendingPathComponent(currentVideo.lastPathComponent)
            }
        }

        return currentVideo
    }

    static func sanitizeFilename(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"[/:\\*?\"<>|＂“”\r\n\t_]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-_"))
    }

    private static func firstSentenceEnd(in text: String, minChars: Int, maxChars: Int) -> String.Index? {
        let terminators: Set<Character> = ["。", "！", "？", "!", "?"]
        var count = 0
        for idx in text.indices {
            count += 1
            if count > maxChars { return nil }
            let ch = text[idx]
            if count >= minChars && (terminators.contains(ch) || (ch == "." && (text.index(after: idx) == text.endIndex || text[text.index(after: idx)] == " "))) {
                return text.index(after: idx)
            }
        }
        return nil
    }

    private static func smartTruncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cutoff = text.index(text.startIndex, offsetBy: limit)
        let prefix = String(text[..<cutoff])
        // 如果截断处落在英文单词中间，回退到上一个空格，避免切成 `(I trust y`
        let lastChar = prefix.last
        let nextChar = text[cutoff]
        let splitsLatinWord = (lastChar?.isASCII == true && (lastChar?.isLetter == true || lastChar?.isNumber == true))
            && (nextChar.isASCII && (nextChar.isLetter || nextChar.isNumber))
        if splitsLatinWord, let lastSpace = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: lastSpace) >= max(8, limit / 3) {
            return String(prefix[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
