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
        let sizeMB: Int

        var downloadURLs: [URL] {
            [
                URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(filename)")!,
                URL(string: "https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/\(filename)")!,
            ]
        }

        static let presets: [PresetModel] = [
            PresetModel(id: "base", filename: "ggml-base.bin", title: "标准版", sizeMB: 142),
            PresetModel(id: "small", filename: "ggml-small.bin", title: "高精度版", sizeMB: 466),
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
        run: (String, [String]) throws -> Bool
    ) throws -> Outcome? {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("shandian-asr-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let wav = work.appendingPathComponent("audio.wav")
        guard try run(tools.ffmpeg, ["-nostdin", "-v", "error", "-i", video.path, "-map", "0:a:0",
                                     "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav.path]) else { return nil }
        let output = work.appendingPathComponent("transcript")
        // -mc 0 禁用跨段文本上下文，-sns 抑制非语音 token，防止纯音乐/静音段无限复读上一句（Whisper 常见幻觉）
        guard try run(tools.whisper, ["-m", tools.model, "-f", wav.path, "-l", "auto", "-mc", "0", "-sns", "-osrt", "-oj", "-of", output.path]),
              let srt = try? Data(contentsOf: output.appendingPathExtension("srt")),
              let text = String(data: srt, encoding: .utf8) else { return nil }
        let cues = SubtitlePolisher.parse(text)
        guard !cues.isEmpty else { return nil }
        let metadata = try? Data(contentsOf: output.appendingPathExtension("json"))
        let language = metadata.flatMap(sourceLanguage)
        if language == "zh" || (language == nil && SubtitlePolisher.isChineseContent(cues)) {
            return .skippedChinese
        }
        let stem = video.deletingPathExtension().lastPathComponent
        let target = video.deletingLastPathComponent().appendingPathComponent("\(stem).\(language ?? "orig").srt")
        try srt.write(to: target, options: .withoutOverwriting)
        return .generated(target)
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
