import Foundation

enum SubtitleTranscriber {
    static let modelPathKey = "subtitleTranscriptionModelPath"
    static let modelURL = URL(string: "https://github.com/ggml-org/whisper.cpp#quick-start")!

    struct Tools: Sendable {
        let ffmpeg: String
        let whisper: String
        let model: String
    }

    enum Outcome {
        case generated(URL)
        case skippedChinese
    }

    static var configuredTools: Tools? {
        let fm = FileManager.default
        guard let ffmpeg = Thumbnails.ffmpeg,
              let whisper = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
                .first(where: fm.isExecutableFile(atPath:)),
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
        guard try run(tools.whisper, ["-m", tools.model, "-f", wav.path, "-l", "auto", "-osrt", "-oj", "-of", output.path]),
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
