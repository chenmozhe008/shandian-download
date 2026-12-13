import Foundation
import XCTest
@testable import Shandian

final class RC1SubtitleEvidenceTests: XCTestCase {
    @MainActor
    func testLocalRealExcerpt() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["SHANDIAN_RC1_SUBTITLE_ROOT"] else { throw XCTSkip("Optional isolated local model test.") }
        let qa = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertTrue(EngineConfig.supportDir.resolvingSymlinksInPath().path.hasPrefix(qa.path + "/isolated-home/"))
        guard EngineConfig.supportDir.resolvingSymlinksInPath().path.hasPrefix(qa.path + "/isolated-home/") else { return }
        let video = qa.appendingPathComponent("verified-nasa/NASA excerpt.mp4")
        var config = SubtitlePolishConfig()
        config.aiEnabled = true
        config.provider = .ollama
        config.model = "qwen3:8b"
        config.verifiesPublicSubtitleTerms = false
        config.allowsDeepSeekSubtitleReview = false
        XCTAssertTrue(config.usesLocalEndpoint)
        XCTAssertTrue(config.effectiveAPIKey.isEmpty)
        let store = DownloadStore(startServices: false)
        let id = UUID()
        let clock = ContinuousClock.now
        let receipt = await store.handleMCPSubtitles(.init(action: "translate", id: id, file: video.path), config: config)
        XCTAssertEqual(receipt.status, "running", receipt.message ?? "")
        guard receipt.status == "running" else { return }
        for _ in 0..<100 {
            try await Task.sleep(for: .seconds(2))
            let reply = await store.handleMCPSubtitles(.init(action: "status", id: id), config: config)
            if reply.status != "finished" { continue }
            print("RC1_LOCAL_EXCERPT terminal", reply.subtitleStatus ?? "none", "elapsed", clock.duration(to: .now))
            XCTAssertEqual(reply.subtitleStatus, "done", reply.message ?? "")
            let path = try XCTUnwrap(reply.subtitlePath)
            XCTAssertTrue(path.hasPrefix(video.deletingLastPathComponent().path + "/"))
            let result = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertTrue(result.contains("Will climate change drastically reduce our food production"))
            XCTAssertTrue(result.contains("Secondary"))
            XCTAssertGreaterThan(result.unicodeScalars.filter { (0x4e00...0x9fff).contains($0.value) }.count, 35)
            return
        }
        XCTFail("No terminal result")
    }
}
