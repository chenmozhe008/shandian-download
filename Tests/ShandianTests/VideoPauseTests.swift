import Foundation
import Testing
@testable import Shandian

struct VideoPauseTests {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: VideoJob?
        func put(_ job: VideoJob) { lock.withLock { latest = job } }
        func get() -> VideoJob? { lock.withLock { latest } }
    }

    private func until(_ seconds: Double = 6, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(condition(), "Timed out waiting for downloader")
    }

    private func fixture(live: Bool = false) throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let bin = dir.appendingPathComponent("downloader")
        let script = """
        #!/bin/sh
        cd "$(dirname "$0")"
        echo "SDISLIVE \(live)"
        echo "SDFMT 18"
        echo "SDSIZE 32 NA NA"
        i=0
        while [ "$i" -lt 32 ]; do
          i=$((i+1)); printf x >> sample.mp4.part
          echo "SDPROG $i 32 NA NA downloading"
          sleep 0.07
        done
        echo "SDPROG 32 32 NA NA finished"
        mv sample.mp4.part sample.mp4
        echo "SDFILE $PWD/sample.mp4"
        """
        try Data(script.utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        return (dir, bin)
    }

    private func size(_ f: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: f.path)[.size]) as? NSNumber)?.intValue ?? 0
    }

    @Test func pauseStopsWritesAndContinueFinishesTheSameFile() async throws {
        let (dir, bin) = try fixture()
        let runner = VideoSiteRunner(downloader: { bin.path }, prepareRuntime: { _ in nil }, ffmpegPath: { nil })
        let job = VideoJob(url: "https://example.com/sample.mp4", title: "sample", site: "example.com")
        let results = Results()
        let part = dir.appendingPathComponent("sample.mp4.part")
        defer { runner.cancel(job.id); try? FileManager.default.removeItem(at: dir) }
        runner.start(job, into: dir, update: results.put)
        try await until { size(part) >= 3 && runner.pauseAvailability(job.id) == .running }
        try #require(runner.setPaused(job.id, paused: true))
        #expect(runner.pauseAvailability(job.id) == .paused)
        try await Task.sleep(for: .milliseconds(120))
        let pausedBytes = size(part)
        try await Task.sleep(for: .milliseconds(400))
        #expect(pausedBytes >= 3 && size(part) == pausedBytes)
        #expect(results.get()?.state != .done)
        try #require(runner.setPaused(job.id, paused: false))
        try await until { results.get()?.state == .done }
        #expect(size(dir.appendingPathComponent("sample.mp4")) == 32)
        #expect(FileManager.default.fileExists(atPath: part.path) == false)
    }

    @Test func cancellingWhilePausedReleasesTheProcessAndRetainsPartialBytes() async throws {
        let (dir, bin) = try fixture()
        let runner = VideoSiteRunner(downloader: { bin.path }, prepareRuntime: { _ in nil }, ffmpegPath: { nil })
        let job = VideoJob(url: "https://example.com/sample.mp4", title: "sample", site: "example.com")
        let results = Results()
        defer { runner.cancelAll(); try? FileManager.default.removeItem(at: dir) }
        runner.start(job, into: dir, update: results.put)
        try await until { runner.pauseAvailability(job.id) == .running }
        try #require(runner.setPaused(job.id, paused: true))
        runner.cancel(job.id)
        try await until { results.get()?.state == .failed }
        #expect(size(dir.appendingPathComponent("sample.mp4.part")) > 0)
        #expect(runner.pauseAvailability(job.id) == .unavailable)
    }

    @Test func liveRecordingDoesNotOfferTransferPause() async throws {
        let (dir, bin) = try fixture(live: true)
        let runner = VideoSiteRunner(downloader: { bin.path }, prepareRuntime: { _ in nil }, ffmpegPath: { nil })
        let job = VideoJob(url: "https://example.com/sample.mp4", title: "sample", site: "example.com")
        let results = Results()
        defer { runner.cancelAll(); try? FileManager.default.removeItem(at: dir) }
        runner.start(job, into: dir, update: results.put)
        try await until { results.get()?.isLive == true && size(dir.appendingPathComponent("sample.mp4.part")) >= 2 }
        #expect(runner.pauseAvailability(job.id) == .unavailable)
        #expect(!runner.setPaused(job.id, paused: true))
        try await until { results.get()?.state == .done }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHANDIAN_PAUSE_QA_URL"] != nil))
    func bundledDownloaderPausesAndResumesLocalHTTP() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = try #require(env["SHANDIAN_PAUSE_QA_URL"])
        let bin = try #require(env["SHANDIAN_PAUSE_QA_BIN"])
        let expected = try Data(contentsOf: URL(fileURLWithPath: try #require(env["SHANDIAN_PAUSE_QA_SAMPLE"])))
        let (dir, _) = try fixture()
        let runner = VideoSiteRunner(downloader: { bin }, prepareRuntime: { _ in nil }, ffmpegPath: { nil })
        let job = VideoJob(url: url, title: "sample", site: "localhost")
        let results = Results()
        defer { runner.cancelAll(); try? FileManager.default.removeItem(at: dir) }
        runner.start(job, into: dir, update: results.put)
        func partial() -> URL? {
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "part" }
        }
        try await until(24) { runner.pauseAvailability(job.id) == .running && (partial().map { size($0) } ?? 0) >= 65_536 }
        let part = try #require(partial())
        try #require(runner.setPaused(job.id, paused: true))
        try await Task.sleep(for: .milliseconds(350))
        let bytes = size(part)
        try await Task.sleep(for: .milliseconds(950))
        #expect(bytes > 0 && size(part) == bytes)
        try #require(runner.setPaused(job.id, paused: false))
        try await until(30) { results.get()?.state == .done }
        let path = try #require(results.get()?.filePath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == expected)
    }
}
