import Foundation

enum SubtitleTranscriber {
    static let modelPathKey = "subtitleTranscriptionModelPath"
    static let modelURL = URL(string: "https://github.com/ggml-org/whisper.cpp#quick-start")!

    struct Tools: Sendable {
        let ffmpeg: String
        let whisper: String
        let model: String
    }

    struct PresetModel: Identifiable, Sendable {
        let id: String
        let filename: String
        let title: String
        let subtitle: String
        let sizeMB: Int
        let recommended: Bool

        var downloadURLs: [URL] {
            [
                URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(filename)")!,
                URL(string: "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/\(filename)")!,
            ]
        }

        static let presets: [PresetModel] = [
            PresetModel(id: "base", filename: "ggml-base.bin", title: "轻量版", subtitle: "速度快，适合日常短视频", sizeMB: 142, recommended: false),
            PresetModel(id: "small", filename: "ggml-small.bin", title: "均衡版", subtitle: "速度与准确率均衡", sizeMB: 466, recommended: false),
            PresetModel(id: "large-v3-turbo-q5_0", filename: "ggml-large-v3-turbo-q5_0.bin", title: "旗舰版", subtitle: "访谈与专业术语识别最准", sizeMB: 574, recommended: true),
        ]
    }

    static var modelsDir: URL { EngineConfig.supportDir.appendingPathComponent("models", isDirectory: true) }

    static func localURL(for preset: PresetModel) -> URL? {
        let url = modelsDir.appendingPathComponent(preset.filename)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), size >= 10_000_000 else { return nil }
        return url
    }

    static func partialBytes(for preset: PresetModel) -> Int64 {
        let tmp = modelsDir.appendingPathComponent(".\(preset.filename).part")
        return Int64((try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static var whisperPath: String? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static var brewPath: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static func installWhisperCLI() async -> (ok: Bool, message: String) {
        guard let brew = brewPath else {
            return (false, L("未检测到 Homebrew，请先安装 Homebrew 后再试"))
        }
        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: brew)
            proc.arguments = ["install", "whisper-cpp"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            proc.environment = env
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 && whisperPath != nil {
                    return (true, L("whisper-cli 已安装"))
                }
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (false, err.isEmpty ? L("安装 whisper-cli 失败") : String(err.prefix(120)))
            } catch {
                return (false, error.localizedDescription)
            }
        }.value
    }

    /// 支持 HTTP Range 断点续传：关闭窗口或中断后保留 .part，再次点下载从已下字节续传；已存在完整文件直接返回不重复下。
    static func downloadModel(_ preset: PresetModel, progress: @escaping @Sendable (Double) -> Void) async -> (url: URL?, error: String?) {
        if let existing = localURL(for: preset) {
            progress(1.0)
            return (existing, nil)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        } catch {
            return (nil, error.localizedDescription)
        }
        let dest = modelsDir.appendingPathComponent(preset.filename)
        let tmp = modelsDir.appendingPathComponent(".\(preset.filename).part")
        let expectedBytes = Int64(preset.sizeMB) * 1_000_000

        for url in preset.downloadURLs {
            if Task.isCancelled { return (nil, nil) }
            let resumeOffset = Int64((try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            var req = URLRequest(url: url, timeoutInterval: 60)
            req.setValue("ShandianDownload", forHTTPHeaderField: "User-Agent")
            if resumeOffset > 0 { req.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range") }
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForResource = 1800
            let session = URLSession(configuration: cfg)
            defer { session.finishTasksAndInvalidate() }
            do {
                let (bytes, resp) = try await session.bytes(for: req)
                guard let http = resp as? HTTPURLResponse else { continue }
                if http.statusCode == 416 {
                    // 已下满或 Range 越界，清掉残片从头试
                    try? fm.removeItem(at: tmp)
                    continue
                }
                guard http.statusCode == 200 || http.statusCode == 206 else { continue }
                let resuming = http.statusCode == 206 && resumeOffset > 0
                if !resuming {
                    try? fm.removeItem(at: tmp)
                    fm.createFile(atPath: tmp.path, contents: nil)
                }
                let startOffset: Int64 = resuming ? resumeOffset : 0
                let total: Int64 = {
                    if resuming, let cr = http.value(forHTTPHeaderField: "Content-Range"),
                       let slash = cr.lastIndex(of: "/"), let full = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
                        return full
                    }
                    if http.expectedContentLength > 0 { return startOffset + http.expectedContentLength }
                    return expectedBytes
                }()
                let handle = try FileHandle(forWritingTo: tmp)
                defer { try? handle.close() }
                if resuming { try handle.seekToEnd() }
                var written: Int64 = startOffset
                if written > 0 { progress(min(0.99, Double(written) / Double(max(1, total)))) }
                var buffer = Data()
                buffer.reserveCapacity(262_144)
                var lastReport = Date.distantPast
                for try await byte in bytes {
                    if Task.isCancelled {
                        if !buffer.isEmpty { try? handle.write(contentsOf: buffer) }
                        return (nil, nil)
                    }
                    buffer.append(byte)
                    if buffer.count >= 262_144 {
                        try handle.write(contentsOf: buffer)
                        written += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        if Date().timeIntervalSince(lastReport) >= 0.2 {
                            lastReport = Date()
                            progress(min(0.99, Double(written) / Double(max(1, total))))
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    written += Int64(buffer.count)
                }
                try handle.close()
                guard written >= 10_000_000 else { continue }
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: tmp, to: dest)
                progress(1.0)
                return (dest, nil)
            } catch is CancellationError {
                return (nil, nil)
            } catch {
                // 保留 .part 供下次断点续传，不再直接删除
                continue
            }
        }
        return (nil, L("模型下载失败，请检查网络或代理设置后重试"))
    }

    enum Outcome {
        case generated(URL)
        case skippedChinese
        case noSpeech
    }

    static var configuredTools: Tools? {
        let fm = FileManager.default
        guard let ffmpeg = Thumbnails.ffmpeg,
              let whisper = whisperPath,
              let model = UserDefaults.standard.string(forKey: modelPathKey), fm.isReadableFile(atPath: model)
        else { return nil }
        return Tools(ffmpeg: ffmpeg, whisper: whisper, model: model)
    }

    static func transcribe(
        _ video: URL,
        tools: Tools,
        allowChinese: Bool = false,
        isCancelled: () -> Bool = { Task.isCancelled },
        run: (String, [String]) throws -> Bool
    ) throws -> Outcome? {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("shandian-asr-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let wav = work.appendingPathComponent("audio.wav")
        guard try run(tools.ffmpeg, ["-nostdin", "-v", "error", "-i", video.path, "-map", "0:a:0",
                                     "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav.path]) else { return nil }
        if allowChinese && isSilentPCM16Wave(wav) { return .noSpeech }
        let output = work.appendingPathComponent("transcript")
        // -mc 0 禁用跨段文本上下文，-sns 抑制非语音 token，防止纯音乐/静音段无限复读上一句；
        // -sow 按词切分；-dtw 启用动态时间规整（DTW）并输出完整 JSON (-ojf)，
        // 因为 whisper-cli 只把词级精确 t_dtw 写进 -ojf JSON、不会自动回写 .srt 段时间戳，
        // 所以下面直接基于 t_dtw 重建每条字幕的起止时间（并按 ≥1 秒停顿自动断段），彻底消除提前 2–7 秒出字。
        var whisperArgs = ["-m", tools.model, "-f", wav.path, "-l", "auto", "-mc", "0", "-sns", "-sow", "-pp", "-osrt", "-ojf", "-of", output.path]
        if let dtw = dtwModelName(for: tools.model) {
            whisperArgs += ["-dtw", dtw]
        }
        guard try run(tools.whisper, whisperArgs),
              let srt = try? Data(contentsOf: output.appendingPathExtension("srt")),
              let text = String(data: srt, encoding: .utf8) else { return nil }
        let metadata = try? Data(contentsOf: output.appendingPathExtension("json"))
        let rawSRTCues = SubtitlePolisher.parse(text)
        let cues: [SubtitlePolisher.Cue]
        let usedDTW: Bool
        if let metadata {
            switch parseWhisperJSON(metadata) {
            case .cues(let parsed) where !parsed.isEmpty:
                cues = parsed
                usedDTW = true
            case .allHallucinations:
                return .noSpeech
            case .cues, .unavailable:
                cues = filterRepeatedHallucinationCues(rawSRTCues)
                usedDTW = false
            }
        } else {
            cues = filterRepeatedHallucinationCues(rawSRTCues)
            usedDTW = false
        }
        guard !cues.isEmpty else {
            return (allowChinese || !rawSRTCues.isEmpty) ? .noSpeech : nil
        }
        if isHallucinationOnly(cues) { return .noSpeech }
        if allowChinese && SubtitlePolisher.prepareTranslationCues(cues, resolveRollingOverlap: false).isEmpty { return .noSpeech }
        let language = metadata.flatMap(sourceLanguage)
        if !allowChinese && (language == "zh" || (language == nil && SubtitlePolisher.isChineseContent(cues))) {
            return .skippedChinese
        }
        let stem = video.deletingPathExtension().lastPathComponent
        let target = video.deletingLastPathComponent().appendingPathComponent("\(stem).\(language ?? "orig").srt")
        let finalSRT = (usedDTW || cues.count != rawSRTCues.count)
            ? (SubtitlePolisher.renderSRT(cues).data(using: .utf8) ?? srt)
            : srt
        guard !isCancelled() else { throw CancellationError() }
        try finalSRT.write(to: target, options: .withoutOverwriting)
        return .generated(target)
    }

    enum WhisperJSONResult: Equatable {
        case cues([SubtitlePolisher.Cue])
        case allHallucinations
        case unavailable
    }

    private static let hallucinationPhrases: Set<String> = [
        "the end", "end", "thank you", "thank you very much", "thank you so much",
        "thank you for watching", "thanks for watching", "thank you for listening", "thanks for listening",
        "thank you for joining us", "thanks for joining us",
        "please subscribe", "subscribe", "like and subscribe", "please like and subscribe",
        "subscribe to the channel", "subscribe to my channel", "don t forget to subscribe",
        "we ll be right back", "well be right back", "we will be right back", "be right back",
        "stay tuned", "to be continued", "see you next time", "see you in the next video",
        "bye", "bye bye", "goodbye", "you",
        "music", "applause", "laughter", "silence", "blank audio", "blank_audio", "no speech",
        "完", "剧终", "谢谢观看", "感谢观看", "谢谢收看", "感谢收看", "感谢收听",
        "谢谢大家", "请订阅", "请点赞订阅", "下期再见", "敬请期待", "未完待续",
        "ご視聴ありがとうございました", "チャンネル登録お願いします",
    ]

    private static let hallucinationPrefixes = [
        "subtitles by", "captioned by", "transcribed by", "translated by",
        "amara org", "amara.org", "字幕由", "字幕提供", "字幕制作",
        "mbc 뉴스", "sbs 뉴스", "kbs 뉴스",
    ]

    static func normalizedHallucinationText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[♪♫\[\]\(\)（）【】.,!?;:'"’“”~…\-—。，！？；：、]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isKnownHallucinationPhrase(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) ||
           (trimmed.hasPrefix("(") && trimmed.hasSuffix(")")) ||
           (trimmed.hasPrefix("（") && trimmed.hasSuffix("）")) ||
           trimmed.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.punctuationCharacters.contains($0) || $0 == "♪" || $0 == "♫" }) {
            return true
        }
        let normalized = normalizedHallucinationText(trimmed)
        if normalized.isEmpty { return true }
        if hallucinationPhrases.contains(normalized) { return true }
        if hallucinationPrefixes.contains(where: { normalized.hasPrefix($0) }) { return true }
        return false
    }

    /// 过滤 Whisper 在纯音乐、静音或片尾画面下常见的幻觉词句（如 "The End"、"We'll be right back."、"[Music]"）。
    /// 不再受限于 `cues.count <= 3`：无论视频多长，只要全片均由幻觉短句构成，或长时段内全部反复复读同一短句，均判定为无对白。
    static func isHallucinationOnly(_ cues: [SubtitlePolisher.Cue]) -> Bool {
        guard !cues.isEmpty else { return false }
        if cues.allSatisfy({ isKnownHallucinationPhrase($0.text) }) {
            return true
        }
        // 长视频纯配乐常见场景：每个 30 秒窗口独立幻觉出同一句非词表短句（例如 4 条完全一样的短句、间隔 ≥ 10 秒）
        let nonEmpty = cues.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard nonEmpty.count >= 3 else { return false }
        let normalizedList = nonEmpty.map { normalizedHallucinationText($0.text) }
        let unique = Set(normalizedList)
        if unique.count == 1, let phrase = unique.first, phrase.count <= 45 {
            let totalSpan = (nonEmpty.last?.endMs ?? 0) - (nonEmpty.first?.startMs ?? 0)
            let gaps = zip(nonEmpty, nonEmpty.dropFirst()).map { max(0, $1.startMs - $0.endMs) }
            let avgGap = gaps.isEmpty ? 0 : gaps.reduce(0, +) / gaps.count
            if totalSpan >= 30_000 && avgGap >= 8_000 {
                return true
            }
        }
        return false
    }

    /// 对无 JSON 元数据的 SRT 回退结果，剔除长间隔反复出现的已知幻觉短句，以及前后均长静音包裹的孤立幻觉句。
    static func filterRepeatedHallucinationCues(_ cues: [SubtitlePolisher.Cue]) -> [SubtitlePolisher.Cue] {
        guard !cues.isEmpty else { return cues }
        var counts: [String: [Int]] = [:]
        for (idx, cue) in cues.enumerated() {
            let norm = normalizedHallucinationText(cue.text)
            guard !norm.isEmpty, norm.count <= 45 else { continue }
            counts[norm, default: []].append(idx)
        }
        var drop = Set<Int>()
        for (norm, indices) in counts where indices.count >= 2 {
            let spacedGaps = zip(indices, indices.dropFirst()).filter { cues[$1].startMs - cues[$0].endMs >= 5_000 }.count
            guard spacedGaps >= 1 else { continue }
            let dominates = Double(indices.count) / Double(cues.count) >= 0.75
            if isKnownHallucinationPhrase(norm) || (dominates && indices.count >= 3) {
                drop.formUnion(indices)
            }
        }
        for (idx, cue) in cues.enumerated() where !drop.contains(idx) {
            guard isKnownHallucinationPhrase(cue.text) else { continue }
            let gapPrev = idx > 0 ? cue.startMs - cues[idx - 1].endMs : cue.startMs
            let gapNext = idx + 1 < cues.count ? cues[idx + 1].startMs - cue.endMs : Int.max
            if gapPrev >= 3_000 && gapNext >= 3_000 {
                drop.insert(idx)
            }
        }
        return cues.enumerated().compactMap { drop.contains($0.offset) ? nil : $0.element }
    }

    /// Only classify audio that is effectively digital silence. Unknown headers,
    /// malformed files and quiet but nonzero recordings still go to transcription.
    static func isSilentPCM16Wave(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        func number(_ bytes: Data, _ offset: Int, _ width: Int) -> UInt64 {
            (0..<width).reduce(0) { $0 | UInt64(bytes[offset + $1]) << ($1 * 8) }
        }
        do {
            guard let riff = try handle.read(upToCount: 12), riff.count == 12,
                  String(decoding: riff.prefix(4), as: UTF8.self) == "RIFF",
                  String(decoding: riff.suffix(4), as: UTF8.self) == "WAVE" else { return false }
            var pcm16 = false
            for _ in 0..<64 {
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { return false }
                let size = number(header, 4, 4)
                let name = String(decoding: header.prefix(4), as: UTF8.self)
                let start = try handle.offset()
                if name == "fmt " {
                    guard size >= 16, let format = try handle.read(upToCount: 16), format.count == 16 else { return false }
                    pcm16 = number(format, 0, 2) == 1 && number(format, 14, 2) == 16
                } else if name == "data" {
                    guard pcm16, size > 0, size % 2 == 0, size < UInt64(UInt32.max) else { return false }
                    var remaining = size
                    while remaining > 0 {
                        let count = Int(min(remaining, 64 * 1024))
                        guard let samples = try handle.read(upToCount: count), samples.count == count else { return false }
                        let isQuiet = samples.withUnsafeBytes { raw -> Bool in
                            let bytes = raw.bindMemory(to: UInt8.self)
                            return stride(from: 0, to: bytes.count, by: 2).allSatisfy {
                                let sample = Int16(bitPattern: UInt16(bytes[$0]) | (UInt16(bytes[$0+1]) << 8))
                                return abs(Int(sample)) <= 4
                            }
                        }
                        guard isQuiet else { return false }
                        remaining -= UInt64(count)
                    }
                    return true
                }
                try handle.seek(toOffset: start + size + (size % 2))
            }
        } catch { return false }
        return false
    }

    /// 从 whisper-cli `-ojf` 完整 JSON 中提取每个词的 `t_dtw`（10ms 为单位）精确时间轴，
    /// 解决 whisper-cli 生成的 `.srt` 仍使用粗糙段级时间、导致字幕在静音段提前 2–7 秒出现的问题。
    /// 同时结合原始窗口跨度、词级概率 `p`、DTW 跳变与跨窗重复模式剔除配乐/静音幻觉段。
    static func cuesFromWhisperJSON(_ data: Data) -> [SubtitlePolisher.Cue]? {
        switch parseWhisperJSON(data) {
        case .cues(let cues): return cues
        case .allHallucinations: return []
        case .unavailable: return nil
        }
    }

    static func parseWhisperJSON(_ data: Data) -> WhisperJSONResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = root["transcription"] as? [[String: Any]], !segments.isEmpty
        else { return .unavailable }

        struct WordToken {
            let text: String
            let dtwMs: Int // -1 if unavailable
            let prob: Double?
        }

        struct EmittedCue {
            var cue: SubtitlePolisher.Cue
            let segSpanMs: Int
            let firstProb: Double?
            let avgProb: Double?
        }

        var emitted: [EmittedCue] = []
        var usedAnyDTW = false
        var filteredHallucinationCount = 0

        func startsNewWordToken(_ text: String) -> Bool {
            text.first?.isWhitespace == true
                || text.unicodeScalars.first.map { $0.value >= 0x2E80 } == true
        }

        func firstContentTokenProb(_ tokens: [WordToken]) -> Double? {
            tokens.first(where: { tok in
                tok.prob != nil && tok.text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
            })?.prob ?? tokens.compactMap(\.prob).first
        }

        func averageTokenProb(_ tokens: [WordToken]) -> Double? {
            let probs = tokens.compactMap(\.prob)
            guard !probs.isEmpty else { return nil }
            return probs.reduce(0, +) / Double(probs.count)
        }

        func maxIntraWordDtwJumpMs(_ tokens: [WordToken]) -> Int {
            var maxJump = 0
            var prevDtw: Int? = nil
            for tok in tokens {
                if let prev = prevDtw, tok.dtwMs >= 0, !startsNewWordToken(tok.text) {
                    maxJump = max(maxJump, tok.dtwMs - prev)
                }
                if tok.dtwMs >= 0 { prevDtw = tok.dtwMs }
            }
            return maxJump
        }

        func isStructuralHallucination(text: String, segSpanMs: Int, tokens: [WordToken]) -> Bool {
            let compactLen = text.filter { !$0.isWhitespace }.count
            guard compactLen > 0 else { return true }
            let firstP = firstContentTokenProb(tokens)
            let avgP = averageTokenProb(tokens)
            // 规则 1：整段占满 25~30s Whisper 窗口却只吐出短短一句，且首词置信极低 / 均概率低 / 命中已知幻觉词表
            if segSpanMs >= 25_000 && compactLen <= 40 {
                if let firstP, firstP < 0.20 { return true }
                if let avgP, avgP < 0.45 { return true }
                if isKnownHallucinationPhrase(text) { return true }
            }
            // 规则 2：长窗短句内单个词的 sub-token 间 DTW 异常跳变 >= 4s（如 "We" -> "'ll" 跨 19.4 秒）
            if segSpanMs >= 20_000 && compactLen <= 40 && maxIntraWordDtwJumpMs(tokens) >= 4_000 {
                return true
            }
            // 规则 3：>= 10s 窗口内的极低置信短片段
            if segSpanMs >= 10_000 && compactLen <= 30,
               let firstP, firstP < 0.12, let avgP, avgP < 0.55 {
                return true
            }
            return false
        }

        func appendCue(text rawText: String, startMs: Int, endMs: Int,
                       segSpanMs: Int, firstProb: Double?, avgProb: Double?) {
            let cleaned = rawText
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let clampedStart = max(0, startMs)
            let clampedEnd = max(clampedStart + 300, endMs)
            // 避免与上一条字幕时间重叠：优先保证新开口的字幕准时出现
            if !emitted.isEmpty && emitted[emitted.count - 1].cue.endMs > clampedStart {
                let prev = emitted[emitted.count - 1].cue
                let trimmedEnd = max(prev.startMs + 10, clampedStart - 40)
                emitted[emitted.count - 1].cue.endMs = min(prev.endMs, trimmedEnd)
            }
            emitted.append(EmittedCue(
                cue: SubtitlePolisher.Cue(startMs: clampedStart, endMs: clampedEnd, text: cleaned),
                segSpanMs: segSpanMs,
                firstProb: firstProb,
                avgProb: avgProb
            ))
        }

        let leadInMs = 200      // t_dtw 对应词中后段，提前 200ms 贴合人声开口
        let tailHoldMs = 300    // 尾音保留 300ms 便于阅读
        let minDisplayMs = 850  // 短叹词（如 "Eleanor!"）至少显示 0.85s
        let pauseSplitMs = 1500 // 段内词间停顿 ≥ 1.5s 时自动拆段（避免把 "Well..." 后的戏剧停顿切碎）

        func splitTimedPhrases(_ tokens: [WordToken]) -> [[WordToken]] {
            let text = tokens.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let sentences = text.replacingOccurrences(of: #"(?<=[.!?])\s+(?=[A-Z])"#,
                                                       with: "\n", options: .regularExpression)
            let phrases = sentences.split(separator: "\n").flatMap { sentence in
                SubtitlePolisher.splitTextNaturally(String(sentence), maxChars: 68, isCJK: false)
            }
            guard phrases.count > 1 else { return [tokens] }

            var offsets = Set<Int>()
            var offset = 0
            for phrase in phrases.dropLast() {
                offset += phrase.count(where: { !$0.isWhitespace })
                offsets.insert(offset)
            }
            var groups: [[WordToken]] = []
            var start = 0
            offset = 0
            for (index, token) in tokens.enumerated() {
                if index > start, offsets.contains(offset), token.dtwMs >= 0,
                   token.dtwMs - tokens[start].dtwMs >= 650 {
                    groups.append(Array(tokens[start..<index]))
                    start = index
                }
                offset += token.text.count(where: { !$0.isWhitespace })
            }
            if start < tokens.count {
                groups.append(Array(tokens[start...]))
            }
            return groups
        }

        for seg in segments {
            let segText = (seg["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segText.isEmpty else { continue }
            let offsets = seg["offsets"] as? [String: Any]
            let segFromMs = (offsets?["from"] as? Int) ?? 0
            let segToMs = (offsets?["to"] as? Int) ?? (segFromMs + 1000)
            let segSpanMs = max(0, segToMs - segFromMs)

            let rawTokens = seg["tokens"] as? [[String: Any]] ?? []
            var tokens: [WordToken] = []
            for tok in rawTokens {
                guard let t = tok["text"] as? String, !t.isEmpty else { continue }
                // 跳过 [_BEG_]、[_TT_123]、[BLANK_AUDIO] 等控制 token
                if t.hasPrefix("[_") || (t.hasPrefix("[") && t.hasSuffix("]")) { continue }
                let dtwCs = tok["t_dtw"] as? Int ?? -1
                let prob = tok["p"] as? Double
                tokens.append(WordToken(text: t, dtwMs: dtwCs >= 0 ? dtwCs * 10 : -1, prob: prob))
            }

            if isStructuralHallucination(text: segText, segSpanMs: segSpanMs, tokens: tokens) {
                filteredHallucinationCount += 1
                continue
            }

            let dtwValues = tokens.compactMap { $0.dtwMs >= 0 ? $0.dtwMs : nil }
            guard !dtwValues.isEmpty else {
                appendCue(text: segText, startMs: segFromMs, endMs: segToMs,
                          segSpanMs: segSpanMs, firstProb: firstContentTokenProb(tokens),
                          avgProb: averageTokenProb(tokens))
                continue
            }
            usedAnyDTW = true

            // 先按长停顿切分，再在有 DTW 时间的句子或意群边界切分。
            var groups: [[WordToken]] = []
            var current: [WordToken] = []
            var lastValidDtw: Int? = nil
            for tok in tokens {
                let startsNewWord = startsNewWordToken(tok.text)
                if startsNewWord, let prev = lastValidDtw, tok.dtwMs >= 0,
                   tok.dtwMs - prev >= pauseSplitMs,
                   !current.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    groups.append(current)
                    current = []
                }
                current.append(tok)
                if tok.dtwMs >= 0 { lastValidDtw = tok.dtwMs }
            }
            if !current.isEmpty { groups.append(current) }

            for group in groups.flatMap(splitTimedPhrases) {
                let text = group.map(\.text).joined()
                let groupDtw = group.compactMap { $0.dtwMs >= 0 ? $0.dtwMs : nil }
                guard var firstDtw = groupDtw.first, let lastDtw = groupDtw.last else { continue }
                // 防止短句内首词 DTW 异常提前拉长（例如单句 <= 45 字却跨度 > 12s，且第 1、2 词跳变 >= 4s）
                let compactCount = text.filter { !$0.isWhitespace }.count
                if compactCount <= 45 && lastDtw - firstDtw > 12_000 && groupDtw.count >= 2 && groupDtw[1] - groupDtw[0] >= 4_000 {
                    firstDtw = groupDtw[1]
                }
                let startMs = max(0, firstDtw - leadInMs)
                let endMs = max(lastDtw + tailHoldMs, startMs + minDisplayMs)
                appendCue(text: text, startMs: startMs, endMs: endMs,
                          segSpanMs: segSpanMs,
                          firstProb: firstContentTokenProb(group),
                          avgProb: averageTokenProb(group))
            }
        }

        // 后处理 1：剔除跨窗口重复出现的短句幻觉（兼顾整片纯配乐与「正常视频里夹杂两段无声/配乐幻觉」的场景）
        var drop = Set<Int>()
        var groupedByText: [String: [Int]] = [:]
        for (idx, item) in emitted.enumerated() {
            let norm = normalizedHallucinationText(item.cue.text)
            guard !norm.isEmpty, norm.count <= 45 else { continue }
            groupedByText[norm, default: []].append(idx)
        }
        for (norm, indices) in groupedByText where indices.count >= 2 {
            let spacedPairs = zip(indices, indices.dropFirst()).filter {
                emitted[$1].cue.startMs - emitted[$0].cue.endMs >= 5_000
            }.count
            guard spacedPairs >= 1 else { continue }
            let sparseCount = indices.filter { emitted[$0].segSpanMs >= 15_000 }.count
            let lowProbCount = indices.filter { itemIdx in
                let item = emitted[itemIdx]
                return (item.firstProb.map { $0 < 0.35 } ?? false) || (item.avgProb.map { $0 < 0.65 } ?? false)
            }.count
            let dominates = Double(indices.count) / Double(emitted.count) >= 0.75
            let isSuspectRepeat = isKnownHallucinationPhrase(norm)
                || sparseCount * 2 >= indices.count
                || lowProbCount * 2 >= indices.count
                || (dominates && indices.count >= 2)
            if isSuspectRepeat {
                drop.formUnion(indices)
            }
        }

        // 后处理 2：剔除孤立在长静音/配乐间隙中的已知幻觉词（前后均 >= 3s 空白，或位于片尾 >= 3s 空白后）
        for (idx, item) in emitted.enumerated() where !drop.contains(idx) {
            guard isKnownHallucinationPhrase(item.cue.text) else { continue }
            let gapFromPrev = idx > 0 ? item.cue.startMs - emitted[idx - 1].cue.endMs : item.cue.startMs
            let gapToNext = idx + 1 < emitted.count ? emitted[idx + 1].cue.startMs - item.cue.endMs : Int.max
            if gapFromPrev >= 3_000 && gapToNext >= 3_000 {
                drop.insert(idx)
            }
        }

        filteredHallucinationCount += drop.count
        let result = emitted.enumerated().compactMap { drop.contains($0.offset) ? nil : $0.element.cue }

        if !result.isEmpty {
            return usedAnyDTW || filteredHallucinationCount > 0 ? .cues(result) : .unavailable
        }
        if filteredHallucinationCount > 0 {
            return .allHallucinations
        }
        return .unavailable
    }

    /// 根据模型文件名返回 whisper-cli -dtw 对应的精确时间轴对齐预设名。
    static func dtwModelName(for modelPath: String) -> String? {
        let lower = URL(fileURLWithPath: modelPath).lastPathComponent.lowercased()
        if lower.contains("large-v3-turbo") { return "large.v3.turbo" }
        if lower.contains("large-v3") { return "large.v3" }
        if lower.contains("large-v2") { return "large.v2" }
        if lower.contains("medium.en") { return "medium.en" }
        if lower.contains("medium") { return "medium" }
        if lower.contains("small.en") { return "small.en" }
        if lower.contains("small") { return "small" }
        if lower.contains("base.en") { return "base.en" }
        if lower.contains("base") { return "base" }
        if lower.contains("tiny.en") { return "tiny.en" }
        if lower.contains("tiny") { return "tiny" }
        return nil
    }

    /// 从视频文件名提取干净的主题热词（保留供测试/未来按需使用）。
    static func whisperPrompt(for video: URL) -> String {
        var name = video.deletingPathExtension().lastPathComponent
        name = name.replacingOccurrences(of: #"\s*\[[^\]]+\]\s*$"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 4 else { return "" }
        return String(name.prefix(160))
    }

    static func parseWhisperProgress(line: String) -> Double? {
        guard let range = line.range(of: #"progress\s*=\s*(\d{1,3})%"#, options: .regularExpression) else { return nil }
        let digits = line[range].filter(\.isNumber)
        guard let pct = Int(digits) else { return nil }
        return min(1.0, max(0.0, Double(pct) / 100.0))
    }

    static func sourceLanguage(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = object["result"] as? [String: Any], let language = result["language"] as? String
        else { return nil }
        return SubtitlePolisher.normalizeLanguageTag(language)
    }
}

/// 全局保活的模型下载管理器：关掉「设置」窗口也不会中断下载，重开窗口无缝看到进度；取消时保留 .part 下次断点续传。
@MainActor
final class WhisperModelDownloader: ObservableObject {
    static let shared = WhisperModelDownloader()
    @Published var activeModelID: String?
    @Published var progress: Double = 0
    @Published var status: (ok: Bool, message: String)?
    private var task: Task<Void, Never>?

    func start(_ preset: SubtitleTranscriber.PresetModel) {
        if let existing = SubtitleTranscriber.localURL(for: preset) {
            UserDefaults.standard.set(existing.path, forKey: SubtitleTranscriber.modelPathKey)
            status = (true, String(localized: "已切换到：\(existing.lastPathComponent)"))
            return
        }
        guard activeModelID == nil else { return }
        activeModelID = preset.id
        let partial = SubtitleTranscriber.partialBytes(for: preset)
        let approxTotal = max(1, Int64(preset.sizeMB) * 1_000_000)
        progress = partial > 0 ? min(0.99, Double(partial) / Double(approxTotal)) : 0
        status = nil
        task = Task { [weak self] in
            let res = await SubtitleTranscriber.downloadModel(preset) { p in
                Task { @MainActor in WhisperModelDownloader.shared.progress = p }
            }
            guard let self else { return }
            self.activeModelID = nil
            self.task = nil
            if let url = res.url {
                UserDefaults.standard.set(url.path, forKey: SubtitleTranscriber.modelPathKey)
                self.status = (true, String(localized: "已下载并启用：\(url.lastPathComponent)"))
            } else if let err = res.error {
                self.status = (false, err)
            } else {
                self.status = (true, L("已暂停下载，已下部分已保留，下次点击可继续"))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        activeModelID = nil
    }
}
