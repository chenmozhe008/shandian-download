import Foundation
import Testing
@testable import Shandian

struct SubtitleReadableLayoutTests {
    typealias Cue = SubtitlePolisher.Cue
    let previous = "our goal is to bring this service"
    let source = "to every American by the summer of 2027's travel season."
    let old = "到 2027 年夏季旅行季时 将这项服务带给每一位美国人"
    let short = "2027 年暑期出游季前 惠及全美民众"

    @Test func shortensTheActualDeadlineWithoutDroppingYearOrUniversalScope() {
        let cues: [Cue] = [
            .init(startMs: 49680, endMs: 51800, text: "我们的目标是让这项服务", secondaryText: previous),
            .init(startMs: 51840, endMs: 56480, text: old, secondaryText: source)
        ]
        let next = SubtitleMeaningLayout.apply(sources: [previous, source], to: cues)
        #expect(next[1].text == short)
        #expect(next[1].startMs == 51840 && next[1].endMs == 56480)
        #expect(next[1].secondaryText == source)
        let ass = SubtitlePolisher.renderASS(next, bilingual: true, allowCombinedText: false)
        let line = ass.components(separatedBy: "\n").first { $0.contains(short) } ?? ""
        #expect(line.components(separatedBy: #"\N"#).count == 2)
        #expect(!ass.contains(#"\fscx"#))
        #expect(SubtitleMeaningLayout.apply(sources: ["Another sentence", source], to: cues)[1].text == old)
    }

    @Test func unknownLongLinesWrapAtOriginalSizeAndPreserveEveryChineseCharacter() {
        let text = "我们会把这个需要看很多次才能读完的句子原样显示给所有读者而不是把原本清楚的字形压成又瘦又窄的形状"
        let cue = Cue(startMs: 300, endMs: 5300, text: text, secondaryText: "Long text keeps its original type size.")
        let ass = SubtitlePolisher.renderASS([cue], bilingual: true, allowCombinedText: false)
        let row = ass.components(separatedBy: "\n").first { $0.hasPrefix("Dialogue:") } ?? ""
        #expect(ass.contains("Style: Default,PingFang SC,70,"))
        #expect(!row.contains(#"\fscx"#))
        let ch = row.components(separatedBy: #"\N{\rSecondary}"#).first ?? ""
        let lastColumn = ch.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false).last
        #expect(lastColumn?.replacingOccurrences(of: #"\N"#, with: "") == text)
        #expect(ch.contains(#"\N"#))
        #expect(row.contains("0:00:00.30,0:00:05.30"))
        let narrow = SubtitlePolisher.renderASS([cue], bilingual: true, allowCombinedText: false, presentationWidth: 600)
        #expect(narrow.contains("Style: Default,PingFang SC,40,"))
        #expect(!narrow.contains(#"\fscx"#))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_READABLE_QA_DIR"] != nil))
    func rendersReviewCopyOfExactDownloadedSubtitle() throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SHANDIAN_READABLE_QA_DIR"]))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let input = home.appendingPathComponent("Downloads/符合条件的美国人可在线首次申领护照 - Secretary Marco Rubio.zh-en.ass")
        let before = try Data(contentsOf: input)
        let original = SubtitlePolisher.parseASSPlainText(String(decoding: before, as: UTF8.self))
        let cues = original.map { cue -> Cue in
            let parts = cue.text.split(separator: "\n", maxSplits: 1).map(String.init)
            var item = cue
            item.text = parts[0]
            if parts.count > 1 { item.secondaryText = parts[1] }
            return item
        }
        let reviewed = SubtitleMeaningLayout.apply(sources: cues.map { $0.secondaryText ?? $0.text }, to: cues)
        let target = try #require(reviewed.first { $0.startMs == 51840 })
        #expect(target.text == short)
        #expect(target.endMs == 56480)
        let result = SubtitlePolisher.renderASS(reviewed, bilingual: true, allowCombinedText: false)
        #expect(!result.contains(#"\fscx"#))
        #expect(try Data(contentsOf: input) == before)
        try Data(result.utf8).write(to: output.appendingPathComponent("Rubio-原字号复核.ass"), options: .atomic)
    }
}
