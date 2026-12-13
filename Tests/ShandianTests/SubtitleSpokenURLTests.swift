import Foundation
import Testing
@testable import Shandian

struct SubtitleSpokenURLTests {
    private let source = "eligible Americans can now go to America.gov backslash passport"
    private let translation = "符合条件的美国人现在可以前往美国官网 slash 护照页面"
    private let onScreen = "www.America.gov/passport"

    @Test func verifiesTwoDistinctFramesAndPreservesMainClause() throws {
        let proposal = try #require(SubtitleSpokenURL.candidate(source: source, target: translation))
        #expect(SubtitleExportCaution.needsReview(source: source, target: translation))
        #expect(SubtitleSpokenURL.apply(translation, using: proposal, frames: [[onScreen], [onScreen]]) ==
                 "符合条件的美国人现在可以前往 " + onScreen)
        for untrusted in [
            [[onScreen]], [[onScreen, onScreen]],
            [[onScreen, "example.org/help"], [onScreen, "example.org/help"]],
            [["other.gov/passport"], ["other.gov/passport"]],
            [["www.America.gov/pass"], ["www.America.gov/pass"]],
            [["www.America.gov/Passport"], ["www.America.gov/Passport"]],
            [["www.America.gov/passport?source=foo"], ["www.America.gov/passport?source=foo"]],
            [["www.America.gov/passport/"], ["www.America.gov/passport/"]],
            [["www.America.gov/ passport"], ["www.America.gov/ passport"]],
            [["www.America.gov"], ["/passport"]],
        ] {
            #expect(SubtitleSpokenURL.apply(translation, using: proposal, frames: untrusted) == nil)
        }
    }

    @Test func protectsCorrectURLsPunctuationAndDialogue() {
        #expect(SubtitleSpokenURL.candidate(source: source, target: "请前往 www.America.gov/passport。") == nil)
        #expect(SubtitleSpokenURL.candidate(source: source, target: "请访问 example.org slash 护照") == nil)
        #expect(SubtitleSpokenURL.candidate(source: source, target: "请前往美国官网 slash 护照办理") == nil)
        #expect(SubtitleSpokenURL.candidate(source: source, target: "请前往美国官网 slash 护照\n我们等你") == nil)
        #expect(SubtitleSpokenURL.candidate(source: "Fold your coat slash rainwear.", target: "外套／雨衣") == nil)
        #expect(SubtitleSpokenURL.candidate(source: "A slash in shell: use /foo", target: "在命令行使用斜杠。") == nil)
    }

    @Test func auditsExportWithoutChangingSizeOrOrdinaryFallback() {
        let cue = SubtitlePolisher.Cue(startMs: 15640, endMs: 19300, text: "请前往 " + onScreen, secondaryText: source)
        let good = SubtitlePolisher.renderASS([cue], bilingual: true)
        #expect(good.contains("Style: Default,PingFang SC,70,"))
        #expect(good.contains("Style: Secondary,Helvetica Neue,44,"))
        #expect(SubtitleASSAudit.reviewTimes(in: good, expected: [cue]).isEmpty)
        #expect(SubtitleASSAudit.reviewTimes(in: good.replacingOccurrences(of: #"\N{\rSecondary}"#, with: #"\N{\rSecondary}{\fscx80}"#), expected: [cue]) == [15640])
        #expect(SubtitleASSAudit.reviewTimes(in: good.replacingOccurrences(of: #"\N{\rSecondary}"#, with: #"\N{\rSecondary}{\fscx65}"#), expected: [cue]) == [15640])
        #expect(SubtitleASSAudit.reviewTimes(in: good.replacingOccurrences(of: #"\N{"#, with: #"\N\N{"#), expected: [cue]) == [15640])
        #expect(SubtitleASSAudit.reviewTimes(in: good.replacingOccurrences(of: "0:00:15.64", with: "0:00:15.60"), expected: [cue]) == [15640])
    }

    @Test func realAVVisionAndAppExportQA() async throws {
        guard let input = ProcessInfo.processInfo.environment["SHANDIAN_QA_RUBIO"],
              let output = ProcessInfo.processInfo.environment["SHANDIAN_QA_URL_OUT"] else { return }
        let assets = URL(fileURLWithPath: output).standardizedFileURL
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let movie = assets.appendingPathComponent("url-qa.mp4")
        if !FileManager.default.fileExists(atPath: movie.path) {
            try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: URL(fileURLWithPath: input))
        }
        let sourceFile = assets.appendingPathComponent("url-qa.en.srt")
        let raw = "1\n00:00:15,640 --> 00:00:19,300\n" + source + "\n"
        try Data(raw.utf8).write(to: sourceFile)
        let start = ContinuousClock.now
        let frames = await SubtitleSpokenURL.scan(movie, endingAt: 19300)
        #expect(frames.count >= 2)
        let candidate = try #require(SubtitleSpokenURL.candidate(source: source, target: translation))
        print("Rubio local frames: \(frames.count), exact verified link: \(SubtitleSpokenURL.verifiedAddress(for: candidate.address, frames: frames) ?? "NONE"); scan \(start.duration(to: .now))")
        #expect(SubtitleSpokenURL.verifiedAddress(for: candidate.address, frames: frames) == onScreen)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.bilingual = true
        let result = try #require(await SubtitlePolisher.process(videoURL: movie, config: config, mode: .translate,
            movieSubtitleLookup: MovieSubtitleLookup(fetch: { _,_ in nil }),
            aiTranslator: { inputs,_,_ in (inputs.map { translation + "\n" + $0 }, true) }))
        let text = try String(contentsOf: assets.appendingPathComponent("url-qa.zh-en.ass"), encoding: .utf8)
        #expect(text.contains(onScreen))
        #expect(text.contains(source))
        #expect(text.contains("0:00:15.64,0:00:19.30"))
        #expect(!text.contains("美国官网 slash 护照页面"))
        #expect(!result.message.contains("0:15"))
        #expect(result.status == .success && result.playsTranslationSound)
        #expect(try String(contentsOf: sourceFile, encoding: .utf8) == raw)
    }
}
