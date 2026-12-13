import Foundation
import Testing
@testable import Shandian

struct SubtitleRetranslationHistoryTests {
    private func withVideo(_ body: (URL, URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("重译样片.mp4")
        let source = video.deletingPathExtension().appendingPathExtension("en.srt")
        let rows = (0..<19).map { i in
            "\(i+1)\n\(SubtitlePolisher.formatSRTTimestamp(i * 4500)) --> \(SubtitlePolisher.formatSRTTimestamp(i * 4500 + 2800))\nThis is a test line number \(i + 1)."
        }
        try Data(rows.joined(separator: "\n\n").utf8).write(to: source)
        try await body(video, source)
    }

    private func run(_ video: URL, chinese: String, keep: Bool = false, bilingual: Bool = true,
                     fail: Bool = false) async -> SubtitlePolisher.ProcessingResult? {
        var config = SubtitlePolishConfig()
        config.bilingual = bilingual
        return await SubtitlePolisher.process(videoURL: video, config: config, mode: .translate,
                                              preservePreviousTranslation: keep, aiTranslator: { batch, _, dual in
            let output = batch.map { dual ? chinese + "\n" + $0 : chinese }
            return (output, !fail || !batch.contains(where: { $0.contains("number 19.") }))
        })
    }

    @Test func successArchivesPreviousAndSwitchesActiveTrackFormat() async throws {
        try await withVideo { video, source in
            let original = try Data(contentsOf: source)
            let first = await run(video, chinese: "上一版")
            let active = try #require(first?.outputURL)
            let old = try Data(contentsOf: active)
            let newer = await run(video, chinese: "新一版", keep: true, bilingual: false)
            let replacement = try #require(newer?.outputURL)
            #expect(newer?.status == .success)
            #expect(replacement.pathExtension == "srt")
            #expect(!FileManager.default.fileExists(atPath: active.path))
            #expect(try String(contentsOf: replacement, encoding: .utf8).contains("新一版"))
            let history = try #require(SubtitlePolisher.translationHistoryFolder(for: video))
            let items = try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
            #expect(items.count == 1)
            #expect(try Data(contentsOf: #require(items.first)) == old)
            #expect(try Data(contentsOf: source) == original)
        }
    }

    @Test func successReplacesOnlyTheActiveASSAndArchivesIdenticalPreviousBytes() async throws {
        try await withVideo { video, _ in
            let first = await run(video, chinese: "上一版原样")
            let active = try #require(first?.outputURL)
            let old = try Data(contentsOf: active)
            let second = await run(video, chinese: "新的字幕", keep: true)
            #expect(second?.status == .success)
            #expect(second?.outputURL == active)
            #expect(try String(contentsOf: active, encoding: .utf8).contains("新的字幕"))
            let history = try #require(SubtitlePolisher.translationHistoryFolder(for: video))
            let previous = try #require(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil).first)
            #expect(try Data(contentsOf: previous) == old)
        }
    }

    @Test func missingOriginalDoesNotTranslateAnEarlierBilingualSubtitle() async throws {
        try await withVideo { video, source in
            let first = await run(video, chinese: "上一版原样")
            let active = try #require(first?.outputURL)
            let before = try Data(contentsOf: active)
            try FileManager.default.removeItem(at: source)
            try FileManager.default.removeItem(at: SubtitlePolisher.backupURL(for: source))
            let mock = await run(video, chinese: "不该重译", keep: true)
            #expect(mock?.status == .warning)
            #expect(try Data(contentsOf: active) == before)
            #expect(SubtitlePolisher.translationHistoryFolder(for: video) == nil)
        }
    }

    @Test func partialTranslationDoesNotReplaceOrArchiveCurrentSubtitle() async throws {
        try await withVideo { video, _ in
            let first = await run(video, chinese: "上一版")
            let active = try #require(first?.outputURL)
            let before = try Data(contentsOf: active)
            let retry = await run(video, chinese: "未完的一版", keep: true, fail: true)
            #expect(retry?.status == .warning)
            #expect(retry?.outputURL == nil)
            #expect(try Data(contentsOf: active) == before)
            #expect(SubtitlePolisher.translationHistoryFolder(for: video) == nil)
        }
    }

    @Test func userEditedSubtitleRemainsUnchanged() async throws {
        try await withVideo { video, _ in
            let first = await run(video, chinese: "原来版本")
            let active = try #require(first?.outputURL)
            let manual = Data("Edited in an external tool".utf8)
            try manual.write(to: active)
            let retry = await run(video, chinese: "不要替换", keep: true)
            #expect(retry?.status == .warning)
            #expect(try Data(contentsOf: active) == manual)
            #expect(SubtitlePolisher.translationHistoryFolder(for: video) == nil)
        }
    }

    @Test func serviceSelectionComparesProviderAndExactModel() {
        var ollama = SubtitlePolishConfig()
        ollama.provider = .ollama
        ollama.model = "qwen3:8b"
        ollama.aiEnabled = true
        var api = SubtitlePolishConfig()
        api.provider = .deepseek
        api.model = "deepseek-flash"
        api.aiEnabled = true
        api.apiKeys["deepseek"] = "test-fixture"
        #expect(!ollama.matchesMenuService(api))
        #expect(api.menuServiceLabel == "DeepSeek")
        #expect(ollama.menuServiceLabel == L("本机模型"))
        var otherModel = api
        otherModel.model = "deepseek-v4-pro"
        #expect(!api.matchesMenuService(otherModel))
    }
}
