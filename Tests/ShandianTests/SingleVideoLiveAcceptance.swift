import Foundation
import Testing
@testable import Shandian

struct SingleVideoLiveAcceptance {
    private func completed(_ url: String, options: VideoOptions, config: SubtitlePolishConfig, localTools: SubtitleTranscriber.Tools? = nil) async throws -> VideoJob {
        let env = ProcessInfo.processInfo.environment
        let binary = try #require(env["SHANDIAN_QA_YTDLP"])
        let output = URL(fileURLWithPath: try #require(env["SHANDIAN_QA_DIR"])).appendingPathComponent(UUID().uuidString)
        let runner = VideoSiteRunner(downloader: { binary }, transcriptionTools: { localTools })
        var job = VideoJob(url: url, title: "Live subtitle QA", site: VideoSiteRunner.siteName(url))
        job.options = options
        let id = job.id
        let stream = AsyncStream<VideoJob> { continuation in
            runner.start(job, into: output, subtitleConfig: config, update: { candidate in
                continuation.yield(candidate)
            })
        }
        defer { runner.cancel(id) }
        return try await withThrowingTaskGroup(of: VideoJob.self) { group in
            group.addTask {
                for await candidate in stream {
                    if candidate.state == .failed { return candidate }
                    if candidate.state == .done, candidate.subtitleResultStatus != nil { return candidate }
                }
                throw CocoaError(.fileReadUnknown)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(115))
                runner.cancel(id)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CocoaError(.fileReadUnknown) }
            return result
        }
    }

    @Test func mediaWithEmbeddedSubsDownloadsAndExtractsExistingTrack() async throws {
        guard let url = ProcessInfo.processInfo.environment["SHANDIAN_QA_SUBS_URL"] else { return }
        var config = SubtitlePolishConfig()
        config.autoCleanStructure = true
        let options = VideoOptions().forSingleVideoSubtitles(.original, allowed: true, downloadable: true)
        let result = try await completed(url, options: options, config: config)
        print("EMBEDDED QA:", result.state, result.subtitleNotice ?? "", result.error ?? "")
        let video = URL(fileURLWithPath: try #require(result.filePath))
        #expect(result.state == .done)
        #expect(result.subtitleResultStatus == .success)
        let subtitle = try #require(SubtitlePolisher.findSubtitle(for: video))
        let cues = SubtitlePolisher.parse(try String(contentsOf: subtitle, encoding: .utf8))
        #expect(cues.contains { $0.text.contains("This is a test caption.") })
    }

    @Test func mediaWithoutAudioStillDownloadsAndSkipsSubtitles() async throws {
        guard let url = ProcessInfo.processInfo.environment["SHANDIAN_QA_SILENT_URL"] else { return }
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .ollama
        config.model = "qwen3:8b"
        let options = VideoOptions().forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: true)
        let result = try await completed(url, options: options, config: config)
        print("NO AUDIO QA:", result.state, result.subtitleNotice ?? "", result.error ?? "")
        let file = URL(fileURLWithPath: try #require(result.filePath))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(result.state == .done)
        #expect(result.subtitleResultStatus == .skipped)
        #expect(result.subtitleNotice == L("媒体已下载，没有音轨，无法生成字幕。"))
        #expect(SubtitlePolisher.findSubtitle(for: file) == nil)
    }

    @Test func silentAudioTrackDoesNotBecomeFakeDialogue() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SHANDIAN_QA_SILENT_TRACK_URL"], let model = env["SHANDIAN_QA_WHISPER_MODEL"] else { return }
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .ollama
        config.model = "qa-must-not-translate-silence"
        let options = VideoOptions().forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: true)
        let tools = SubtitleTranscriber.Tools(ffmpeg: "/opt/homebrew/bin/ffmpeg", whisper: "/opt/homebrew/bin/whisper-cli", model: model)
        let result = try await completed(url, options: options, config: config, localTools: tools)
        print("SILENT AUDIO QA:", result.state, result.subtitleNotice ?? "", result.error ?? "")
        let file = URL(fileURLWithPath: try #require(result.filePath))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(result.state == .done)
        #expect(result.subtitleNotice == L("媒体已下载，未检测到可转写的对白。"))
        #expect(SubtitlePolisher.findSubtitle(for: file) == nil)
    }

    @Test func embeddedOriginalProducesBilingualASSOnLocalModel() async throws {
        guard let url = ProcessInfo.processInfo.environment["SHANDIAN_QA_BILINGUAL_URL"] else { return }
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .ollama
        config.model = "qwen3:8b"
        let options = VideoOptions().forSingleVideoSubtitles(.bilingual, allowed: true, downloadable: true)
        let result = try await completed(url, options: options, config: config)
        print("BILINGUAL QA:", result.state, result.subtitleNotice ?? "", result.error ?? "")
        #expect(result.state == .done)
        #expect(result.subtitleResultStatus == .success)
        let subtitle = try #require(result.subtitleOutputPath)
        #expect(subtitle.hasSuffix(".zh-en.ass"))
        let cues = SubtitlePolisher.parseASSPlainText(try String(contentsOfFile: subtitle, encoding: .utf8))
        #expect(cues.contains { $0.text.contains("This is a test caption.") && $0.text.contains("\n") })
    }

    @Test func publicNASAOriginalDownload() async throws {
        guard let url = ProcessInfo.processInfo.environment["SHANDIAN_QA_PUBLIC_URL"] else { return }
        let options = VideoOptions(maxHeight: 720).forSingleVideoSubtitles(.original, allowed: true, downloadable: true)
        let result = try await completed(url, options: options, config: SubtitlePolishConfig())
        print("NASA QA:", result.state, result.subtitleNotice ?? "", result.error ?? "")
        let file = URL(fileURLWithPath: try #require(result.filePath))
        #expect(result.state == .done)
        #expect(result.subtitleResultStatus == .success)
        let subtitle = try #require(SubtitlePolisher.findSubtitle(for: file))
        let cues = SubtitlePolisher.parse(try String(contentsOf: subtitle, encoding: .utf8))
        #expect(cues.count >= 5)
        print("NASA QA subtitle count:", cues.count)
    }
}
