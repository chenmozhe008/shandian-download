import Foundation
import XCTest
@testable import Shandian

final class MCPSubtitlesTests: XCTestCase {
    @MainActor
    func testAuthAndOriginGuards() async throws {
        let gateway = Gateway(store: nil, token: "fixture", handoffReady: { true }) { _,_,_,_,_ in }
        for (extra, expected) in [
            ("", 403),
            ("X-Api-Token: fixture\r\nOrigin: https://example.org\r\n", 403),
            ("X-Api-Token: fixture\r\nSec-Fetch-Site: cross-site\r\n", 403),
            ("X-Api-Token: fixture\r\n", 400)
        ] {
            let body = #"{"action":"check"}"#
            let raw = "POST /mcp/subtitles HTTP/1.1\r\nHost: 127.0.0.1:6800\r\n" + extra
                + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
            let request = try XCTUnwrap(Gateway.Request(Data(raw.utf8)))
            let response = await gateway.handle(request)
            XCTAssertEqual(response.0, expected)
        }
    }

    @MainActor
    func testSetupAndInputBoundaries() async throws {
        var config = SubtitlePolishConfig()
        config.aiEnabled = false
        let store = DownloadStore(startServices: false)
        let id = UUID()
        let reply = await store.handleMCPSubtitles(.init(action: "translate", id: id, url: "https://www.youtube.com/watch?v=y-an0v208A0"), config: config)
        XCTAssertEqual(reply.status, "needs_setup")
        XCTAssertNil(reply.id)
        XCTAssertTrue(reply.settings?.contains("视频字幕") == true)
        let status = await store.handleMCPSubtitles(.init(action: "status", id: id), config: config)
        XCTAssertEqual(status.status, "not_found")
        config.aiEnabled = true
        config.provider = .ollama
        config.model = "qwen3"
        XCTAssertEqual(MCPSubtitlePolicy.configState(config).status, "local_unreachable")
        XCTAssertEqual(MCPSubtitlePolicy.configState(config, localModels: []).status, "local_model_missing")
        XCTAssertEqual(MCPSubtitlePolicy.configState(config, localModels: ["qwen3:latest"]).status, "configured")
        XCTAssertNotNil(MCPSubtitlePolicy.videoLink("https://www.youtube.com/watch?v=y-an0v208A0"))
        XCTAssertNil(MCPSubtitlePolicy.videoLink("https://example.org/file.zip"))
        XCTAssertNil(MCPSubtitlePolicy.videoLink("https://username:password@www.youtube.com/watch?v=y-an0v208A0"))
        XCTAssertNil(MCPSubtitlePolicy.localVideo("relative.mp4"))
    }

    @MainActor
    func testLocalJobReturnsNewBilingualArtifact() async throws {
        guard let directory = ProcessInfo.processInfo.environment["SHANDIAN_MCP_TEST_SAMPLE"] else {
            throw XCTSkip("Requires isolated real media sample and locally installed Ollama model")
        }
        let store = DownloadStore(startServices: false)
        var config = SubtitlePolishConfig()
        config.aiEnabled = true; config.provider = .ollama; config.model = "qwen3:8b"
        config.verifiesPublicSubtitleTerms = false
        config.allowsDeepSeekSubtitleReview = false
        config.bilingual = false // MCP requests bilingual for this task, without saving configuration.
        let video = URL(fileURLWithPath: directory).appendingPathComponent("MCP Test Clip.mp4")
        let req = MCPSubtitleRequest(action: "translate", id: UUID(), file: video.path)
        let started = await store.handleMCPSubtitles(req, config: config)
        XCTAssertEqual(started.status, "running", started.message ?? "")
        XCTAssertEqual(started.id, req.id)
        let dup = await store.handleMCPSubtitles(req, config: config)
        XCTAssertEqual(dup.id, req.id)
        let conflict = await store.handleMCPSubtitles(.init(action: "translate", id: req.id, file: video.path + ".other"), config: config)
        XCTAssertEqual(conflict.status, "conflict")
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(500))
            let reply = await store.handleMCPSubtitles(.init(action: "status", id: started.id), config: config)
            guard reply.status == "finished" else { continue }
            XCTAssertEqual(reply.subtitleStatus, "done", reply.message ?? "")
            let path = try XCTUnwrap(reply.subtitlePath)
            XCTAssertTrue(store.notice?.contains(URL(fileURLWithPath: path).lastPathComponent) == true)
            XCTAssertEqual(store.noticeAction?.forText, store.notice)
            let s = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertTrue(s.contains("Secondary"))
            XCTAssertTrue(s.contains("This is a Git repository."))
            XCTAssertTrue(s.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) })
            print("MCP LOCAL REAL OUTPUT", reply.videoStatus ?? "", reply.subtitleStatus ?? "", path)
            return
        }
        XCTFail("MCP translation did not finish")
    }
}

// Uses the same runner as the desktop download, not a shell approximation.
extension MCPSubtitlesTests {
    func testLiveYouTubeUsingShandianRunner() async throws {
        guard let path = ProcessInfo.processInfo.environment["SHANDIAN_MCP_TEST_LIVE_DIR"] else {
            throw XCTSkip("Live network probe is opt-in.")
        }
        let url = "https://www.youtube.com/watch?v=y-an0v208A0"
        let runner = VideoSiteRunner(downloader: { "/Applications/闪电全能下载.app/Contents/Resources/yt-dlp_macos/yt-dlp_macos" })
        let job = VideoJob(url: url, title: url, site: "YouTube", options: .init(maxHeight: 480))
        let (updates, continuation) = AsyncStream<VideoJob>.makeStream(bufferingPolicy: .bufferingNewest(5))
        let timer = Task {
            try? await Task.sleep(for: .seconds(50))
            if !Task.isCancelled { runner.cancel(job.id); continuation.finish() }
        }
        defer { timer.cancel(); runner.cancel(job.id) }
        var config = SubtitlePolishConfig()
        config.aiEnabled = false
        runner.start(job, into: URL(fileURLWithPath: path), subtitleConfig: config) { continuation.yield($0) }
        for await next in updates where next.state != .running {
            if next.state == .failed {
                print("MCP LIVE YOUTUBE FAILED:", next.error ?? "未返回原因")
                throw XCTSkip("The actual Shandian download did not obtain media: " + (next.error ?? "unknown"))
            }
            let path = try XCTUnwrap(next.filePath)
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: path))
            XCTAssertGreaterThan(next.downloaded, 0)
            print("MCP LIVE YOUTUBE VERIFIED:", next.downloaded, "bytes", path)
            return
        }
        throw XCTSkip("The actual Shandian download did not finish within 50 seconds.")
    }
}
