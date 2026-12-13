import Foundation
import Testing
@testable import Shandian

struct EmbeddedSimplifiedChineseQA {
    private func stream(_ index: Int, _ lang: String, _ title: String,
                        forced: Int = 0, sdh: Int = 0, codec: String = "subrip") -> [String: Any] {
        ["index": index, "codec_name": codec, "tags": ["language": lang, "title": title],
         "disposition": ["forced": forced, "hearing_impaired": sdh]]
    }

    @Test func requiresExplicitSimplifiedAndPrefersFullOrdinaryTextTrack() {
        let tracks = [
            stream(1, "eng", "Simplified"), stream(2, "zh-Hant", "Traditional"),
            stream(3, "chi", "Chinese"), stream(4, "chi", "Simplified", forced: 1),
            stream(5, "chi", "Simplified forced"), stream(6, "zh-Hans", "", codec: "hdmv_pgs_subtitle"),
            stream(7, "chi", "Simplified SDH", sdh: 1), stream(8, "chi", "Simplified"),
            stream(9, "zh-Hans", "Simplified"),
        ]
        #expect(SubtitlePolisher.pickEmbeddedSimplifiedTrack(tracks)?.index == 8)
        #expect(SubtitlePolisher.pickEmbeddedSimplifiedTrack(Array(tracks.prefix(6))) == nil)
        #expect(SubtitlePolisher.pickEmbeddedSimplifiedTrack([stream(11, "zh_CN", "")])?.index == 11)
        #expect(SubtitlePolisher.pickEmbeddedSimplifiedTrack([stream(12, "chi", "Simplified / Traditional")]) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["EMBEDDED_QA_SAMPLE"] != nil))
    func exportsExplicitTrackAndNeverOverwritesOriginalMediaOrEditedSidecar() throws {
        let src = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EMBEDDED_QA_SAMPLE"]))
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let input = temp.appendingPathComponent("Embedded QA.mkv")
        let bytes = try Data(contentsOf: src)
        try bytes.write(to: input)
        let embedded = try #require(SubtitlePolisher.embeddedSimplifiedTrack(for: input))
        #expect(embedded.title == "Simplified full")
        let export = try #require(SubtitlePolisher.exportEmbeddedSimplifiedSubtitle(for: input))
        #expect(export.lastPathComponent.hasSuffix(".embedded.zh-Hans.srt"))
        let content = try String(contentsOf: export, encoding: .utf8)
        #expect(SubtitlePolisher.parse(content).map(\.text) == ["这是完整简体字幕。", "不改时间轴。", "保留原片。"])
        #expect(SubtitlePolisher.parse(content).map(\.startMs) == [100, 800, 1600])
        let repeatURL = SubtitlePolisher.exportEmbeddedSimplifiedSubtitle(for: input)
        #expect(repeatURL == export)
        try Data("保留我手改过的字幕".utf8).write(to: export)
        let second = try #require(SubtitlePolisher.exportEmbeddedSimplifiedSubtitle(for: input))
        #expect(second != export)
        #expect(try String(contentsOf: export, encoding: .utf8) == "保留我手改过的字幕")
        #expect(try String(contentsOf: second, encoding: .utf8) == content)
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["EMBEDDED_QA_REAL"] != nil))
    func verifiesExistingRealReleaseWithoutWritingIntoSourceFolder() throws {
        let src = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EMBEDDED_QA_REAL"]))
        let out = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EMBEDDED_QA_OUT"]))
        let before = try src.resourceValues(forKeys: [.fileSizeKey,.contentModificationDateKey])
        let copy = out.appendingPathComponent("实际发行样本.mkv")
        let fm = FileManager.default
        if !fm.fileExists(atPath: copy.path) { try fm.createSymbolicLink(at: copy, withDestinationURL: src) }
        let track = try #require(SubtitlePolisher.embeddedSimplifiedTrack(for: copy))
        #expect(track.index == 6)
        let started = Date()
        let export = try #require(SubtitlePolisher.exportEmbeddedSimplifiedSubtitle(for: copy))
        let zh = try String(contentsOf: export, encoding: .utf8)
        let zhCues = SubtitlePolisher.parse(zh)
        #expect(zhCues.count == 537)
        let enRef = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EMBEDDED_QA_EN"]))
        let en = SubtitlePolisher.parse(try String(contentsOf: enRef, encoding: .utf8))
        #expect(en.count == 525)
        #expect(SubtitlePolisher.alignedChineseSubtitle(zhCues, with: en) == nil)
        let after = try src.resourceValues(forKeys: [.fileSizeKey,.contentModificationDateKey])
        #expect(before.fileSize == after.fileSize && before.contentModificationDate == after.contentModificationDate)
        print("REAL HANS QA track=\(track.index) zh=\(zhCues.count) en=\(en.count) raw-export=\(Date().timeIntervalSince(started))s; strict bilingual rejected; video unchanged")
    }
}
