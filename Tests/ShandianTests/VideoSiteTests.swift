import Foundation
import Testing
@testable import Shandian

struct VideoSiteTests {
    @Test func youtubeSelectsCreatorTrackOrOriginalAutomaticTrack() {
        let manual = Data(#"{"subtitles":{"en":[{}],"de":[{}]}}"#.utf8)
        let automatic = Data(#"{"language":"ja-JP","subtitles":{"en":[{}]},"automatic_captions":{"en":[{}],"en-orig":[{}],"ja-orig":[{}],"zh-Hans":[{}]}}"#.utf8)
        let both = Data(#"{"subtitles":{"en":[{}],"de":[{}]},"automatic_captions":{"en-orig":[{}]}}"#.utf8)
        let translatedOnly = Data(#"{"automatic_captions":{"zh-Hans":[{}]},"subtitles":{"live_chat":[{}]}}"#.utf8)

        let manualArgs = VideoSiteRunner.youtubeSubtitleArguments(metadata: manual)
        #expect(manualArgs.contains("--write-subs"))
        #expect(manualArgs.last == "en")
        let automaticArgs = VideoSiteRunner.youtubeSubtitleArguments(metadata: automatic)
        #expect(automaticArgs.contains("--write-auto-subs"))
        #expect(automaticArgs.contains("--write-subs"))
        #expect(automaticArgs.contains("ja-orig"))
        #expect(VideoSiteRunner.youtubeSubtitleArguments(metadata: both).contains("--write-subs"))
        #expect(VideoSiteRunner.youtubeSubtitleArguments(metadata: translatedOnly).isEmpty)
    }

    @Test func youtubeRecognizesOnlyItsOwnHosts() {
        #expect(VideoSiteRunner.isYouTube("https://m.youtube.com/watch?v=test"))
        #expect(VideoSiteRunner.isYouTube("https://youtu.be/test"))
        #expect(!VideoSiteRunner.isYouTube("https://notyoutube.com/test"))
    }

    @Test func completionRequiresNonemptyMediaFile() throws {
        let state = JobState(VideoJob(url: "https://youtu.be/test", title: "Test", site: "YouTube"))
        #expect(state.finish(ok: true).state == .failed)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1, 2, 3]).write(to: file)
        _ = state.apply("SDFILE " + file.path)
        #expect(state.finish(ok: false).state == .failed)
        let finished = state.finish(ok: true)
        #expect(finished.state == .done)
        #expect(finished.total == 3)
        #expect(finished.downloaded == 3)
    }

    @Test func youtubeRetryIsLimitedToTransientNetworkAndExpiredMediaAddresses() {
        let state = JobState(VideoJob(url: "https://youtu.be/test", title: "Test", site: "YouTube"))

        state.recordDiagnostic("ERROR: unable to download video data: HTTP Error 403: Forbidden")
        #expect(state.shouldRetryYouTube)
        state.beginRetry()
        #expect(!state.shouldRetryYouTube)

        state.recordDiagnostic("ERROR: Connection reset by peer")
        #expect(state.shouldRetryYouTube)
        state.recordDiagnostic("ERROR: HTTP Error 429: Too Many Requests")
        #expect(!state.shouldRetryYouTube)
        state.recordDiagnostic("ERROR: [youtube] Private video. Sign in if you have been granted access.")
        #expect(!state.shouldRetryYouTube)
        state.recordDiagnostic("ERROR: video data failed: HTTP Error 403: Forbidden")
        _ = state.apply("SDFILE /tmp/already-finished.mp4")
        #expect(!state.shouldRetryYouTube)
    }

    @Test func existingVideoOptionsDecodeWithoutEnablingAI() throws {
        let saved = Data(#"{"maxHeight":720,"subtitles":true,"audioOnly":false}"#.utf8)
        var options = try JSONDecoder().decode(VideoOptions.self, from: saved)
        #expect(options.subtitleMode == nil)
        options.subtitleMode = .proofread
        let roundTrip = try JSONDecoder().decode(VideoOptions.self, from: JSONEncoder().encode(options))
        #expect(roundTrip.subtitleMode == .proofread)
    }

    @Test func freshVideoOptionsClearBothSubtitleChoices() throws {
        let saved = Data(#"{"maxHeight":720,"subtitles":true,"audioOnly":true,"subtitleMode":"translate","transcribeForBilingual":true}"#.utf8)
        let options = try JSONDecoder().decode(VideoOptions.self, from: saved)
        let fresh = options.withoutSubtitles
        #expect(fresh.maxHeight == 720)
        #expect(fresh.audioOnly)
        #expect(!fresh.subtitles)
        #expect(fresh.subtitleMode == nil)
        #expect(fresh.transcribeForBilingual == nil)
        #expect(options.subtitleMode == .translate)
    }

    @Test func transcriptionLanguageComesFromWhisperMetadata() {
        #expect(SubtitleTranscriber.sourceLanguage(Data(#"{"result":{"language":"zh"}}"#.utf8)) == "zh")
        #expect(SubtitleTranscriber.sourceLanguage(Data(#"{"result":{"language":"en"}}"#.utf8)) == "en")
        #expect(SubtitleTranscriber.sourceLanguage(Data(#"{"result":{"language":"../en"}}"#.utf8)) == nil)
    }

    @Test func subtitleAvailabilityUsesOnlyDownloadableTracks() {
        let youtube = "https://youtu.be/test"
        let other = "https://example.com/video"
        let metadata = Data(#"{"automatic_captions":{"en-orig":[]},"subtitles":{"live_chat":[{}],"pt":[{}]}}"#.utf8)
        let original = Data(#"{"automatic_captions":{"en-orig":[{}]}}"#.utf8)
        let supported = Data(#"{"subtitles":{"en":[{}]}}"#.utf8)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: metadata, for: youtube) == true)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: metadata, for: other) == false)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: original, for: youtube) == true)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: supported, for: other) == true)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: Data(#"{"subtitles":{"en":[]},"automatic_captions":{"zh-Hans":[{}]}}"#.utf8), for: youtube) == false)
        #expect(VideoSiteRunner.hasDownloadableSubtitles(metadata: Data(), for: youtube) == nil)
    }

    @Test func subtitleProbeRequestsMetadataWithoutDownloading() async throws {
        let executable = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: executable) }
        let script = """
        #!/bin/sh
        case " $* " in
          *" --simulate "*" --dump-json "*) echo '{"subtitles":{"en":[{}]}}' ;;
          *) exit 1 ;;
        esac
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let runner = VideoSiteRunner(downloader: { executable.path })
        #expect(await runner.checkSubtitles(for: "https://youtu.be/test", headers: [:]) == true)
    }

    @Test func newerPackagedDownloaderSupersedesOldCache() {
        #expect(YtDlp.isOlder("2026.10.26", than: "2026.11.23"))
        #expect(!YtDlp.isOlder("2026.11.23", than: "2026.11.23"))
        #expect(!YtDlp.isOlder("2026.12.01", than: "2026.11.23"))
    }

    @Test func fragmentedVideoUsesActualBytesAtMerge() {
        let state = JobState(VideoJob(url: "https://x.com/example/status/1", title: "Test", site: "X"))
        _ = state.apply("SDFMT 399+251")
        #expect(state.apply("SDSIZE NA NA NA")?.total == 0)
        let video = state.apply("SDPROG 8000000 NA 8 10 downloading")
        #expect(video?.downloaded == 8_000_000)
        #expect(video?.total == 0)
        #expect((video?.progress ?? 0) > 0.7)
        let audio = state.apply("SDPROG 70000000 523300000 10 10 finished")
        #expect(audio?.stage == .audio)
        #expect(audio?.downloaded == 70_000_000)
        #expect(audio?.total == 0)
        #expect((audio?.progress ?? 0) >= (video?.progress ?? 1))
        _ = state.apply("SDPROG 1000000 NA 1 4 downloading")
        let merging = state.apply("SDPROG 4000000 NA 4 4 finished")
        #expect(merging?.stage == .merging)
        #expect(merging?.downloaded == 74_000_000)
        #expect(merging?.total == 74_000_000)
        #expect(merging?.progress == 0.99)

        _ = state.apply("SDFILE /tmp/first-video.mp4")
        let next = state.apply("SDFMT 720p")
        #expect(next?.filePath == nil)
        #expect(next?.downloaded == 0)
        #expect(next?.total == 0)
        #expect(state.apply("SDPROG 5000 7000 NA NA downloading")?.total == 7000)
    }

    @Test func knownVideoSizesCanBeCorrectedByActualDownloads() {
        let state = JobState(VideoJob(url: "https://example.com/video", title: "Test", site: "Test"))
        _ = state.apply("SDFMT video+audio")
        #expect(state.apply("SDSIZE NA 9000 1000")?.total == 10_000)
        #expect(state.apply("SDPROG 4000 8000 NA NA downloading")?.total == 9_000)
        let audio = state.apply("SDPROG 8000 8000 NA NA finished")
        #expect(audio?.total == 9_000)
        let merging = state.apply("SDPROG NA 900 NA NA finished")
        #expect(merging?.downloaded == 8_900)
        #expect(merging?.total == 8_900)
    }
}
