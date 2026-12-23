import Foundation
import Testing
@testable import Shandian

struct VideoSiteTests {
    @Test func xPostTitleUsesFullBodyAndFallsBackWithoutInventingAnObject() throws {
        let url = "https://x.com/SecRubio/status/2131378598170755296"
        let raw = "Secretary Marco Rubio - I made a promise to the American people they’d be able to apply for t..."
        let body = "I made a promise to the American people they’d be able to apply for their first passport entirely online next year.\nWe’re delivering on that promise today."
        let state = JobState(VideoJob(url: url, title: raw, site: "X"))
        let encoded = try JSONEncoder().encode(body)
        #expect(state.apply("SDXPOST " + String(decoding: encoded, as: UTF8.self)) == nil)
        #expect(state.xPostDescription == body)
        let full = VideoSmartNamer.completeXPostTitle(rawTitle: raw, description: state.xPostDescription)
        #expect(full?.contains("their first passport") == true)
        let fallback = VideoSmartNamer.xPostFallback(source: full, rawTitle: raw, url: url)
        #expect(fallback.contains("first passport"))
        #expect(fallback.hasSuffix(" - Secretary Marco Rubio"))
        #expect(!fallback.contains("for t..."))
        #expect(VideoSmartNamer.xPostFallback(source: nil, rawTitle: raw, url: url) == "X 视频 2131378598170755296 - Secretary Marco Rubio")
        #expect(VideoSmartNamer.completeXPostTitle(rawTitle: raw, description: "NA") == nil)
        #expect(VideoSmartNamer.isXPost("https://mobile.twitter.com/i/web/status/123?lang=en"))
        #expect(VideoSmartNamer.isXPost("https://x.com/a/status/123/video/1"))
        #expect(!VideoSmartNamer.isXPost("https://notx.com/a/status/123"))
        #expect(!VideoSmartNamer.isXPost("https://x.com/home"))
    }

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

    @Test func vimeoUsesLoginCookiesAndClassifiesLoggedInError() {
        #expect(SiteCookies.site(of: "https://vimeo.com/160158690") == "vimeo")
        #expect(SiteCookies.site(of: "https://player.vimeo.com/video/160158690") == "vimeo")
        #expect(SiteCookies.site(of: "https://evilvimeo.com/160158690") == nil)
        let raw = "[vimeo] 160158690: The web client only works when logged-in. Use --cookies to provide account credentials."
        #expect(VideoRestriction.match(raw) == .login)
        #expect(Diagnostics.Cause.classify(raw).code == "VR-03")
        #expect(JobState.readableError(raw, youtube: false) == L("此视频需要登录或相应的观看权限"))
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

    @MainActor
    @Test func liveStreamDetectionMarksJobAndMatchesLiveURLs() {
        #expect(LinkKind.isLiveStreamURL("https://live.bilibili.com/123456") == true)
        #expect(LinkKind.isLiveStreamURL("https://live.bilibili.com/blanc/25929837") == true)
        #expect(LinkKind.isLiveStreamURL("https://live.bilibili.com/?spm_id_from=333.1007.0.0") == false)
        #expect(LinkKind.isBilibiliLiveHomePage("https://live.bilibili.com/?spm_id_from=333.1007.0.0") == true)
        #expect(LinkKind.isLiveStreamURL("https://www.bilibili.com/video/BV1xx411c7mD") == false)
        #expect(DownloadStore.displayName("https://live.bilibili.com/?spm_id_from=333.1007.0.0") == "live.bilibili.com")

        let state = JobState(VideoJob(url: "https://www.bilibili.com/video/BV1xx411c7mD", title: "Test", site: "B 站"))
        #expect(state.apply("SDISLIVE False")?.isLive != true)
        #expect(state.apply("SDISLIVE True")?.isLive == true)
        _ = state.apply("SDDEST /tmp/live-clip.mp4")
        #expect(state.plannedDestination == "/tmp/live-clip.mp4")
    }

    @Test func smartNamerCleansSocialPostTitlesInTopicAuthorFormatWithoutSplittingWords() {
        let raw = "Rami - Astra 6.3 Max：  ＂In threeJS, make a quick game demo scene： (I trust you to build it)"
        let cleaned = VideoSmartNamer.cleanFileStem(rawTitle: raw, url: "https://x.com/rami/status/123456789")
        #expect(cleaned != nil)
        #expect(cleaned?.hasSuffix(" - Rami") == true)
        #expect(cleaned?.contains("＂") == false)
        #expect(cleaned?.contains("：") == false)
        #expect(cleaned?.contains("(I trust y") == false)

        // B 站 / YouTube 等自带正式标题的站点不做正文改写
        #expect(VideoSmartNamer.cleanFileStem(rawTitle: "长辈泡的“药酒”，里面到底有什么？", url: "https://www.bilibili.com/video/BV1nzsq6BERu") == nil)
    }

    @Test func nonYouTubeSubtitlesSkipEmbeddingWithoutFFmpeg() {
        var options = VideoOptions()
        options.subtitles = true
        let bilibiliURL = "https://www.bilibili.com/video/BV1xx411c7mD"

        let withFFmpeg = options.arguments(for: bilibiliURL, hasFFmpeg: true)
        #expect(withFFmpeg.contains("--write-subs"))
        #expect(withFFmpeg.contains("--embed-subs"))

        let withoutFFmpeg = options.arguments(for: bilibiliURL, hasFFmpeg: false)
        #expect(withoutFFmpeg.contains("--write-subs"))
        #expect(!withoutFFmpeg.contains("--embed-subs"))

        options.subtitleMode = .translate
        let translateWithFFmpeg = options.arguments(for: bilibiliURL, hasFFmpeg: true)
        #expect(translateWithFFmpeg.contains("--write-subs"))
        #expect(!translateWithFFmpeg.contains("--embed-subs"))
    }

    @Test func xAndInstagramOutputTemplateIncludesConditionalPlaylistIndex() {
        let options = VideoOptions()
        let xTemplate = options.outputTemplate(for: "https://x.com/dashiAIxz/status/123456789")
        let igTemplate = options.outputTemplate(for: "https://www.instagram.com/p/C12345678/")
        let ytTemplate = options.outputTemplate(for: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")

        #expect(xTemplate == "%(title).80s%(playlist_index& - |)s%(playlist_index|)s.%(ext)s")
        #expect(igTemplate == "%(title).80s%(playlist_index& - |)s%(playlist_index|)s.%(ext)s")
        #expect(ytTemplate == "%(title).80s.%(ext)s")
    }

    @Test func bundlePostFilesRenamesInnerVideosUsingCleanFolderTitle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("raw-very-long-1.mp4")
        let second = root.appendingPathComponent("raw-very-long-2.mp4")
        try Data("clip1".utf8).write(to: first)
        try Data("clip2".utf8).write(to: second)

        let grouped = try #require(VideoSiteRunner.bundlePostFiles(
            [first.path, second.path],
            title: "HappyWan 数字人对比 - 大师的AI小灶",
            root: root,
            renameItems: true
        ))
        #expect(grouped.folder.lastPathComponent == "HappyWan 数字人对比 - 大师的AI小灶")
        let names = try FileManager.default.contentsOfDirectory(atPath: grouped.folder.path).sorted()
        #expect(names == [
            "HappyWan 数字人对比 - 大师的AI小灶 - 1.mp4",
            "HappyWan 数字人对比 - 大师的AI小灶 - 2.mp4",
        ])
    }

    @Test func videoTempDirectoryUsesHiddenSameVolumePathAndDualOutputArgs() {
        let dir = URL(fileURLWithPath: "/tmp/Downloads", isDirectory: true)
        let id = UUID()
        let temp = VideoSiteRunner.tempDirectory(for: id, in: dir)
        #expect(temp.deletingLastPathComponent().path == dir.path)
        #expect(temp.lastPathComponent == ".shandian-video-\(id.uuidString)")
        let args = VideoSiteRunner.outputArguments(home: dir, temp: temp, template: "%(title).80s.%(ext)s")
        #expect(args == ["-P", "home:/tmp/Downloads", "-P", "temp:/tmp/Downloads/.shandian-video-\(id.uuidString)", "-o", "%(title).80s.%(ext)s"])
    }

    @Test func cleanupAndPruneOnlyRemoveUnkeptVideoTempDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sd-temp-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let activeID = UUID()
        let orphanID = UUID()
        let activeDir = VideoSiteRunner.tempDirectory(for: activeID, in: root)
        let orphanDir = VideoSiteRunner.tempDirectory(for: orphanID, in: root)
        let userDir = root.appendingPathComponent("NormalFolder", isDirectory: true)
        let otherHidden = root.appendingPathComponent(".shandian-baidu-\(UUID().uuidString)", isDirectory: true)
        let bogusPrefix = root.appendingPathComponent(".shandian-video-not-a-uuid", isDirectory: true)

        for d in [activeDir, orphanDir, userDir, otherHidden, bogusPrefix] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try Data("part".utf8).write(to: orphanDir.appendingPathComponent("video.mp4.part"))

        VideoSiteRunner.pruneOrphanTempDirectories(in: [root], keeping: [activeID])
        #expect(fm.fileExists(atPath: activeDir.path))
        #expect(!fm.fileExists(atPath: orphanDir.path))
        #expect(fm.fileExists(atPath: userDir.path))
        #expect(fm.fileExists(atPath: otherHidden.path))
        #expect(fm.fileExists(atPath: bogusPrefix.path))

        // cleanupTempDirectory 拒绝删除非规范目录，正常删除规范目录
        VideoSiteRunner.cleanupTempDirectory(userDir)
        VideoSiteRunner.cleanupTempDirectory(bogusPrefix)
        #expect(fm.fileExists(atPath: userDir.path))
        #expect(fm.fileExists(atPath: bogusPrefix.path))

        VideoSiteRunner.cleanupTempDirectory(for: activeID, in: root)
        #expect(!fm.fileExists(atPath: activeDir.path))
    }

    @Test func resolveLiveRecordingPathsHandlesHomeAndTempPlannedPaths() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sd-live-test-\(UUID().uuidString)", isDirectory: true)
        let id = UUID()
        let temp = VideoSiteRunner.tempDirectory(for: id, in: root)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let partInTemp = temp.appendingPathComponent("LiveStream.mp4.part")
        let fragInTemp = temp.appendingPathComponent("LiveStream.mp4.part-Frag1.part")
        try Data("0123456789".utf8).write(to: partInTemp)
        try Data("12".utf8).write(to: fragInTemp)

        // 1. SDDEST 是 home 路径，.part 落在 temp 目录
        let homePlanned = root.appendingPathComponent("LiveStream.mp4").path
        let fromHome = VideoSiteRunner.resolveLiveRecordingPaths(planned: homePlanned, rootDir: root, tempDir: temp)
        #expect(fromHome.destination == root.standardizedFileURL.appendingPathComponent("LiveStream.mp4").path)
        #expect(fromHome.source == partInTemp.standardizedFileURL.path)

        // 2. SDDEST 是 temp 路径，destination 应映射回 rootDir
        let tempPlanned = temp.appendingPathComponent("LiveStream.mp4").path
        let fromTemp = VideoSiteRunner.resolveLiveRecordingPaths(planned: tempPlanned, rootDir: root, tempDir: temp)
        #expect(fromTemp.destination == root.standardizedFileURL.appendingPathComponent("LiveStream.mp4").path)
        #expect(fromTemp.source == partInTemp.standardizedFileURL.path)
    }
}
