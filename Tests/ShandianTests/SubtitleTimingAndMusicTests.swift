import Foundation
import Testing
@testable import Shandian

struct SubtitleTimingAndMusicTests {
    typealias Cue = SubtitlePolisher.Cue

    @Test func clipsRollingOverlapToTheNextCueWithoutMovingStartsOrTouchingPositionedText() {
        let cues: [Cue] = [
            .init(startMs: 0, endMs: 4_000, text: "Git [music] tracks your changes."),
            .init(startMs: 1_000, endMs: 5_000, text: "TOP", alignment: 8),
            .init(startMs: 2_000, endMs: 7_000, text: "[Music continues]"),
            .init(startMs: 6_000, endMs: 7_200, text: "Now we can commit.")
        ]
        let result = SubtitlePolisher.prepareTranslationCues(cues, resolveRollingOverlap: true)
        #expect(result.map(\.startMs) == [0, 1000, 6000])
        #expect(result.map(\.endMs) == [2000, 5000, 7200])
        #expect(result.map(\.text) == ["Git tracks your changes.", "TOP", "Now we can commit."])
        #expect(SubtitlePolisher.prepareTranslationCues(cues, resolveRollingOverlap: false)[0].endMs == 4000)
    }

    @Test func stripsExplicitMusicNotDialogueLyricsOrOtherAccessibilityText() {
        for text in ["[Music]", "(Background music playing)", "【背景音乐响起】", "♪ ♫", "[MUSIC FADES OUT]"] {
            #expect(SubtitlePolisher.withoutMusicMarkers(text).isEmpty)
        }
        #expect(SubtitlePolisher.withoutMusicMarkers("I study music theory.") == "I study music theory.")
        #expect(SubtitlePolisher.withoutMusicMarkers("♪ These are the lyrics ♪") == "♪ These are the lyrics ♪")
        #expect(SubtitlePolisher.withoutMusicMarkers("[Applause]") == "[Applause]")
        #expect(SubtitlePolisher.withoutMusicMarkers("That was [music] excellent.") == "That was excellent.")
        #expect(SubtitlePolisher.withoutMusicMarkers("音乐很重要") == "音乐很重要")
    }

    @Test func englishFallbackWrapsWithoutDistortingFontOrPretendingToBeBilingual() {
        let result = SubtitlePolisher.renderASS([
            .init(startMs: 0, endMs: 4000,
                  text: "A long English sentence that cannot be translated right now must not suddenly appear on multiple lines.")
        ], bilingual: true, allowCombinedText: false)
        let event = result.components(separatedBy: "\n").first { $0.hasPrefix("Dialogue:") }
        #expect(event?.contains(#"\N"#) == true)
        #expect(event?.contains(#"\fscx"#) == false)
        #expect(event?.contains("Secondary") == false)
    }

    @Test func stronglyExpandedTranslationGetsIntoLocalReviewBudget() {
        let base = "best coding model ever, especially for"
        let spilled = "我们最好的编码模型 尤其适合代码迁移和前端开发 能创造出风格创意十足的网站和应用"
        #expect(SubtitlePolisher.findProblematicTranslationIndices(sources: [base], translations: [spilled],
            bilingual: false, limit: 3, durationsMs: [2360], minimumSeverity: 4) == [0])
        #expect(SubtitlePolisher.findProblematicTranslationIndices(sources: [base], translations: ["是我们最强的编程模型"],
            bilingual: false, limit: 3, durationsMs: [2360], minimumSeverity: 4).isEmpty)
    }

    @Test func restoresMeaningOnlyWhenNeighboringEnglishMatches() {
        let source = ["It's better at keeping track of", "important details over long", "projects and connecting information",
                      "that are as stylistically creative as", "they are functional."]
        let chinese = ["它在跟踪", "长期项目中", "连接信息", "它们在功能上的表现同样出色", "它们是实用的"]
        let cues: [Cue] = source.indices.map { i in
            .init(startMs: i * 2300, endMs: (i + 1) * 2300, text: chinese[i], secondaryText: source[i])
        }
        let result = SubtitleMeaningLayout.apply(sources: source, to: cues)
        #expect(result[1].text == "长期项目中的关键细节")
        #expect(result[3].text == "这些作品既有鲜明风格")
        #expect(result[4].text == "也同样实用")
        #expect(result.map(\.startMs) == cues.map(\.startMs))
        #expect(result.map(\.secondaryText) == cues.map(\.secondaryText))
        var different = cues
        different[4].secondaryText = "this is a different sentence"
        #expect(SubtitleMeaningLayout.apply(sources: source, to: different)[3].text == chinese[3])
    }

    @Test func realDownloadsReplayWithoutRetranslationOrOverwritingOriginals() throws {
        guard let output = ProcessInfo.processInfo.environment["SHANDIAN_SUBTITLE_TIMING_QA_DIR"] else { return }
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let rows = [
            ("Astra", "Introducing GPT-6.3 Astra/Introducing GPT-6.3 Astra.zh-en.ass"),
            ("Git", "Git and Github Explained in 7 Minutes ｜ Git and Github Tutorial (2026)/Git and Github Explained in 7 Minutes ｜ Git and Github Tutorial (2026).zh-en.ass"),
            ("Rubio", "美国人民将能申请 - Secretary Marco Rubio.zh-en.ass")
        ]
        for (name, location) in rows {
            let source = try String(contentsOf: downloads.appendingPathComponent(location), encoding: .utf8)
            let old = SubtitlePolisher.parseASSPlainText(source).map { event in
                var cue = event
                let parts = event.text.split(separator: "\n", maxSplits: 1).map(String.init)
                cue.text = parts[0]
                if parts.count == 2 { cue.secondaryText = parts[1] }
                return cue
            }
            let clean = SubtitlePolisher.prepareTranslationCues(old, resolveRollingOverlap: true)
            let rendered = SubtitlePolisher.renderASS(clean, bilingual: true, allowCombinedText: false)
            let wrote = try #require(rendered.data(using: .utf8))
            try wrote.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + "-复核.ass"), options: .atomic)
            let rowOverlap = { (cues: [Cue]) in
                zip(cues, cues.dropFirst()).filter { $0.endMs > $1.startMs }.count
            }
            let parsed = SubtitlePolisher.parseASSPlainText(rendered)
            print("真实样本 \(name)：\(old.count) → \(clean.count) 条，重叠 \(rowOverlap(old)) → \(rowOverlap(parsed))")
            #expect(rowOverlap(parsed) == 0)
            #expect(!rendered.contains("[music]"))
            #expect(!rendered.contains("[音乐]"))
            if name == "Rubio" { #expect(clean == old) }
        }
    }

    @Test func translateWithInjectedModelDoesNotPassMusicAndPreservesSourceFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = """
        1
        00:00:00,000 --> 00:00:04,000
        We are testing this video [music] right now.

        2
        00:00:02,000 --> 00:00:06,000
        [Music continues]

        3
        00:00:06,000 --> 00:00:08,000
        We can compare the timing now.

        """
        let sub = dir.appendingPathComponent("Fixture.en.srt")
        try Data(original.utf8).write(to: sub)
        let video = dir.appendingPathComponent("Fixture.mp4")
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.bilingual = true
        let result = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate,
            chineseEnglish: true, aiTranslator: { batch, _, _ in
                #expect(batch.allSatisfy { !$0.localizedCaseInsensitiveContains("[music") })
                return (batch.map { _ in "现在我们可以对照时间了" }, true)
            })
        let output = try #require(result?.outputURL)
        let rendered = try String(contentsOf: output, encoding: .utf8)
        #expect(rendered.contains("0:00:00.00,0:00:02.00"))
        #expect(!rendered.contains("[music]"))
        #expect(try String(contentsOf: sub, encoding: .utf8) == original)
    }
}
