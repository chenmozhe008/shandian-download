import Foundation
import Testing
@testable import Shandian

struct VideoLocalizedNameTests {
    @Test func latestVideoTitlesUseChineseSummaryAndTrustedSourceName() {
        let config = SubtitlePolishConfig()
        let x = "https://x.com/SecRubio/status/2131378598170755296"
        let title = "Secretary Marco Rubio - I made a promise to the American people they’d be able to apply for t..."
        let post = "I made a promise to the American people they’d be able to apply for their first passport entirely online next year. We’re delivering on that promise today, ahead of schedule. Eligible Americans can go to https://t.co/example and apply for their first United States passport"
        #expect(VideoSmartNamer.smartFileStem(rawTitle: title, url: x, config: config, postDescription: post,
                                            uploader: "Secretary Marco Rubio") == "符合条件的美国人可在线首次申领护照 - Secretary Marco Rubio")
        #expect(VideoSmartNamer.smartFileStem(rawTitle: title, url: x, config: config)?.hasPrefix("X 视频 ") == true)
        #expect(VideoSmartNamer.smartFileStem(rawTitle: "TUPACABRA - Nuremberg 1561 trailer", url: x, config: config,
                                            postDescription: "纽伦堡1561 - 官方预告片", uploader: "TUPACABRA") == "纽伦堡1561 - 官方预告片 - TUPACABRA")
        let geminiHint = VideoSmartNamer.splitQuotedHint("认识一下 Gemini Helium，今天正式向全球所有用户推出 🎈 它速度快、专注高效，既能应对日常工作，也能处理更复杂的任务。 - Google")
        #expect(geminiHint.author == "Google")
        let geminiStem = VideoSmartNamer.smartFileStem(rawTitle: "Google - \(geminiHint.body)", url: x, config: config,
                                                       postDescription: geminiHint.body, uploader: geminiHint.author)
        #expect(geminiStem == "认识一下 Gemini Helium - Google")
        #expect(VideoSmartNamer.isPlaceholderXTitle("X 视频 · @0xmts", url: "https://x.com/0xmts/status/2134001691330761126/video/1"))
        #expect(!VideoSmartNamer.isPlaceholderXTitle("纽伦堡1561 - 官方预告片 - TUPACABRA", url: x))
        let youtube = "https://www.youtube.com/watch?v=abcdefghijk"
        #expect(VideoSmartNamer.smartFileStem(rawTitle: "Introducing GPT-6.3 Astra", url: youtube, config: config,
                                            uploader: "OpenAI", translatedVideo: true) == "介绍 GPT-6.3 Astra - OpenAI")
        #expect(VideoSmartNamer.smartFileStem(rawTitle: "Introducing GPT-6.3 Astra", url: youtube, config: config,
                                            uploader: "OpenAI") == nil)
        #expect(VideoSmartNamer.smartFileStem(rawTitle: "Completely unrecognized title", url: youtube, config: config,
                                            uploader: "OpenAI", translatedVideo: true) == nil)
        #expect(VideoSmartNamer.localizedFileStem(summary: "First online passport application", uploader: "Author") == nil)
        #expect(VideoSmartNamer.localizedFileStem(summary: "美国人民将能申请", uploader: "Author") == nil)
        #expect(VideoSmartNamer.localizedFileStem(summary: "首次在线申领护照 - Wrong Author", uploader: "Trusted Author") == "首次在线申领护照 - Trusted Author")
    }

    @Test func readsAuthorWithChineseAndPunctuationFromExtractor() {
        let job = VideoJob(url: "https://www.youtube.com/watch?v=abcdefghijk", title: "Test", site: "YouTube")
        let state = JobState(job)
        _ = state.apply(#"SDUPLOADER "OpenAI & 频道""#)
        #expect(state.mediaUploader == "OpenAI & 频道")

        let xJob = VideoJob(url: "https://x.com/0xmts/status/2134001691330761126/video/1", title: "X 视频 · @0xmts", site: "X")
        let xState = JobState(xJob)
        let updated = xState.apply("SDTITLE matias - Last year I took my mom to Alcatraz, it was her first time in San Francisco and yesterday I gave Astra 6.3 fifty photos")
        #expect(updated?.title == "Last year I took my mom to Alcatraz - matias")
        #expect(xState.extractedTitle?.contains("Astra 6.3 fifty photos") == true)
        _ = state.apply(#"SDUPLOADER "NA""#)
        #expect(state.mediaUploader == "OpenAI & 频道")
    }

    @Test func sidecarMovesWithVideoWithoutRenamingUnrelatedFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("其他视频共用目录")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let oldVideo = folder.appendingPathComponent("Astra.mp4")
        let oldSubtitle = folder.appendingPathComponent("Astra.en-orig.srt")
        try Data("video".utf8).write(to: oldVideo)
        try Data("subtitle".utf8).write(to: oldSubtitle)
        let newVideo = VideoSmartNamer.renameIfNeeded(video: oldVideo, newStem: "介绍 Astra - OpenAI", rootDir: root)
        #expect(newVideo.deletingLastPathComponent().path == folder.path)
        #expect(fm.fileExists(atPath: newVideo.path))
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("介绍 Astra - OpenAI.en-orig.srt").path))
    }
}
