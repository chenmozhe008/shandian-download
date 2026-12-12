import Testing
@testable import Shandian

struct SubtitleReviewEvidenceTests {
    @Test func findsOmissionsWrongNamesAndNeighborLeakage() {
        let sources = [
            "We saw Fomalhaut through the telescope.",
            "It can be up to seven times faster.",
            "We will finish by the summer of 2027.",
            "The footage was recorded yesterday.",
            "Grand Theft Auto is a video game.",
            "We are a few days before the launch of Grand",
            "Theft Auto, a new game.",
            "I'd go up to the doorway to check."
        ]
        let translations = [
            "我们用望远镜看到了天狼星",
            "速度快了七倍",
            "我们将在2027年完工",
            "昨天录下了侠盗猎车手的画面",
            "《侠盗猎车手》是一款游戏",
            "离发布还有几天",
            "《夺宝奇兵》是一款新游戏",
            "我会走到门边去看看"
        ]
        let flags = SubtitleReviewEvidence.flags(sources: sources, translations: translations)
        #expect(flags == [true, true, true, true, false, false, true, false])
        let shortlist = SubtitlePolisher.findProblematicTranslationIndices(sources: sources,
            translations: translations, bilingual: false, limit: 3, minimumSeverity: 4)
        #expect(shortlist == [0, 1, 2])
    }

    @Test func flagsCollapsedQuestionBoundaryAndGuidesMissingLimit() {
        let source = ["I really enjoyed it did you notice", "It is up to seven times faster.",
                      "I'd go up to the doorway.", "Grand Theft Auto will be out soon."]
        let translations = ["我真的很喜欢它你注意到了吗", "速度快了七倍", "我会走到门边", "侠盗猎车手很快发布"]
        #expect(SubtitleReviewEvidence.flags(sources: source, translations: translations) == [true, true, false, false])
        #expect(SubtitleReviewEvidence.glossary(source: source[1], previous: nil).first?.hasPrefix("up to = 最多") == true)
        #expect(SubtitleReviewEvidence.glossary(source: source[2], previous: nil).isEmpty)
        #expect(SubtitleReviewEvidence.glossary(source: "Theft Auto will be out soon.", previous: "The launch of Grand")
            == ["grand theft auto = 侠盗猎车手"])
    }

    @Test func keepsValidAliasesAndOrdinarySpeech() {
        let sources = ["We saw Fomalhaut.", "I saw Resident Evil.", "Grand Theft Auto.",
            "At least ten people came.", "Up to 7 times faster.", "In the summer of 2027, we will finish."]
        let translations = ["我们看见了北落師門", "我看过《惡靈古堡》", "侠盗猎车手",
            "来了10人以上", "速度最高可达7倍", "我们将在2027年夏天完成"]
        #expect(SubtitleReviewEvidence.flags(sources: sources, translations: translations).allSatisfy { !$0 })
    }
}
