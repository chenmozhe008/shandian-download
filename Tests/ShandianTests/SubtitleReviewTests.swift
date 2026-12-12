import Foundation
import Testing
@testable import Shandian

struct SubtitleReviewTests {
    private enum Scenario: CaseIterable {
        case accepted, alteredAmount, omittedAmount, extraCue, unavailable, disabled, missingKey, cloudPrimary
    }

    private actor Requests {
        struct Request: Sendable {
            let source: String
            let before: [String]
            let after: [String]
            let provider: SubtitlePolishConfig.Provider
        }
        var values: [Request] = []

        func append(_ value: Request) { values.append(value) }
    }

    @Test(arguments: Scenario.allCases)
    private func reviewOnlyHighRiskCuesAndKeepOriginalTiming(_ scenario: Scenario) async throws {
        let sources = [
            "Please open the control panel.",
            "Set the first threshold to 4000.",
            "Set the second threshold to 6000.",
            "Set the third threshold to 8000.",
            "Save your changes before closing the panel."
        ]
        let local = ["打开控制面板", "第一个阈值设为 4", "第二个阈值设为 6", "第三个阈值设为 8", "关闭面板之前请记得将刚才修改的全部内容完整保存下来"]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("Threshold Tutorial.mp4")
        let original = video.deletingPathExtension().appendingPathExtension("en.srt")
        let output = video.deletingPathExtension().appendingPathExtension("zh-en.ass")
        let input = sources.enumerated().map { index, text in
            "\(index + 1)\n00:00:0\(index * 2),000 --> 00:00:0\(index * 2 + 1),000\n\(text)\n"
        }.joined(separator: "\n")
        try input.write(to: original, atomically: true, encoding: .utf8)
        var config = SubtitlePolishConfig()
        config.provider = scenario == .cloudPrimary ? .deepseek : .ollama
        config.model = scenario == .cloudPrimary ? config.provider.defaultModel : SubtitlePolishConfig.Provider.localFastModel
        config.aiEnabled = true
        config.allowsDeepSeekSubtitleReview = scenario == .disabled ? nil : true
        if scenario != .missingKey { config.apiKeys["deepseek"] = "fixture" }
        let initial = Dictionary(uniqueKeysWithValues: zip(sources, local))
        let requests = Requests()
        let result = await SubtitlePolisher.process(
            videoURL: video, config: config, mode: .translate,
            subtitleReviewer: { source, before, after, reviewConfig in
                await requests.append(.init(source: source, before: before, after: after, provider: reviewConfig.provider))
                guard source == sources[1] else { return nil }
                switch scenario {
                case .accepted: return "第一个阈值设为 4,000"
                case .alteredAmount: return "第一个阈值设为 9,000"
                case .omittedAmount: return "请设置第一个阈值"
                case .extraCue: return "第一个阈值设为 4000\n请关上面板"
                default: return nil
                }
            },
            aiTranslator: { batch, _, _ in (batch.map { (initial[$0] ?? "") + "\n" + $0 }, true) }
        )
        #expect(result?.status == .success)
        let submitted = await requests.values.sorted { $0.source < $1.source }
        switch scenario {
        case .disabled, .missingKey, .cloudPrimary:
            #expect(submitted.isEmpty)
        default:
            #expect(submitted.map(\.source) == [sources[1], sources[2]])
            #expect(submitted.first?.before == [sources[0]])
            #expect(submitted.first?.after == [sources[2]])
            #expect(submitted.allSatisfy { $0.provider == .deepseek })
        }
        let actual = try String(contentsOf: output, encoding: .utf8)
        let cues = SubtitlePolisher.parseASSPlainText(actual)
        #expect(cues.map(\.startMs) == [0, 2000, 4000, 6000, 8000])
        #expect(cues.map(\.endMs) == [1000, 3000, 5000, 7000, 9000])
        let expected = scenario == .accepted ? "第一个阈值设为 4,000" : local[1]
        #expect(cues[1].text.hasPrefix(expected + "\n"))
        #expect(cues[2].text.hasPrefix(local[2] + "\n"))
        #expect(cues[3].text.hasPrefix(local[3] + "\n"))
        #expect(cues[0].text.hasPrefix(local[0] + "\n"))
        #expect(zip(cues, sources).allSatisfy { $0.text.hasSuffix($1) })
        #expect(try String(contentsOf: original, encoding: .utf8) == input)
    }
}
