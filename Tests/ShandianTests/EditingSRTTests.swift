import Foundation
import Testing
@testable import Shandian

struct EditingSRTTests {
    @Test func preservesBilingualTextAndExactShortTiming() throws {
        let input = #"""
        Dialogue: 0,0:00:01.60,0:00:01.65,Default,,0,0,0,,今天，我们开始\N{\rSecondary}Today, we begin.
        Dialogue: 0,0:00:03.00,0:00:04.22,Default,,0,0,0,,第二句\N\N{\rSecondary}Next line.
        Dialogue: 0,0:00:06.00,0:00:05.00,Default,,0,0,0,,无效时间
        """#
        let output = try #require(SubtitlePolisher.editingSRT(from: input))
        #expect(output == "1\n00:00:01,600 --> 00:00:01,650\n今天，我们开始\nToday, we begin.\n\n2\n00:00:03,000 --> 00:00:04,220\n第二句\nNext line.\n")
        #expect(SubtitlePolisher.editingSRT(from: "[Script Info]") == nil)
    }

    @Test func picksBilingualASSInsteadOfOriginalOrEditingCopy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("片子.mp4")
        let folder = dir.appendingPathComponent("SRT 字幕", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["片子.en.srt", "片子.zh.ass", "片子2.zh-en.ass"] {
            try Data("test".utf8).write(to: dir.appendingPathComponent(name))
        }
        try Data("test".utf8).write(to: folder.appendingPathComponent("片子.zh-en.srt"))
        #expect(SubtitlePolisher.editingSRTSource(for: video) == nil)
        let ass = dir.appendingPathComponent("片子.zh-en.ass")
        try Data("test".utf8).write(to: ass)
        #expect(SubtitlePolisher.editingSRTSource(for: video)?.lastPathComponent == ass.lastPathComponent)
    }
}
