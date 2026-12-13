import Foundation

/// One logical submission. The placeholder ID is replaced by the actual engine receipt on acceptance.
struct BatchChime {
    enum Output: Equatable { case none, download, translation }
    private struct State {
        var remaining = Set<String>()
        var succeeded = false
        var translated = false
    }
    private var groups: [UUID: State] = [:]
    private var membership: [String: UUID] = [:]

    func contains(_ id: String) -> Bool { membership[id] != nil }

    mutating func register(_ id: String, group: UUID?) {
        guard let group, membership[id] == nil else { return }
        membership[id] = group
        groups[group, default: State()].remaining.insert(id)
    }

    mutating func accepted(_ placeholder: String, as id: String) {
        guard let group = membership.removeValue(forKey: placeholder) else { return }
        groups[group]?.remaining.remove(placeholder)
        register(id, group: group)
    }

    mutating func finish(_ id: String, succeeded: Bool, translated: Bool = false) -> Output {
        guard let group = membership.removeValue(forKey: id), var state = groups[group] else { return .none }
        state.remaining.remove(id)
        state.succeeded = state.succeeded || succeeded
        state.translated = state.translated || (succeeded && translated)
        if !state.remaining.isEmpty { groups[group] = state; return .none }
        groups[group] = nil
        if state.translated { return .translation }
        return state.succeeded ? .download : .none
    }
}

/// Limit submissions as well as transfers. Reserve a slot until the engine has reported the new job.
struct TransferAdmission {
    private(set) var waiting = [String]()
    private(set) var submitting = Set<String>()
    private(set) var awaitingPoll = Set<String>()
    mutating func enqueue(_ id: String) {
        guard !waiting.contains(id), !submitting.contains(id) else { return }
        waiting.append(id)
    }
    mutating func next(limit: Int, active: Int) -> String? {
        guard !waiting.isEmpty, active + submitting.count + awaitingPoll.count < max(1, limit) else { return nil }
        let id = waiting.removeFirst()
        submitting.insert(id)
        return id
    }
    mutating func release(_ id: String, receipt: String? = nil) {
        submitting.remove(id)
        if let receipt { awaitingPoll.insert(receipt) }
    }
    mutating func cancel(_ id: String) { waiting.removeAll { $0 == id } }
    mutating func observed(_ ids: Set<String>) { awaitingPoll.subtract(ids) }
}

/// The engine can report a very small transfer as complete before POST /tasks has returned its ID.
/// Keep the sound decision separate from per-item progress and do not claim a cancelled ticket.
@MainActor final class NativeReceiptGate {
    enum Outcome: Equatable {
        case accepted(String), duplicate, cancelled, withdrawalFailed
    }
    private var knownAtStart: [String: Set<String>] = [:]
    private var deferred: [String: Set<String>] = [:]
    private var cancelledReceipts: Set<String> = []

    func holdChime(for id: String) -> Bool {
        if cancelledReceipts.contains(id) { return true }
        let possible = Set(knownAtStart.compactMap { ticket, known in known.contains(id) ? nil : ticket })
        guard !possible.isEmpty else { return false }
        deferred[id, default: []].formUnion(possible)
        return true
    }

    func submit(ticket: String, knownIDs: Set<String>, pending: () -> Bool,
                create: @MainActor () async throws -> String,
                withdraw: @MainActor (String) async throws -> Void,
                accepted: (String, Bool) -> Void, releaseUnmatched: () -> Void) async throws -> Outcome {
        guard pending(), knownAtStart[ticket] == nil else { return .cancelled }
        knownAtStart[ticket] = knownIDs
        defer {
            knownAtStart[ticket] = nil
            for id in Array(deferred.keys) {
                deferred[id]?.remove(ticket)
                if deferred[id]?.isEmpty == true {
                    deferred[id] = nil
                    releaseUnmatched()
                }
            }
        }
        let id: String
        do { id = try await create() }
        catch {
            guard pending() else { return .cancelled }
            throw error
        }
        // Never delete a pre-existing task or an ID already claimed by another outstanding request.
        guard knownAtStart[ticket]?.contains(id) == false else { return .duplicate }
        for other in Array(knownAtStart.keys) where other != ticket {
            knownAtStart[other]?.insert(id)
        }
        let finishedEarly = deferred.removeValue(forKey: id) != nil
        guard pending() else {
            cancelledReceipts.insert(id)
            do { try await withdraw(id); return .cancelled }
            catch { return .withdrawalFailed }
        }
        // No suspension between checking intent and committing the corresponding Trash record.
        accepted(id, finishedEarly)
        return .accepted(id)
    }
}
