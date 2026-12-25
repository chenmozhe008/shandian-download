import Testing
@testable import Shandian

struct SubtitleStyleStandardTests {
    @Test func wrapsOnlyAtNaturalBoundaryAndPreservesDate() {
        let compact = "2027年暑期出游季前 惠及全美民众"
        #expect(SubtitleStyleStandard.wrapChineseOnly(compact) == compact)
        #expect(!SubtitleStyleStandard.exceedsLineTarget(compact))
        let line = "2027年暑期出游季前 惠及全美所有民众"
        let wrapped = SubtitleStyleStandard.wrapChineseOnly(line)
        #expect(wrapped == "2027年暑期出游季前\n惠及全美所有民众")
        #expect(!SubtitleStyleStandard.exceedsLineTarget(wrapped))
        #expect(SubtitleStyleStandard.exceedsLineTarget(line))
        #expect(SubtitleStyleStandard.wrapChineseOnly("请访问www.America.gov/passport") == "请访问www.America.gov/passport")
        #expect(SubtitleStyleStandard.wrapChineseOnly("-你先走\n-我等你") == "-你先走\n-我等你")
    }

    @Test func keepsEnumerationButNotTrailingPunctuation() {
        #expect(SubtitlePolisher.sanitizeChineseSubtitleLine("中国、美国，日本。") == "中国、美国 日本")
        #expect(SubtitlePolisher.sanitizeChineseSubtitleLine("中国、美国、") == "中国、美国")
    }

    @Test func sameReadingLimitForChineseOnlyAndBilingual() {
        let text = "一二三四五六七八九"
        #expect(!SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 1000, text: text)))
        #expect(SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 999, text: text)))
        #expect(SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 999, text: text, secondaryText: "test")))
        #expect(!SubtitleExportCaution.readingTooFast(.init(startMs: 0, endMs: 500, text: "An untranslated English line")))
    }
}
