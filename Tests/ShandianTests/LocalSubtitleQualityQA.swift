import Foundation
import Testing
@testable import Shandian

struct LocalSubtitleQualityQA {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_QA_RESULT_DIR"] != nil))
    func timedLocalQualityCheck() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let folder = root.appendingPathComponent("tmp/subtitle-quality")
        let sample = folder.appendingPathComponent("Conclave-excerpt.en.srt")
        let out = try #require(ProcessInfo.processInfo.environment["SHANDIAN_QA_RESULT_DIR"])
        let results = URL(fileURLWithPath: out, isDirectory: true)
        let wondy = root.appendingPathComponent("tmp/wondy-subtitle-qa/word-anchors-final/.Today, we’re launching Wondy - the powerful - Angelica.en.srt.original.bak")
        var config = SubtitlePolishConfig()
        config.provider = .ollama
        config.aiEnabled = true
        config.model = ProcessInfo.processInfo.environment["SHANDIAN_QA_MODEL"] ?? "qwen3:8b"
        if let endpoint = ProcessInfo.processInfo.environment["SHANDIAN_QA_ENDPOINT"] {
            config.provider = .custom
            config.baseURL = endpoint
        }
        config.bilingual = true
        config.verifiesPublicSubtitleTerms = ProcessInfo.processInfo.environment["SHANDIAN_QA_VERIFY_TERMS"] == "1"
        let requested = ProcessInfo.processInfo.environment["SHANDIAN_QA_SAMPLE"]
        var fixtures = [("Wondy", wondy), ("Conclave", sample)]
        if let custom = ProcessInfo.processInfo.environment["SHANDIAN_QA_SOURCE"] {
            fixtures.append(("Interview", URL(fileURLWithPath: custom)))
        }
        for (title, original) in fixtures where requested == nil || requested == title {
            let run = results.appendingPathComponent(title + "-runtime")
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            let videoTitle = ProcessInfo.processInfo.environment["SHANDIAN_QA_TITLE"]
                ?? (title == "Interview" ? "Quentin Tarantino Interview About Recent Films" : title)
            let media = ProcessInfo.processInfo.environment["SHANDIAN_QA_VIDEO"].map { URL(fileURLWithPath: $0) }
            let video = run.appendingPathComponent(videoTitle + "." + (media?.pathExtension ?? "mkv"))
            if let media, !FileManager.default.fileExists(atPath: video.path) {
                try FileManager.default.copyItem(at: media, to: video)
            }
            let source = video.deletingPathExtension().appendingPathExtension("en.srt")
            let fullSource = try Data(contentsOf: original)
            let limit = ProcessInfo.processInfo.environment["SHANDIAN_QA_CUE_LIMIT"].flatMap(Int.init)
            let sourceData = limit.map {
                Data(SubtitlePolisher.renderSRT(Array(SubtitlePolisher.parse(String(decoding: fullSource, as: UTF8.self)).prefix($0))).utf8)
            } ?? fullSource
            try sourceData.write(to: source, options: .atomic)
            let originalCues = SubtitlePolisher.parse(String(decoding: sourceData, as: UTF8.self))
            #expect(originalCues.count >= (limit ?? 15))
            let started = Date()
            let summary = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate)
            let elapsed = Date().timeIntervalSince(started)
            let generated = video.deletingPathExtension().appendingPathExtension("zh-en.ass")
            let text = try String(contentsOf: generated, encoding: .utf8)
            let actual = SubtitlePolisher.parseASSPlainText(text)
            #expect(actual.map(\.startMs) == originalCues.map { $0.startMs / 10 * 10 })
            #expect(actual.map(\.endMs) == originalCues.map { $0.endMs / 10 * 10 })
            let dual = text.components(separatedBy: #"{\rSecondary}"#).count - 1
            let expectPartial = ProcessInfo.processInfo.environment["SHANDIAN_QA_EXPECT_PARTIAL"] == "1"
            #expect(summary?.status == (expectPartial ? .warning : .success))
            if expectPartial {
                #expect(dual > 0 && dual < originalCues.count)
                #expect(try Data(contentsOf: source) == sourceData)
            } else {
                let sharedLines = originalCues.indices.filter {
                    SubtitlePolisher.subtitleWithoutModel(originalCues[$0].text) == originalCues[$0].text
                }
                #expect(dual == originalCues.count - sharedLines.count)
                for index in sharedLines where actual.indices.contains(index) {
                    #expect(actual[index].text == originalCues[index].text)
                }
            }
            if title == "Conclave", !expectPartial, let index = originalCues.firstIndex(where: {
                $0.text.contains("as a keepsake?") && $0.text.contains("- Of course")
            }) {
                let row = actual[index].text
                #expect(row.contains("纪念"))
                #expect(row.contains("当然") || row.contains("拿去"))
                #expect(row.contains("as a keepsake?"))
                #expect(row.contains("- Of course"))
                print("MOVIE SPEAKER QA \(row.replacingOccurrences(of: "\n", with: " | "))")
            }
            let marked = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Dialogue:") }
            #expect(marked.count == originalCues.count)
            print("LOCAL QA \(title) seconds=\(String(format: "%.2f", elapsed)) cues=\(actual.count) dual=\(dual) status=\(summary?.status.rawValue ?? "nil")")
        }
    }
}

extension LocalSubtitleQualityQA {
    @Test(.enabled(if: FileManager.default.fileExists(atPath: "tmp/subtitle-quality/mkv-qa/multi.mkv")))
    func keepsOriginalMKVSubtitleTracksAndReusesGeneratedTrack() throws {
        let fixtures = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("tmp/subtitle-quality/mkv-qa")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("multi.mkv")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("multi.mkv"), to: movie)
        let track = try #require(SubtitlePolisher.extractEmbeddedSubtitle(for: movie, preferForeign: true))
        #expect(track.lastPathComponent == "multi.embedded.en.srt")
        let english = try String(contentsOf: track, encoding: .utf8)
        #expect(SubtitlePolisher.parse(english).first?.text == "-You are late.\n-I'm here now.")
        let repeated = try #require(SubtitlePolisher.extractEmbeddedSubtitle(for: movie, preferForeign: true))
        #expect(repeated.lastPathComponent == track.lastPathComponent)
        let originalEdit = "Keep this independently edited sidecar."
        try Data(originalEdit.utf8).write(to: track)
        let alternate = try #require(SubtitlePolisher.extractEmbeddedSubtitle(for: movie, preferForeign: true))
        #expect(alternate.lastPathComponent != track.lastPathComponent)
        #expect(alternate.lastPathComponent.hasSuffix(".en.srt"))
        #expect(try String(contentsOf: alternate, encoding: .utf8) == english)
        #expect(try String(contentsOf: track, encoding: .utf8) == originalEdit)

        let translated = fixtures.appendingPathComponent("translation.ass")
        SubtitlePolisher.embedSubtitle(subtitleURL: translated, into: movie)
        SubtitlePolisher.embedSubtitle(subtitleURL: translated, into: movie)
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: try #require(MediaRuntime.ffprobePath))
        probe.arguments = ["-v", "error", "-select_streams", "s", "-show_entries",
                           "stream=codec_name:stream_tags=language,title:stream_disposition=default", "-of", "json", movie.path]
        let output = Pipe()
        probe.standardOutput = output
        try probe.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        #expect(probe.terminationStatus == 0)
        let report = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let streams = try #require(report["streams"] as? [[String: Any]])
        #expect(streams.count == 3)
        let titles = streams.compactMap { ($0["tags"] as? [String: String])?["title"] }
        #expect(titles.filter { $0 == "闪电全能下载 AI 字幕" }.count == 1)
        let languages = streams.compactMap { ($0["tags"] as? [String: String])?["language"] }
        #expect(languages.contains("eng"))
        #expect(languages.filter { $0 == "chi" || $0 == "zho" }.count == 2)
        print("MKV QA: original English/Chinese retained, generated track unique after 2 embeds, sidecar collisions preserved")
    }
}

extension LocalSubtitleQualityQA {
    @Test(.enabled(if: FileManager.default.fileExists(atPath: "tmp/subtitle-quality/mkv-qa/multi.mkv")))
    func translatingSidecarDoesNotRewriteTheMKVOrItsOriginalTracks() async throws {
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("tmp/subtitle-quality/mkv-qa/multi.mkv")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("WithTracks.mkv")
        let subtitle = dir.appendingPathComponent("WithTracks.en.srt")
        let originalVideo = try Data(contentsOf: fixture)
        let originalSubtitle = Data("1\n00:00:00,500 --> 00:00:02,500\nNineteen grand?\n".utf8)
        try originalVideo.write(to: video)
        try originalSubtitle.write(to: subtitle)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .custom
        config.baseURL = "http://127.0.0.1:1/v1"
        config.model = "unused"
        config.bilingual = true

        let result = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate)
        #expect(result?.status == .success)
        #expect(try Data(contentsOf: video) == originalVideo)
        #expect(try Data(contentsOf: subtitle) == originalSubtitle)
        let ass = try String(contentsOf: dir.appendingPathComponent("WithTracks.zh-en.ass"), encoding: .utf8)
        #expect(ass.contains(#"19,000？\N{\rSecondary}Nineteen grand?"#))
    }
}
