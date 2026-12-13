import Foundation
import Testing
@testable import Shandian

@MainActor struct NativeReceiptOrderTests {
    /// The callback runs while create is outstanding, not on an arbitrary sleep.
    @MainActor private final class FakeEngine {
        var rows = Set<String>()
        var removed = [String]()
        var beforeReceipt: (String) -> Void = { _ in }
        func create(_ id: String) async -> String {
            rows.insert(id)
            beforeReceipt(id)
            await Task.yield()
            return id
        }
        func withdraw(_ id: String) { rows.remove(id); removed.append(id) }
    }

    @Test func removeDuringCreatePreservesOldTrashRecordAndRetractsNewTask() async throws {
        let gate = NativeReceiptGate(), engine = FakeEngine()
        var pending = true
        var trash = ["original"]
        var chimes = 0
        engine.beforeReceipt = { id in
            pending = false
            if !gate.holdChime(for: id) { chimes += 1 }
        }
        let result = try await gate.submit(ticket: "placeholder", knownIDs: engine.rows,
            pending: { pending }, create: { await engine.create("new") },
            withdraw: { engine.withdraw($0) }, accepted: { _, _ in trash = [] },
            releaseUnmatched: { chimes += 1 })
        #expect(result == .cancelled)
        #expect(trash == ["original"])
        #expect(engine.rows.isEmpty && engine.removed == ["new"])
        #expect(chimes == 0)
        #expect(gate.holdChime(for: "new"))
    }

    @Test func cancelledDuplicateMustNeverWithdrawAnExistingTask() async throws {
        let gate = NativeReceiptGate(), engine = FakeEngine()
        engine.rows = ["existing"]
        var pending = true
        engine.beforeReceipt = { _ in pending = false }
        let result = try await gate.submit(ticket: "p", knownIDs: engine.rows,
            pending: { pending }, create: { await engine.create("existing") },
            withdraw: { engine.withdraw($0) }, accepted: { _, _ in Issue.record("duplicate was adopted") },
            releaseUnmatched: { Issue.record("no completion was submitted") })
        #expect(result == .duplicate)
        #expect(engine.removed.isEmpty && engine.rows == ["existing"])
    }

    @Test func pollingCompletesBeforeReceiptAndBatchStillChimesOnlyOnce() async throws {
        let gate = NativeReceiptGate(), engine = FakeEngine()
        let group = UUID()
        var tracker = BatchChime()
        tracker.register("A", group: group)
        tracker.register("B", group: group)
        var chimes = [BatchChime.Output]()
        engine.beforeReceipt = { id in
            if !gate.holdChime(for: id) { chimes.append(.download) }
        }
        for ticket in ["A", "B"] {
            let outcome = try await gate.submit(ticket: ticket, knownIDs: engine.rows,
                pending: { true }, create: { await engine.create("engine-" + ticket) },
                withdraw: { engine.withdraw($0) }, accepted: { id, early in
                    tracker.accepted(ticket, as: id)
                    if early {
                        let output = tracker.finish(id, succeeded: true)
                        if output != .none { chimes.append(output) }
                    }
                }, releaseUnmatched: { chimes.append(.download) })
            #expect(outcome == .accepted("engine-" + ticket))
            if ticket == "A" { #expect(chimes.isEmpty) }
        }
        #expect(chimes == [.download])
        #expect(engine.removed.isEmpty)
    }

    @Test func ordinarySingleCompletionIsNotSwallowedByUnrelatedSubmission() async throws {
        let gate = NativeReceiptGate()
        var released = 0
        var wasEarly = true
        let receipt = try await gate.submit(ticket: "T", knownIDs: ["old"], pending: { true },
            create: {
                #expect(!gate.holdChime(for: "old"))
                #expect(gate.holdChime(for: "other-new"))
                return "correct"
            }, withdraw: { _ in Issue.record("unexpected withdrawal") },
            accepted: { _, early in wasEarly = early }, releaseUnmatched: { released += 1 })
        #expect(receipt == .accepted("correct"))
        #expect(!wasEarly && released == 1)
    }

    @Test func failedWithdrawalDoesNotConsumeTrash() async throws {
        let gate = NativeReceiptGate()
        var wanted = true
        let receipt = try await gate.submit(ticket: "T", knownIDs: [], pending: { wanted },
            create: { wanted = false; return "new" },
            withdraw: { _ in throw CocoaError(.fileWriteNoPermission) },
            accepted: { _, _ in Issue.record("unexpected acceptance") },
            releaseUnmatched: { Issue.record("unexpected sound") })
        #expect(receipt == .withdrawalFailed)
    }

    @Test func crossedRepliesDoNotReleaseAnotherTicketsCompletion() async throws {
        let gate = NativeReceiptGate()
        let engine = FakeEngine()
        var accepted = [String]()
        var released = 0
        let outer = try await gate.submit(ticket: "first", knownIDs: [], pending: { true },
            create: {
                let inner = try await gate.submit(ticket: "second", knownIDs: [], pending: { true },
                    create: {
                        #expect(gate.holdChime(for: "early-first"))
                        #expect(gate.holdChime(for: "early-second"))
                        return "early-second"
                    }, withdraw: { engine.withdraw($0) },
                    accepted: { id, early in if early { accepted.append(id) } },
                    releaseUnmatched: { released += 1 })
                #expect(inner == .accepted("early-second"))
                #expect(released == 0)
                return "early-first"
            }, withdraw: { engine.withdraw($0) },
            accepted: { id, early in if early { accepted.append(id) } },
            releaseUnmatched: { released += 1 })
        #expect(outer == .accepted("early-first"))
        #expect(accepted == ["early-second", "early-first"])
        #expect(released == 0 && engine.removed.isEmpty)
    }
}
