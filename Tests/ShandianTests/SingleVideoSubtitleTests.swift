import Foundation
import Testing
@testable import Shandian

struct SingleVideoSubtitleTests {
    @Test func subtitlesArePerTaskAndNeverInheritIntoBatchOrDirectDownload() {
        let video = VideoOptions()
        let request = video.forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: false)
        #expect(request.subtitleMode == .translate)
        #expect(request.subtitles == false)
        #expect(request.transcribeForBilingual == true)
        #expect(request.explicitSingleSubtitleRequest == true)
        #expect(request.withoutSubtitles == video)
        #expect(request.forSingleVideoSubtitles(.bilingual, allowed: false, downloadable: true) == video)
        #expect(video.forSingleVideoSubtitles(.original, allowed: true, downloadable: true).transcribeForBilingual == false)
    }

    @Test func newTaskFindsPortugueseWithoutChangingLegacyProbeRules() {
        let metadata = Data(#"{"subtitles":{"pt":[{}],"live_chat":[{}]}}"#.utf8)
        let url = "https://vimeo.com/123"
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: metadata, for: url) == false)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: metadata, for: url, acceptAdditionalLanguages: true) == true)
        #expect(VideoSiteRunner.youtubeSubtitleArguments(metadata: metadata).contains("pt"))
    }

    @Test func audioAndSubtitlesStayTogetherWithoutEmbeddingIntoAudio() {
        let request = VideoOptions(audioOnly: true).forSingleVideoSubtitles(.original, allowed: true, downloadable: true)
        let args = request.arguments(for: "https://vimeo.com/1234", hasFFmpeg: true)
        #expect(request.outputTemplate.contains("/"))
        #expect(args.contains("--write-subs"))
        #expect(args.contains("--audio-format"))
        #expect(!args.contains("--embed-subs"))
        #expect(!VideoOptions(audioOnly: true, subtitleMode: .translate).arguments(for: "https://vimeo.com/1234", hasFFmpeg: true).contains("--write-subs"))
    }

    @Test func shortAndPlaylistMixedLinksRespectActualVideoIdentity() {
        #expect(VideoSiteRunner.isSingleVideoSubtitleTarget("https://www.youtube.com/shorts/abcdefghijk"))
        #expect(VideoSiteRunner.isSingleVideoSubtitleTarget("https://www.youtube.com/watch?v=abcdefghijk&list=PLdemo"))
        #expect(!VideoSiteRunner.isSingleVideoSubtitleTarget("https://www.youtube.com/playlist?list=PLdemo"))
        #expect(!VideoSiteRunner.isSingleVideoSubtitleTarget("https://www.youtube.com/@example"))
        #expect(!VideoSiteRunner.isSingleVideoSubtitleTarget("https://example.com/collections/demo"))
    }

    @Test func chineseOptionKeepsOriginalAndAddsEnglish() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("中文短片.mp4")
        let original = dir.appendingPathComponent("中文短片.zh.srt")
        let text = "1\n00:00:01,000 --> 00:00:03,000\n今天我们出发。\n"
        try Data(text.utf8).write(to: original)
        let result = await SubtitlePolisher.process(videoURL: video, config: SubtitlePolishConfig(), mode: .translate,
                                                    translateChineseSource: true, aiTranslator: { batch, chinese, bilingual in
            (batch.map { $0 + "\nWe set off today." }, chinese && bilingual)
        })
        let output = try #require(result?.outputURL)
        #expect(output.lastPathComponent == "中文短片.zh-en.ass")
        let rendered = try String(contentsOf: output, encoding: .utf8)
        #expect(rendered.contains("今天我们出发"))
        #expect(rendered.contains("We set off today."))
        #expect(try String(contentsOf: original, encoding: .utf8) == text)
    }

    @Test func successfulTranscriberWithNoCuesReportsNoSpeech() throws {
        let video = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        let outcome = try SubtitleTranscriber.transcribe(video, tools: .init(ffmpeg: "ffmpeg", whisper: "whisper", model: "fixture"),
                                                         allowChinese: true) { bin, args in
            if bin == "whisper", let output = args.last {
                try Data().write(to: URL(fileURLWithPath: output + ".srt"))
            }
            return true
        }
        guard case .noSpeech = outcome else { Issue.record("Expected no speech result"); return }
        #expect(!FileManager.default.fileExists(atPath: video.deletingPathExtension().appendingPathExtension("orig.srt").path))
    }
}
