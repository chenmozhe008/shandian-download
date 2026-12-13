import Foundation
import Testing
@testable import Shandian

struct SubtitlePlaybackTests {
    @Test func downloadedTrackOnlyMovesAfterVerifiedExport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("Test.mp4")
        let source = dir.appendingPathComponent("Test.en-orig.srt")
        let data = Data("1\n00:00:01,000 --> 00:00:03,000\nWhere are you?\n".utf8)
        try data.write(to: source)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.bilingual = true
        let reply = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate,
            aiTranslator: { batch, _, _ in (batch.map { "你在哪？\n" + $0 }, true) })
        let output = try #require(reply?.outputURL)
        try Data("edited".utf8).write(to: source)
        SubtitlePolisher.organizeDownloadedOriginal(video: video, source: source, output: output)
        #expect(try String(contentsOf: source, encoding: .utf8) == "edited")
        try data.write(to: source)
        SubtitlePolisher.organizeDownloadedOriginal(video: video, source: source, output: output)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("原文字幕/Test.en-orig.srt")) == data)
        #expect(SubtitlePolisher.restoreOriginal(for: video))
        #expect(try Data(contentsOf: source) == data)
    }

    @Test func addressEvidenceAndReadingTime() throws {
        let source = "eligible Americans can now go to America.gov backslash passport"
        let text = "符合条件的美国人现在可以前往美国官网美国国务院护照页面"
        let link = "www.America.gov/passport"
        let candidate = try #require(SubtitleSpokenURL.candidate(source: source, target: text))
        #expect(SubtitleSpokenURL.apply(text, using: candidate, frames: [[link]]) == nil)
        #expect(SubtitleSpokenURL.apply(text, using: candidate, frames: [[link],[link]]) == "符合条件的美国人现在可以前往 " + link)
        #expect(SubtitleExportCaution.needsReview(source: source, target: "符合条件的美国人可以线上办理"))
        let a = "This is a revolution in how Americans obtain one"
        let b = "of the most important documents they will ever own."
        let cues = [SubtitlePolisher.Cue(startMs: 24680, endMs: 27240, text: "这标志着美国人获取护照方式的一次重大革命", secondaryText: a),
                    SubtitlePolisher.Cue(startMs: 27280, endMs: 30240, text: "这是他们一生中最重要的文件之一", secondaryText: b)]
        // The actual sample is over the line target, not over the reading-speed limit.
        #expect(SubtitleStyleStandard.exceedsLineTarget(cues[0].text))
        #expect(!SubtitleExportCaution.readingTooFast(cues[0]))
        let rushed = SubtitlePolisher.Cue(startMs: 24680, endMs: 26300, text: cues[0].text, secondaryText: a)
        #expect(SubtitleExportCaution.readingTooFast(rushed))
        let result = SubtitleMeaningLayout.apply(sources: [a,b], to: cues)
        #expect(!SubtitleStyleStandard.exceedsLineTarget(result[0].text))
        #expect(!SubtitleExportCaution.readingTooFast(result[0]))
        #expect(result.map(\.secondaryText) == [a,b])
        #expect(result[1].text == cues[1].text)
    }
}
