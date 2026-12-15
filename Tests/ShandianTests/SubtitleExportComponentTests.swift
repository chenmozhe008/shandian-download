import Foundation
import Testing
@testable import Shandian

@MainActor
struct SubtitleExportComponentTests {
    private final class State {
        var available = false
        var installs = 0
    }

    private func fixture(withSubtitle: Bool = true) throws -> (dir: URL, video: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shandian-export-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let video = dir.appendingPathComponent("sample.mp4")
        try Data([0, 1, 2, 3]).write(to: video)
        if withSubtitle {
            let srt = "1\n00:00:00,000 --> 00:00:00,900\nSubtitle export test\n\n"
            try Data(srt.utf8).write(to: dir.appendingPathComponent("sample.zh.srt"))
        }
        return (dir, video)
    }

    @Test func installedComponentSkipsInstallAndExports() async throws {
        let sample = try fixture()
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        let output = sample.dir.appendingPathComponent("result.mp4")
        let store = DownloadStore(startServices: false)
        let job = try #require(store.burnHardSubtitles(for: sample.video, runtime: .init(
            hasFFmpeg: { true },
            prepareFFmpeg: { Issue.record("Must not install if FFmpeg is available") },
            render: { url, _ in
                #expect(url == sample.video)
                return output
            }
        )))
        await job.value
        #expect(store.banner?.text.contains(output.lastPathComponent) == true)
    }

    @Test func failedInstallDoesNotExportAndAllowsRetry() async throws {
        let sample = try fixture()
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        let state = State()
        let store = DownloadStore(startServices: false)
        let runtime = DownloadStore.SubtitleExportRuntime(
            hasFFmpeg: { state.available },
            prepareFFmpeg: { state.installs += 1 },
            render: { _, _ in Issue.record("Must not render without FFmpeg"); return nil }
        )
        let first = try #require(store.burnHardSubtitles(for: sample.video, runtime: runtime))
        #expect(store.banner?.text == L("正在补齐视频处理组件…"))
        #expect(store.burnHardSubtitles(for: sample.video, runtime: runtime) == nil)
        await first.value
        #expect(state.installs == 1)
        #expect(store.noticeAction?.title == L("打开下载设置"))
        let retry = try #require(store.burnHardSubtitles(for: sample.video, runtime: runtime))
        await retry.value
        #expect(state.installs == 2)
    }

    @Test func staleInputAfterInstallDoesNotExport() async throws {
        let sample = try fixture()
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        let state = State()
        let store = DownloadStore(startServices: false)
        let runtime = DownloadStore.SubtitleExportRuntime(
            hasFFmpeg: { state.available },
            prepareFFmpeg: {
                try? FileManager.default.removeItem(at: sample.dir.appendingPathComponent("sample.zh.srt"))
                state.available = true
            },
            render: { _, _ in Issue.record("Must not render after subtitles disappear"); return nil }
        )
        let job = try #require(store.burnHardSubtitles(for: sample.video, runtime: runtime))
        await job.value
        #expect(store.banner?.text == L("找不到原视频或同目录的字幕文件，无法导出。"))
    }

    @Test func missingSubtitleDoesNotStartComponentDownload() throws {
        let sample = try fixture(withSubtitle: false)
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        let store = DownloadStore(startServices: false)
        let runtime = DownloadStore.SubtitleExportRuntime(
            hasFFmpeg: { false },
            prepareFFmpeg: { Issue.record("Must not download without a subtitle input") },
            render: { _, _ in Issue.record("Must not render without a subtitle input"); return nil }
        )
        #expect(store.burnHardSubtitles(for: sample.video, runtime: runtime) == nil)
        #expect(store.banner?.text == L("找不到原视频或同目录的字幕文件，无法导出。"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_REAL_SUBTITLE_EXPORT_QA"] == "1"))
    func simulatedInstallResumesRealFFmpegExportExactlyOnce() async throws {
        // 组件冷启动校验只在后台执行，不能依赖其他测试碰巧已预热缓存。
        let verified = await Task.detached { VerifiedFFmpeg.cache.current(in: MediaRuntime.binDir, refresh: true) }.value
        let ffmpeg = try #require(verified?.ffmpeg)
        let sample = try fixture()
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        _ = try run(ffmpeg, ["-y", "-f", "lavfi", "-i", "color=c=black:s=320x180:d=1:r=24",
                             "-c:v", "libx264", "-pix_fmt", "yuv420p", sample.video.path])
        let original = try Data(contentsOf: sample.video)
        let state = State()
        let store = DownloadStore(startServices: false)
        let runtime = DownloadStore.SubtitleExportRuntime(
            hasFFmpeg: { state.available },
            prepareFFmpeg: { state.installs += 1; state.available = true }
        )
        let task = try #require(store.burnHardSubtitles(for: sample.video, runtime: runtime))
        #expect(store.burnHardSubtitles(for: sample.video, runtime: runtime) == nil)
        await task.value
        #expect(state.installs == 1)
        let results = try FileManager.default.contentsOfDirectory(at: sample.dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "mp4" && $0.lastPathComponent != sample.video.lastPathComponent }
        #expect(results.count == 1)
        let exported = try #require(results.first)
        #expect((try exported.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) < 65_536)
        let originalFrame = try run(ffmpeg, ["-i", sample.video.path, "-frames:v", "1", "-f", "hash", "-"])
        let exportedFrame = try run(ffmpeg, ["-i", exported.path, "-frames:v", "1", "-f", "hash", "-"])
        #expect(!exportedFrame.isEmpty && originalFrame != exportedFrame)
        _ = try run(ffmpeg, ["-xerror", "-i", exported.path, "-f", "null", "-"])
        #expect(try Data(contentsOf: sample.video) == original)
        #expect(store.banner?.text.contains(exported.lastPathComponent) == true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_FRESH_COMPONENT_QA"] != nil))
    func downloadsVerifiedComponentsAndResumesActualExport() async throws {
        let shadow = try #require(ProcessInfo.processInfo.environment["SHANDIAN_FRESH_COMPONENT_QA"])
        let expected = URL(fileURLWithPath: shadow).appendingPathComponent("Library/Application Support/ShandianDownload").resolvingSymlinksInPath().path
        try #require(EngineConfig.supportDir.resolvingSymlinksInPath().path == expected)
        try #require(!FileManager.default.fileExists(atPath: MediaRuntime.binDir.path))
        try #require(Thumbnails.ffmpeg == nil)
        let sample = try fixture()
        defer { try? FileManager.default.removeItem(at: sample.dir) }
        let fixtureEncoder = "/opt/homebrew/bin/ffmpeg"
        _ = try run(fixtureEncoder, ["-y", "-f", "lavfi", "-i", "color=c=black:s=320x180:d=1:r=24",
                                     "-c:v", "libx264", "-pix_fmt", "yuv420p", sample.video.path])
        let original = try Data(contentsOf: sample.video)
        let store = DownloadStore(startServices: false)
        let job = try #require(store.burnHardSubtitles(for: sample.video))
        #expect(store.banner?.text == L("正在补齐视频处理组件…"))
        #expect(store.burnHardSubtitles(for: sample.video) == nil)
        await job.value
        let verified = try #require(Thumbnails.ffmpeg, "Verified pair was not installed")
        #expect(verified.hasPrefix(MediaRuntime.binDir.path + "/"))
        let exported = sample.dir.appendingPathComponent("sample（带字幕）.mp4")
        try #require(FileManager.default.fileExists(atPath: exported.path))
        let sourceHash = try run(verified, ["-i", sample.video.path, "-frames:v", "1", "-f", "hash", "-"])
        let outputHash = try run(verified, ["-i", exported.path, "-frames:v", "1", "-f", "hash", "-"])
        #expect(!outputHash.isEmpty && outputHash != sourceHash)
        _ = try run(verified, ["-xerror", "-i", exported.path, "-f", "null", "-"])
        #expect(try Data(contentsOf: sample.video) == original)
        #expect(store.banner?.text.contains(exported.lastPathComponent) == true)
    }

    private func run(_ binary: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-hide_banner", "-loglevel", "error"] + arguments
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return output
    }
}
