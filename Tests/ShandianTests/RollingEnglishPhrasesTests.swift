import XCTest
@testable import Shandian

final class RollingEnglishPhrasesTests: XCTestCase {
    private let lines = ["Our workshop can turn", "rough field sketches into", "precise plans for builders.", "NARRATOR: We also test", "weather limits on bridges.", "The next study ran", "in May."]
    private func track(overlap: Int) -> [SubtitlePolisher.Cue] {
        lines.enumerated().map { i, line in
            .init(startMs: i * 1800, endMs: (i + 1) * 1800 + overlap, text: line)
        }
    }
    func testOverlappingEnglishBecomesPairedPhrases() {
        let raw = track(overlap: 900)
        let result = RollingEnglishPhrases.join(SubtitlePolisher.prepareTranslationCues(raw, resolveRollingOverlap: true), original: raw)
        XCTAssertTrue(result.didJoin)
        XCTAssertEqual(result.cues.first?.text, "Our workshop can turn rough field sketches into precise plans for builders.")
        XCTAssertEqual(result.cues.first?.startMs, 0)
        XCTAssertEqual(result.cues.first?.endMs, 5400)
        XCTAssertEqual(result.cues[1].text, lines[3])
        XCTAssertEqual(result.cues[2].text, lines[4])
        XCTAssertEqual(result.cues.last?.text, "The next study ran in May.")
    }
    func testRemoveModelControlSuffixOnlyWhenItWasNotInSource() {
        XCTAssertEqual(RollingEnglishPhrases.cleanModelControlSuffix("介绍新功能 /no/translate", source: "Introducing the feature"), "介绍新功能")
        let normalized = SubtitlePolisher.sanitizeChineseSubtitleLine("介绍新功能 /no/translate。")
        XCTAssertEqual(RollingEnglishPhrases.cleanModelControlSuffix(normalized, source: "Introducing the feature"), "介绍新功能")
        XCTAssertEqual(RollingEnglishPhrases.cleanModelControlSuffix("输入 /no_think", source: "Type /no_think"), "输入 /no_think")
        XCTAssertEqual(RollingEnglishPhrases.cleanModelControlSuffix("打开 example.com/think", source: "Open the site"), "打开 example.com/think")
    }

    func testOrdinaryTrackUntouched() {
        let raw = track(overlap: 0)
        let result = RollingEnglishPhrases.join(raw, original: raw)
        XCTAssertFalse(result.didJoin)
        XCTAssertEqual(result.cues.map(\.text), lines)
        XCTAssertEqual(result.cues.map(\.endMs), raw.map(\.endMs))
    }
    func testNoJoiningAcrossARealGapOrACompleteSentence() {
        let raw = track(overlap: 950)
        var cleaned = SubtitlePolisher.prepareTranslationCues(raw, resolveRollingOverlap: true)
        cleaned[0].endMs -= 600
        cleaned[5].text += "."
        let result = RollingEnglishPhrases.join(cleaned, original: raw)
        XCTAssertEqual(result.cues.first?.text, lines[0])
        XCTAssertEqual(result.cues.last?.text, lines.last)
        XCTAssertTrue(zip(result.cues, result.cues.dropFirst()).allSatisfy { $0.endMs <= $1.startMs })
    }
}
