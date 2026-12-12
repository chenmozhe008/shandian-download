import Foundation
import Testing
@testable import Shandian

struct TwoVideoSubtitleAcceptanceQA {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_FINAL_QA_DIR"] != nil))
    func realLocalModelExportsAstraAndRubio() async throws {
        let out = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SHANDIAN_FINAL_QA_DIR"]))
        let allSamples: [String] = ["Astra", "Rubio"]
        let selected = ProcessInfo.processInfo.environment["SHANDIAN_FINAL_QA_SAMPLE"]
        let samples = allSamples.filter { name in selected.map { $0 == name } ?? true }
        for name in samples {
            let dir = out.appendingPathComponent("model-\(name)", isDirectory: true)
            let video = dir.appendingPathComponent("\(name).mp4")
            let original = dir.appendingPathComponent("\(name).en.srt")
            let snapshot = try Data(contentsOf: original)
            var config = SubtitlePolishConfig()
            config.aiEnabled = true
            config.provider = .ollama
            config.model = "qwen3:8b"
            config.bilingual = true
            config.verifiesPublicSubtitleTerms = false
            config.allowsDeepSeekSubtitleReview = false
            let start = Date()
            let job = await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate)
            let output = try #require(job?.outputURL)
            let content = try String(contentsOf: output, encoding: .utf8)
            let result = SubtitlePolisher.parseASSPlainText(content)
            let target = SubtitlePolisher.prepareTranslationCues(
                SubtitlePolisher.parse(String(decoding: snapshot, as: UTF8.self)), resolveRollingOverlap: true
            )
            let paired = result.filter { $0.text.contains("\n") }.count
            print("REAL LOCAL \(name): \(String(format: "%.1f", Date().timeIntervalSince(start)))s status=\(job?.status.rawValue ?? "nil") paired=\(paired)/\(target.count)")
            #expect(result.count == target.count)
            #expect(result.map(\.startMs) == target.map { $0.startMs / 10 * 10 })
            #expect(result.map(\.endMs) == target.map { $0.endMs / 10 * 10 })
            #expect(zip(result, result.dropFirst()).allSatisfy { $0.endMs <= $1.startMs })
            #expect(!content.contains(#"\fscx"#))
            #expect(paired == target.count)
            #expect(job?.status == .success)
            #expect(try Data(contentsOf: original) == snapshot)
            #expect(!content.localizedCaseInsensitiveContains("[music]"))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_FINAL_REPLAY_DIR"] != nil))
    func replayRealAstraModelOutputThroughNewFinalCheck() throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SHANDIAN_FINAL_REPLAY_DIR"]))
        let output = root.appendingPathComponent("model-Astra/Astra.zh-en.ass")
        let body = try String(contentsOf: output, encoding: .utf8)
        let parsed = SubtitlePolisher.parseASSPlainText(body)
        let paired: [SubtitlePolisher.Cue] = try parsed.map { cue in
            let parts = cue.text.components(separatedBy: "\n")
            #expect(parts.count == 2)
            return .init(startMs: cue.startMs, endMs: cue.endMs, text: try #require(parts.first), secondaryText: parts.last)
        }
        let sources = paired.map { $0.secondaryText ?? "" }
        let result = SubtitleMeaningLayout.apply(sources: sources, to: paired)
        #expect(result.count == 41)
        #expect(result.first(where: { $0.startMs == 34840 })?.text.contains("关键细节") == true)
        #expect(result.first(where: { $0.startMs == 48520 })?.text.contains("风格") == true)
        #expect(result.map(\.startMs) == paired.map(\.startMs))
        #expect(result.map(\.secondaryText) == paired.map(\.secondaryText))
        let ass = SubtitlePolisher.renderASS(result, bilingual: true, allowCombinedText: false)
        try Data(ass.utf8).write(to: root.appendingPathComponent("Astra-模型补校.ass"), options: .atomic)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_FINAL_REPLAY_DIR"] != nil))
    func replayRubiosSwappedPairUsingRealVideoAndTwoFrameEvidence() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SHANDIAN_FINAL_REPLAY_DIR"]))
        let mp4 = root.appendingPathComponent("model-Rubio/Rubio.mp4")
        let raw = root.appendingPathComponent("model-Rubio/Rubio.zh-en.ass")
        let rawBody = try String(contentsOf: raw, encoding: .utf8)
        let originals = SubtitlePolisher.parseASSPlainText(rawBody)
        let index = try #require(originals.firstIndex(where: { $0.startMs == 15640 }))
        let captured = Array(originals[index...(index + 1)])
        let chinese = captured.map { $0.text.components(separatedBy: "\n")[0] }
        let english = captured.map { $0.text.components(separatedBy: "\n")[1] }
        let addr = try #require(SubtitleSpokenURL.borrowedAddress(source: english[0], following: english[1],
                                                                target: chinese[0], nextTarget: chinese[1]))
        #expect(SubtitleSpokenURL.restoreBorrowedAddress(addr, target: chinese[0], nextTarget: chinese[1],
            frames: [["www.America.gov/passport"]]) == nil)
        let dir = root.appendingPathComponent("rubio-replay", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let movie = dir.appendingPathComponent("ReplayRubio.mp4")
        if !FileManager.default.fileExists(atPath: movie.path) { try FileManager.default.createSymbolicLink(at: movie, withDestinationURL: mp4) }
        let original = dir.appendingPathComponent("ReplayRubio.en.srt")
        let bare = captured.enumerated().map { i, cue in
            SubtitlePolisher.Cue(startMs: cue.startMs, endMs: cue.endMs, text: english[i])
        }
        let sourceData = Data(SubtitlePolisher.renderSRT(bare).utf8)
        try sourceData.write(to: original, options: .atomic)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.bilingual = true
        let result = try #require(await SubtitlePolisher.process(videoURL: movie, config: config, mode: .translate,
            chineseEnglish: true, movieSubtitleLookup: MovieSubtitleLookup(fetch: { _,_ in nil }),
            aiTranslator: { cueTexts, _, _ in
                (cueTexts.map { text in
                    guard let i = english.firstIndex(of: text) else { return text }
                    return chinese[i] + "\n" + text
                }, true)
            }))
        let output = try #require(result.outputURL)
        let rendered = try String(contentsOf: output, encoding: .utf8)
        let ordered = SubtitlePolisher.parseASSPlainText(rendered)
        #expect(ordered.count == 2)
        #expect(ordered[0].text.hasPrefix("现在符合条件的美国人可以前往"))
        #expect(ordered[0].text.contains("www.America.gov/passport"))
        #expect(ordered[1].text.hasPrefix("并申请他们的第一本美国护照"))
        #expect(ordered.map(\.startMs) == bare.map(\.startMs))
        #expect(try Data(contentsOf: original) == sourceData)
    }
}
