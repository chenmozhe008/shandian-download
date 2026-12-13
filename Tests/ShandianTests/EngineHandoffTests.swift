import Foundation
import Testing
@testable import Shandian

@MainActor
struct EngineHandoffTests {
    private func task(_ id: String, _ status: String) -> EngineTask {
        EngineTask(id: id, status: status, meta: .init(req: .init(url: "https://sample.invalid/a")),
                   progress: .init(speed: 0, downloaded: 0))
    }

    @Test func cannotPauseOrStopOnBadInitialSnapshot() async {
        for first in [nil, [], [task("a", "running"), task("a", "running")],
                      [task("a", "unknown")], [task("b", "running")]] as [[EngineTask]?] {
            var attempted = false
            let outcome = try? await EngineHandoff.prepare(known: ["a"], protected: [],
                snapshot: { guard let first else { throw CocoaError(.fileReadUnknown) }; return first },
                remember: { _ in attempted = true; return true }, pause: { attempted = true })
            #expect(outcome == nil && !attempted)
        }
    }

    @Test func cannotPauseWhenResumeInformationCouldNotBeSaved() async {
        var paused = false
        let outcome = try? await EngineHandoff.prepare(known: [], protected: [],
            snapshot: { [task("a", "running")] }, remember: { _ in false }, pause: { paused = true })
        #expect(outcome == nil && !paused)
    }

    @Test func failedPauseOrPartialReadbackNeverApprovesSwap() async {
        for readback in [nil, [], [task("a", "running")], [task("b", "pause")],
                         [task("a", "pause"), task("b", "pause")]] as [[EngineTask]?] {
            var paused = false
            var recorded = Set<String>()
            let outcome = try? await EngineHandoff.prepare(known: [], protected: [],
                snapshot: { paused ? readback ?? [] : [task("a", "running")] },
                remember: { recorded = $0; return true },
                pause: { guard readback != nil else { throw CocoaError(.fileReadUnknown) }; paused = true })
            #expect(outcome == nil && recorded == ["a"])
        }
    }

    @Test func successfulPausePreservesOnlyActiveUnprotectedJobs() async throws {
        var events = [String]()
        var remembered = Set<String>()
        let outcome = try await EngineHandoff.prepare(known: ["a"], protected: ["cloud"],
            snapshot: {
                let before = events.isEmpty
                events.append("snapshot")
                return [task("a", before ? "wait" : "pause"), task("b", "pause"),
                        task("cloud", before ? "running" : "pause"), task("d", "done")]
            },
            remember: { events.append("saved"); remembered = $0; return true },
            pause: { events.append("paused") })
        #expect(outcome.count == 4 && remembered == ["a"])
        #expect(events == ["snapshot", "saved", "paused", "snapshot"])
    }

    @Test func missingAndUnknownResumeIDsRemainPending() {
        let waiting = EngineHandoff.unconfirmed(["a", "b", "c", "d"],
            in: [task("a", "pause"), task("c", "unknown"), task("d", "done")])
        #expect(waiting == ["b", "c"])
    }

    @Test func deploymentVerifiesBeforeSwitchingAndRollsBackOnFailure() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old")
        let source = dir.appendingPathComponent("new")
        let db = dir.appendingPathComponent("tasks.db")
        let a = Data("previous".utf8), b = Data("candidate".utf8), records = Data("test only".utf8)
        try a.write(to: old)
        try b.write(to: source)
        try records.write(to: db)
        for file in [old, source] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        let full = try? EngineHandoff.deploy(from: source, to: old) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let afterFull = try Data(contentsOf: old)
        #expect(full == nil && afterFull == a)
        let corrupt = try? EngineHandoff.deploy(from: source, to: old) { try Data().write(to: $0) }
        let afterCorrupt = try Data(contentsOf: old)
        #expect(corrupt == nil && afterCorrupt == a)
        let update = try EngineHandoff.deploy(from: source, to: old)
        let next = try Data(contentsOf: old)
        #expect(next == b)
        try update.rollback()
        let restored = try Data(contentsOf: old)
        #expect(restored == a)
        let retry = try EngineHandoff.deploy(from: source, to: old)
        retry.commit()
        let confirmed = try Data(contentsOf: old)
        let remaining = try fm.contentsOfDirectory(atPath: dir.path)
        let saved = try Data(contentsOf: db)
        #expect(confirmed == b && saved == records && remaining.count == 3)
    }
}
