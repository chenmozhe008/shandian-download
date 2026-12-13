import Foundation
import Testing
@testable import Shandian

struct MovieSubtitleLookupTests {
    private static let release = "Example.Film.2025.1080p.WEB-DL.DDP5.1.H264-TEAM"
    private static let wrongRelease = "Example.Film.2025.1080p.BluRay.DDP5.1.H264-OTHER"
    private static let sitePage = "https://assrt.net/xml/sub/61/610001.xml"
    private static let english = """
        1
        00:00:01,000 --> 00:00:03,000
        Are you ready?

        2
        00:00:04,000 --> 00:00:06,000
        Please close the door.

        3
        00:00:07,000 --> 00:00:09,000
        Let's go home.
        """
    private static let chinese = """
        1
        00:00:01,000 --> 00:00:03,000
        准备好了吗？

        2
        00:00:04,000 --> 00:00:06,000
        请把门关上。

        3
        00:00:07,000 --> 00:00:09,000
        我们回家吧。
        """

    private actor Probe {
        var requested: [URL] = []
        var translated = 0
        func track(_ url: URL) { requested.append(url) }
        func recordTranslation() { translated += 1 }
    }

    private func run(_ lookup: MovieSubtitleLookup, filename: String = Self.release,
                     probe: Probe) async throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent(filename + ".mkv")
        let original = root.appendingPathComponent(filename + ".en.srt")
        let source = Data(Self.english.utf8)
        try source.write(to: original)
        var config = SubtitlePolishConfig()
        config.bilingual = true
        let result = await SubtitlePolisher.process(videoURL: media, config: config, mode: .translate,
                                                     movieSubtitleLookup: lookup, aiTranslator: { batch, _, _ in
            await probe.recordTranslation()
            return (batch.map { "本地回退\n" + $0 }, true)
        })
        #expect(result?.status == .success)
        #expect(try Data(contentsOf: original) == source)
        return try String(contentsOf: root.appendingPathComponent(filename + ".zh-en.ass"), encoding: .utf8)
    }

    private static func card(_ name: String, extension ext: String = "srt") -> MovieSubtitleLookup.Payload {
        MovieSubtitleLookup.Payload(data: Data("""
          <div class="subitem"><a href="\(sitePage)" title="\(name)">字幕</a>
          <a href="/download/track.\(ext)">下载</a></div>
          """.utf8), filename: "search.html")
    }

    @Test func matchingReleaseReusesChineseInNormalProcess() async throws {
        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in
            await probe.track(url)
            if url.host == "assrt.net" && url.path.hasPrefix("/sub") {
                return Self.card(Self.release + ".chs")
            }
            if url.path.hasPrefix("/download/") {
                return .init(data: Data(Self.chinese.utf8), filename: Self.release + ".chs.srt")
            }
            return nil
        })
        let ass = try await run(lookup, probe: probe)
        #expect(ass.contains(#"关上。\N{\rSecondary}Please close the door."#))
        #expect(await probe.translated == 0)
    }

    @Test func localizedSearchCardStillRequiresExactArtifactAndTiming() async throws {
        for sameRelease in [true, false] {
            let probe = Probe()
            let lookup = MovieSubtitleLookup(fetch: { url, _ in
                await probe.track(url)
                if url.host == "assrt.net" && url.path.hasPrefix("/sub") {
                    return Self.card("示例电影." + Self.release + ".chs")
                }
                if url.path.hasPrefix("/download/") {
                    return .init(data: Data(Self.chinese.utf8),
                                 filename: (sameRelease ? Self.release : Self.wrongRelease) + ".chs.srt")
                }
                return nil
            })
            let ass = try await run(lookup, probe: probe)
            #expect(await probe.requested.contains { $0.path.hasPrefix("/download/") })
            if sameRelease {
                #expect(ass.contains("请把门关上"))
                #expect(await probe.translated == 0)
            } else {
                #expect(ass.contains("本地回退"))
                #expect(await probe.translated > 0)
            }
        }
    }

    @Test func checkedOriginalDownloadReusesNamedChineseWithoutAIOrChangingForeignTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent(Self.release + ".mkv")
        let original = root.appendingPathComponent(Self.release + ".en.srt")
        let source = Data(Self.english.utf8)
        try source.write(to: original)
        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in
            await probe.track(url)
            if url.host == "assrt.net" && url.path.hasPrefix("/sub") { return Self.card(Self.release) }
            if url.path.hasPrefix("/download/") {
                return .init(data: Data(Self.chinese.utf8), filename: Self.release + ".chs.srt")
            }
            return nil
        })
        var config = SubtitlePolishConfig()
        config.autoCleanStructure = false
        config.bilingual = true
        let result = await SubtitlePolisher.process(
            videoURL: media, config: config, mode: .original, movieSubtitleLookup: lookup,
            reuseOnlineChineseWithOriginal: true, aiTranslator: { batch, _, _ in
                await probe.recordTranslation()
                return (batch, false)
            }
        )
        #expect(result?.status == .success)
        let output = try #require(result?.outputURL)
        #expect(output.lastPathComponent == Self.release + ".zh.srt")
        #expect(try String(contentsOf: output, encoding: .utf8).contains("请把门关上"))
        #expect(try Data(contentsOf: original) == source)
        #expect(await probe.translated == 0)
    }

    @Test(.enabled(if: Thumbnails.ffmpeg != nil && MediaRuntime.ffprobePath != nil))
    func checkedMoviePrefersExistingEmbeddedChineseOverOnlineEvenWithEnglishSidecar() async throws {
        let ffmpeg = try #require(Thumbnails.ffmpeg)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = root.appendingPathComponent(Self.release + ".mkv")
        let original = root.appendingPathComponent(Self.release + ".en.srt")
        let seed = root.appendingPathComponent("seed.srt")
        let source = Data(Self.english.utf8)
        let chinese = Data(Self.chinese.utf8)
        try source.write(to: original)
        try chinese.write(to: seed)
        let muxer = Process()
        muxer.executableURL = URL(fileURLWithPath: ffmpeg)
        muxer.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=s=32x32:r=1:d=10",
                           "-i", seed.path, "-c:v", "ffv1", "-c:s", "srt",
                           "-metadata:s:s:0", "language=zho", "-metadata:s:s:0", "title=简体中文", media.path]
        try muxer.run()
        muxer.waitUntilExit()
        try #require(muxer.terminationStatus == 0)
        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in await probe.track(url); return nil })
        let result = await SubtitlePolisher.process(
            videoURL: media, config: SubtitlePolishConfig(), mode: .original,
            movieSubtitleLookup: lookup, reuseOnlineChineseWithOriginal: true
        )
        let output = try #require(result?.outputURL)
        #expect(result?.status == .success)
        #expect(output.lastPathComponent == Self.release + ".embedded.zh-Hans.srt")
        #expect(try String(contentsOf: output, encoding: .utf8).contains("请把门关上"))
        #expect(try Data(contentsOf: original) == source)
        #expect(await probe.requested.isEmpty)
    }

    @Test func wrongReleaseIsRejectedBeforeDownload() async throws {
        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in
            await probe.track(url)
            return url.host == "assrt.net" && url.path.hasPrefix("/sub") ? Self.card(Self.wrongRelease) : nil
        })
        let ass = try await run(lookup, probe: probe)
        #expect(ass.contains("本地回退"))
        #expect(await probe.translated > 0)
        #expect(await probe.requested.allSatisfy { !$0.path.hasPrefix("/download/") })
    }

    @Test func wrongPayloadOrDriftingTimesAreRejectedEvenWhenSearchTitleMatches() async throws {
        for wrongFilename in [true, false] {
            let probe = Probe()
            let lookup = MovieSubtitleLookup(fetch: { url, _ in
                if url.host == "assrt.net" && url.path.hasPrefix("/sub") { return Self.card(Self.release) }
                if url.path.hasPrefix("/download/") {
                    return .init(
                        data: Data((wrongFilename ? Self.chinese :
                            Self.chinese.replacingOccurrences(of: "00:00:09,000", with: "00:00:10,500")).utf8),
                        filename: (wrongFilename ? Self.wrongRelease : Self.release) + ".srt"
                    )
                }
                return nil
            })
            #expect(try await run(lookup, probe: probe).contains("本地回退"))
            #expect(await probe.translated > 0)
        }
    }

    @Test func missingAndTimeoutDoNotDelayTranslation() async throws {
        let empty = Probe()
        let noMatch = MovieSubtitleLookup(fetch: { _, _ in .init(data: Data("<html></html>".utf8), filename: "empty.html") })
        #expect(try await run(noMatch, probe: empty).contains("本地回退"))
        let late = Probe()
        let timeout = MovieSubtitleLookup(deadline: .milliseconds(30), fetch: { _, _ in
            // Unstructured transport intentionally ignores parent cancellation.
            await Task.detached {
                try? await Task.sleep(for: .seconds(1))
                return Self.card(Self.release)
            }.value
        })
        let started = ContinuousClock.now
        #expect(try await run(timeout, probe: late).contains("本地回退"))
        #expect(ContinuousClock.now - started < .milliseconds(650))
        #expect(await late.translated > 0)
    }

    @Test func subHDDetailsAndMatchingArchiveMemberReuseChinese() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrongName = Self.wrongRelease + ".chs.srt"
        let rightName = Self.release + ".chs.srt"
        try Self.chinese.replacingOccurrences(of: "准备好了吗", with: "错版").write(
            to: dir.appendingPathComponent(wrongName), atomically: true, encoding: .utf8)
        let bilingual = Self.chinese
            .replacingOccurrences(of: "准备好了吗？", with: "准备好了吗？\nAre you ready?")
            .replacingOccurrences(of: "请把门关上。", with: "请把门关上。\nPlease close the door.")
            .replacingOccurrences(of: "我们回家吧。", with: "我们回家吧。\nLet's go home.")
        try bilingual.write(to: dir.appendingPathComponent(rightName), atomically: true, encoding: .utf8)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = dir
        zip.arguments = ["-q", "subs.zip", wrongName, rightName]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        let archive = try Data(contentsOf: dir.appendingPathComponent("subs.zip"))

        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in
            guard url.host == "subhd.tv" else { return nil }
            if url.path.hasPrefix("/search/") {
                return .init(data: Data(#"<a href="/a/abc1" title=""#.utf8)
                    + Data(Self.release.utf8) + Data(#"">字幕</a>"#.utf8), filename: "search.html")
            }
            if url.path == "/a/abc1" {
                return .init(data: Data(#"<a href="/download/track.zip">下载</a>"#.utf8), filename: "detail.html")
            }
            return .init(data: archive, filename: "track.zip")
        })
        let ass = try await run(lookup, probe: probe)
        #expect(ass.contains("准备好了吗"))
        #expect(!ass.contains("错版"))
        #expect(ass.components(separatedBy: "Please close the door.").count == 2)
        #expect(await probe.translated == 0)
    }

    @Test func releaseRequiresExactYearAndEpisode() throws {
        let movie = try #require(MovieSubtitleLookup.Release("Night.Always.Comes.2025.1080p.WEB.h264-ETHEL.mkv"))
        let same = try #require(MovieSubtitleLookup.Release("Night.Always.Comes.2025.1080p.WEB.h264-ETHEL.chs.srt"))
        let wrong = try #require(MovieSubtitleLookup.Release("Night.Always.Comes.2024.1080p.WEB.h264-ETHEL.chs.srt"))
        #expect(movie.signature == same.signature)
        #expect(movie.signature != wrong.signature)
        let episode1 = try #require(MovieSubtitleLookup.Release("Example.S01E01.1080p.WEB-DL.H264-FLUX.mkv"))
        let episode2 = try #require(MovieSubtitleLookup.Release("Example.S01E02.1080p.WEB-DL.H264-FLUX.srt"))
        #expect(episode1.signature != episode2.signature)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_QA_LIVE_MOVIE_SUBTITLES"] == "1"))
    func liveSitesUnverifiedReleaseFallsBackWithinBudget() async throws {
        let probe = Probe()
        let started = ContinuousClock.now
        let ass = try await run(.live, filename: "Night.Always.Comes.2025.1080p.WEB.h264-ETHEL", probe: probe)
        let elapsed = ContinuousClock.now - started
        #expect(ass.contains("本地回退"))
        #expect(await probe.translated > 0)
        #expect(elapsed < .seconds(4))
        print("LIVE MOVIE SUBTITLE QA", elapsed, "fallback calls", await probe.translated)
    }

    @Test func tutorialsDoNotTriggerNetworkSearch() async throws {
        let probe = Probe()
        let lookup = MovieSubtitleLookup(fetch: { url, _ in
            await probe.track(url)
            return nil
        })
        #expect(try await run(lookup, filename: "Export Tutorial 2025 1080p", probe: probe).contains("本地回退"))
        #expect(await probe.requested.isEmpty)
    }
}
