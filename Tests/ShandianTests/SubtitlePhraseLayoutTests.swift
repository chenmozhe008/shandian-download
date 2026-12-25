import Foundation
import Testing
@testable import Shandian

struct SubtitlePhraseLayoutTests {
    typealias Cue = SubtitlePolisher.Cue
    func source() -> [Cue] {
        let words = ["I can see", "a little light", "near the river.", "I thought", "we could start", "tomorrow morning."]
        return (0..<18).map { i in
            Cue(startMs: i*1100, endMs: i*1100+1050, text: words[i%words.count])
        }
    }

    @Test func groupsOnlyConsecutiveWordsWithoutChangingOuterTiming() {
        let input = source()
        let result = SubtitlePhraseLayout.joinFragments(input, presentationWidth: 1920)
        #expect(result.count == 6)
        #expect(result.map(\.text).joined(separator: " ") == input.map(\.text).joined(separator: " "))
        #expect(result.first?.startMs == 0 && result.first?.endMs == 3250)
        #expect(result.last?.endMs == input.last?.endMs)
        #expect(result.allSatisfy { $0.endMs - $0.startMs <= 4800 })
    }

    @Test func protectsSpeakersPausesOverlapsPositionAndNarrowFrames() {
        var input = source()
        input[1].text = "- Who?\n- Me."
        input[4].alignment = 8
        input[7].text = "[Applause]"
        input[10].endMs -= 600
        let result = SubtitlePhraseLayout.joinFragments(input, presentationWidth: 1920)
        #expect(result.contains(input[1]))
        #expect(result.contains(input[4]))
        #expect(result.contains(input[7]))
        #expect(result.contains { $0.startMs == input[11].startMs })
        #expect(SubtitlePhraseLayout.joinFragments(input, presentationWidth: 608) == input)
        input[1].startMs = 800
        #expect(SubtitlePhraseLayout.joinFragments(input, presentationWidth: 1920) == input)
    }

    @Test func ordinarySentencesStaySeparate() {
        let input = source().map { Cue(startMs: $0.startMs, endMs: $0.endMs, text: "Keep this sentence.") }
        #expect(SubtitlePhraseLayout.joinFragments(input, presentationWidth: 1920) == input)
    }

    @Test func missingCommandsAndNegativeConditionsAreReviewSignals() {
        #expect(SubtitleReviewEvidence.restoreCommand("使用 goal 即可", source: "Use /goal here.") == "使用 /goal 即可")
        #expect(SubtitleReviewEvidence.restoreCommand("打开 /tmp/goal", source: "Use /goal here.") == "打开 /tmp/goal")
        #expect(SubtitleReviewEvidence.flags(sources: ["without dropping a single test."], translations: ["没有测试失败"]) == [true])
        let sources = ["Use /goal here.", "Use /plan here.", "See https://example.test/plan or /tmp/a.txt",
                       "without dropping a single test.", "without removing any pages."]
        let targets = ["使用目标模式", "这里用 /plan", "查看网址或文件", "节省了一些开销", "所有页面都保留了"]
        #expect(SubtitleReviewEvidence.flags(sources: sources, translations: targets) == [true,false,false,true,false])
    }

    @Test func noIsolatedSuffixOrBrokenName() throws {
        let line = "你可以在 Google Play Store 和 App Store 下载它们"
        let cue = Cue(startMs: 0, endMs: 3100, text: line, secondaryText: "You can download them here.")
        let ass = SubtitlePolisher.renderASS([cue], bilingual: true)
        let text = try #require(ass.components(separatedBy: ",0,0,0,,").last?.components(separatedBy: #"\N{\rSecondary}"#).first)
        let lines = text.components(separatedBy: #"\N"#)
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.count > 3 })
        #expect(text.contains("Google Play Store") && text.contains("App Store"))
        #expect(lines.joined().filter { !$0.isWhitespace } == line.filter { !$0.isWhitespace })
    }
}

extension SubtitlePhraseLayoutTests {
    @Test func protectsCutsCommandsNumbersAndNegation() {
        var input = source()
        input[1].text = "for 48 hours"
        input[4].text = "without losing any data"
        input[7].text = "with /goal"
        let result = SubtitlePhraseLayout.joinFragments(input, presentationWidth: 1920, cuts: [input[10].startMs])
        for i in [1, 4, 7, 10] {
            #expect(result.contains { $0.startMs == input[i].startMs })
        }
        #expect(SubtitleShotCheck.isCut([4, 5, 6], [202, 210, 208]))
        #expect(!SubtitleShotCheck.isCut([4, 5, 6], [8, 9, 13]))
        #expect(!SubtitleShotCheck.isCut([], []))
        #expect(!SubtitleShotCheck.isCut([0, 0, 250, 250], [250, 250, 0, 0]))
        #expect(result.count < input.count)
    }

    @Test func usesHalfWidthBudgetsEvenForSparseRetries() {
        #expect(SubtitleStyleStandard.halfUnits("字幕 AI?") == 8)
        #expect(!SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 1000, text: "一二三四五六七八AI")))
        #expect(SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 1000, text: "一二三四五六七八 AI")))
        let cues = [Cue(startMs: 0, endMs: 800, text: "Hey."), Cue(startMs: 900, endMs: 4000, text: "A long sentence.")]
        let plan = SubtitleTranslationPlan(genre: .general, width: 608, cues: cues)
        #expect(plan.budgets == [7, 12])
        #expect(plan.selecting([1, 0]).guidance(groups: [["x","y"], ["z"]]).contains("6、6、7"))
        #expect(SubtitleTranslationPlan(genre: .general, width: 1920, cues: cues).budgets == [7,16])
    }

    @Test func genreAndPreferencesRemainOffline() throws {
        let automatic = SubtitleGenre.automatic
        #expect(automatic.resolved(title: "Series.S01E06.mp4", sources: ["Open the API and SDK"]) == .dialogue)
        #expect(automatic.resolved(title: "For developers", sources: ["Fix the CI pipeline"]) == .tutorial)
        #expect(automatic.resolved(title: "Actor Interview", sources: ["I love that movie."]) == .interview)
        #expect(SubtitleGenre.dialogue.resolved(title: "Developer tutorial", sources: []) == .dialogue)
        #expect(SubtitleGenre.tutorial.terms(for: ["A table of contents."]) == ["table of contents = 目录"])
        #expect(SubtitleGenre.dialogue.terms(for: ["A table of contents."]).isEmpty)
        var config = SubtitlePolishConfig()
        config.provider = .ollama
        config.genre = .interview
        config.detailedSubtitles = false
        let roundTrip = try JSONDecoder().decode(SubtitlePolishConfig.self, from: JSONEncoder().encode(config))
        let run = try #require(roundTrip.forServiceRequest(using: nil))
        #expect(run.genre == .interview && !run.detailed)
        #expect(run.allowsDeepSeekSubtitleReview == false && run.verifiesPublicSubtitleTerms == false)
        #expect(SubtitlePolishConfig().detailed)
    }

    @Test func checksOmittedPercentagesAndRepeatedPhrases() {
        let src = ["It took 38% less time.", "We decided to do it.", "Then we worked.", "Then we worked."]
        let dst = ["花的时间少了", "我们决定现在就行动", "我们决定现在就行动 然后开始工作", "我们决定现在就行动 然后开始工作"]
        #expect(SubtitleReviewEvidence.flags(sources: src, translations: dst) == [true, false, true, false])
        #expect(SubtitleReviewEvidence.missingFigures(in: "快了 38％", source: src[0]).isEmpty)
        #expect(SubtitleReviewEvidence.missingFigures(in: "持续了148小时", source: "for 48 hours") == ["48"])
        #expect(SubtitleReviewEvidence.missingFigures(in: "2.5 万人", source: "25000 people").isEmpty)
    }

    @Test func flagsThreeRowsAndShowsSeparateReviewDetails() {
        let cue = Cue(startMs: 43210, endMs: 45000, text: "每个测试都要跑", secondaryText: "Run every test.")
        let ass = SubtitlePolisher.renderASS([cue], bilingual: true)
        let extra = ass.replacingOccurrences(of: "每个测试", with: #"每个\N测试"#)
        #expect(SubtitleASSAudit.reviewTimes(in: extra, expected: [cue]) == [43210])
        let message = SubtitleExportCaution.appending(to: "完成", sources: ["Use /goal."], cues: [cue], details: true)
        #expect(message.contains("00:43"))
        #expect(SubtitleExportCaution.compactDisplay(message) == message)
    }
}

extension SubtitlePhraseLayoutTests {
    @Test func correctsOnlyMirroredEvidenceWithoutMovingOriginalsOrTimes() {
        let source = ["Luckily, Astra caught that,", "wrote a small script and checked both layouts again."]
        let a = Cue(startMs: 114502, endMs: 116214, text: "编写了一个小脚本并重新检查了两种布局", secondaryText: source[0])
        let b = Cue(startMs: 116214, endMs: 119372, text: "幸运的是 Astra 捕捉到了这一点", secondaryText: source[1])
        var pair = [a, b]
        SubtitleCueAlignment.repair(&pair, sources: source, genre: .tutorial)
        #expect(pair.map(\.text) == [b.text, a.text])
        #expect(pair.map(\.secondaryText) == source.map { Optional($0) })
        #expect(pair.map(\.startMs) == [114502,116214] && pair.map(\.endMs) == [116214,119372])
        SubtitleCueAlignment.repair(&pair, sources: source, genre: .tutorial)
        #expect(pair.map(\.text) == [b.text, a.text])
        for kind in 0..<5 {
            var unchanged = [a, b]
            switch kind {
            case 0: unchanged[1].startMs += 400
            case 1: unchanged[0].alignment = 8
            case 2: unchanged[0].text = "她发现了问题"
            case 3: unchanged[0].text = "Astra 重查了布局"
            default: break
            }
            var copy = unchanged
            SubtitleCueAlignment.repair(&copy, sources: source, genre: kind == 4 ? .dialogue : .tutorial)
            #expect(copy == unchanged)
        }
        #expect(SubtitleReviewEvidence.missingFigures(in: "减少 10% 到 15%", source: "cut 10 to 15%").isEmpty)
        #expect(!SubtitleReviewEvidence.missingFigures(in: "减少 10% 到 18%", source: "cut 10 to 15%").isEmpty)
    }
}

extension SubtitlePhraseLayoutTests {
    @Test func percentageNeedsADirectionEvenWhenTheFigureSurvives() {
        let src = "almost 12% less HTML."
        let before = "近 12% 的 HTML 代码"
        let fixed = SubtitleComparison.restoreDirection(before, source: src)
        #expect(fixed == "HTML 代码减少了近 12%")
        #expect(SubtitleComparison.restoreDirection("约 15% 的 JSON 文件", source: "about 15% more JSON.") == "JSON 文件增加了约 15%")
        #expect(SubtitleReviewEvidence.flags(sources: [src,src,"use 12% more RAM.","12% of RAM."],
            translations: [before,fixed,"使用 12% 的 RAM","12% 的 RAM"]) == [true,false,true,false])
        for text in ["HTML 少了近 12%", "近 15% 的 HTML 代码", "近 12% 的其他代码", "近 12% 的 HTML 文件已删除"] {
            #expect(SubtitleComparison.restoreDirection(text, source: src) == text)
        }
        #expect(SubtitleComparison.restoreDirection(before, source: "almost 12% of HTML.") == before)
    }
}
