import Foundation
import Testing
@testable import Shandian

struct SubtitleArchiveReplayQA {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_AB_ROOT"] != nil))
    func replaySameInitialTranslations() async throws {
        let parent = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SHANDIAN_AB_ROOT"]))
        let fm = FileManager.default
        for sample in ["口播", "采访", "教程"] {
            let input = parent.appendingPathComponent("同片对照/基线/\(sample)/Interview-runtime")
            let list = try fm.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            let ass = try #require(list.first(where: { $0.lastPathComponent.hasSuffix(".zh-en.ass") }))
            let stem = String(ass.lastPathComponent.dropLast(".zh-en.ass".count))
            let old = try String(contentsOf: ass, encoding: .utf8)
            let original = try Data(contentsOf: input.appendingPathComponent(stem + ".en.srt"))
            let rows = SubtitlePolisher.parseASSPlainText(old)
            let starts = SubtitlePolisher.parse(String(decoding: original, as: UTF8.self))
            try #require(rows.count == starts.count)
            let translations = Dictionary(zip(starts.map(\.text), rows.map(\.text)), uniquingKeysWith: { a, _ in a })
            let output = parent.appendingPathComponent("固定初译重放/\(sample)")
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            let mediaName = stem + ".mp4"
            let media = output.appendingPathComponent(mediaName)
            if !fm.fileExists(atPath: media.path) {
                try fm.createSymbolicLink(at: media, withDestinationURL: input.appendingPathComponent(mediaName))
            }
            try original.write(to: output.appendingPathComponent(stem + ".en.srt"))
            var config = SubtitlePolishConfig()
            config.provider = .ollama
            config.aiEnabled = true
            config.bilingual = true
            let start = ContinuousClock.now
            let outcome = try #require(await SubtitlePolisher.process(videoURL: media, config: config, mode: .translate,
                aiTranslator: { sources, _, _ in (sources.map { translations[$0] ?? $0 }, true) }))
            let elapsed = start.duration(to: .now)
            #expect(outcome.status == .success)
            let generated = try String(contentsOf: output.appendingPathComponent(stem + ".zh-en.ass"), encoding: .utf8)
            let after = SubtitlePolisher.parseASSPlainText(generated)
            try #require(after.count == rows.count)
            #expect(after.map(\.startMs) == rows.map(\.startMs))
            #expect(after.map(\.endMs) == rows.map(\.endMs))
            let modified = rows.indices.filter { rows[$0].text != after[$0].text }
            print("AB REPLAY", sample, "seconds", elapsed, "changed", modified.map { $0 + 1 })
            for index in modified {
                print("REPLAY DELTA", index + 1, rows[index].text.replacingOccurrences(of: "\n", with: " | "),
                      "→", after[index].text.replacingOccurrences(of: "\n", with: " | "))
            }
        }
    }
}
