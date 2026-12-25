import Foundation
import Testing
@testable import Shandian

struct SubtitleLayoutReplayQA {
    // Supply copies only. The test never uses stored credentials or public subtitle search.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_LAYOUT_VIDEO"] != nil))
    func replay() async throws {
        let env = ProcessInfo.processInfo.environment
        let video = URL(fileURLWithPath: try #require(env["SHANDIAN_LAYOUT_VIDEO"]))
        let source = video.deletingPathExtension().appendingPathExtension("en.srt")
        let raw = try Data(contentsOf: source)
        let original = SubtitlePolisher.parse(String(decoding: raw, as: UTF8.self))
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.bilingual = env["SHANDIAN_LAYOUT_ZH"] == nil
        config.autoCleanStructure = env["SHANDIAN_LAYOUT_EXACT"] == nil
        config.detailedSubtitles = env["SHANDIAN_LAYOUT_FAST"] == nil
        config.provider = .ollama
        config.model = "qwen3:8b"
        let start = Date()
        let local = env["SHANDIAN_LAYOUT_OLLAMA"] == "1"
        let lookup = MovieSubtitleLookup(fetch: { _, _ in nil })
        let result: SubtitlePolisher.ProcessingResult?
        if local {
            result = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate, movieSubtitleLookup: lookup)
        } else {
            result = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate, movieSubtitleLookup: lookup,
                aiTranslator: { batch, _, dual in (batch.map { dual ? "校对中\n" + $0 : "校对中" }, true) })
        }
        let output = try #require(result?.outputURL)
        let body = try String(contentsOf: output, encoding: .utf8)
        let cues = config.bilingual ? SubtitlePolisher.parseASSPlainText(body, preserveTimestamps: true) : SubtitlePolisher.parse(body)
        let tick = config.bilingual ? 10 : 1
        let starts = Set(original.map { $0.startMs / tick * tick })
        let ends = Set(original.map { $0.endMs / tick * tick })
        #expect(!cues.isEmpty)
        #expect(cues.allSatisfy { starts.contains($0.startMs) && ends.contains($0.endMs) && $0.endMs > $0.startMs })
        #expect(try Data(contentsOf: source) == raw)
        #expect(result?.status == .success)
        print("Layout replay \(original.count) -> \(cues.count), \(Date().timeIntervalSince(start))s, \(result?.message ?? "")")
    }
}

extension SubtitleLayoutReplayQA {
    /// Replay an actual model response through the alignment stage without regenerating any text.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_ALIGNMENT_ASS"] != nil))
    func replayAlignment() throws {
        let env = ProcessInfo.processInfo.environment
        let input = URL(fileURLWithPath: try #require(env["SHANDIAN_ALIGNMENT_ASS"]))
        let output = URL(fileURLWithPath: try #require(env["SHANDIAN_ALIGNMENT_OUT"]))
        let ass = try String(contentsOf: input, encoding: .utf8)
        let original = SubtitlePolisher.parseASSPlainText(ass, preserveTimestamps: true)
        var cues = try original.map { item in
            let lines = item.text.components(separatedBy: "\n")
            try #require(lines.count == 2)
            var cue = item
            cue.text = lines[0]
            cue.secondaryText = lines[1]
            return cue
        }
        let before = cues
        let sources = cues.map { $0.secondaryText ?? "" }
        for i in cues.indices {
            cues[i].text = SubtitleComparison.restoreDirection(cues[i].text, source: sources[i])
        }
        let alignedInput = cues
        SubtitleCueAlignment.repair(&cues, sources: sources, genre: .tutorial)
        #expect(cues.map(\.text).sorted() == alignedInput.map(\.text).sorted())
        #expect(cues.map(\.secondaryText) == before.map(\.secondaryText))
        #expect(cues.map(\.startMs) == before.map(\.startMs))
        #expect(cues.map(\.endMs) == before.map(\.endMs))
        print("Realigned captions", cues.indices.filter { cues[$0] != before[$0] })
        let result = SubtitlePolisher.renderASS(cues, bilingual: true, allowCombinedText: false)
        try Data(result.utf8).write(to: output, options: .withoutOverwriting)
    }
}
