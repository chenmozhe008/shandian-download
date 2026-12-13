import Darwin
import Foundation

/// 只有任务快照、续传凭据、暂停回读都可信时才允许停旧内核。
enum EngineHandoff {
    enum Failure: Error { case incomplete, notPaused, notSaved, invalidFile, cannotSwap, cannotRestore }
    private static let active: Set<String> = ["running", "ready", "wait"]
    private static let inactive: Set<String> = ["pause", "done", "error"]

    @MainActor static func prepare(known: Set<String>, protected: Set<String>,
                                  snapshot: () async throws -> [EngineTask],
                                  remember: (Set<String>) -> Bool,
                                  pause: () async throws -> Void) async throws -> [EngineTask] {
        try Task.checkCancellation()
        let before = try await snapshot()
        let ids = Set(before.map(\.id))
        guard ids.count == before.count, !ids.contains(""), ids.isSuperset(of: known),
              before.allSatisfy({ active.contains($0.status) || inactive.contains($0.status) })
        else { throw Failure.incomplete }
        let running = Set(before.filter { active.contains($0.status) }.map(\.id)).subtracting(protected)
        guard remember(running) else { throw Failure.notSaved }
        try Task.checkCancellation()
        try await pause()
        let after = try await snapshot()
        guard ids.count == after.count, ids == Set(after.map(\.id)),
              after.allSatisfy({ inactive.contains($0.status) }) else { throw Failure.notPaused }
        try Task.checkCancellation()
        return before
    }

    /// 缺席、未知状态都不代表已结束；不得清掉尚未确认的续传凭据。
    static func unconfirmed(_ requested: Set<String>, in tasks: [EngineTask]) -> Set<String> {
        requested.subtracting(tasks.filter { active.contains($0.status) || inactive.contains($0.status) }.map(\.id))
    }

    struct Deployment {
        fileprivate let target: URL
        fileprivate let previous: URL?
        func commit() {
            if let previous { try? FileManager.default.removeItem(at: previous) }
        }
        func rollback() throws {
            if let previous {
                guard renamex_np(previous.path, target.path, UInt32(RENAME_SWAP)) == 0
                else { throw Failure.cannotRestore }
                try? FileManager.default.removeItem(at: previous)
            } else {
                try FileManager.default.removeItem(at: target)
            }
        }
    }

    /// 内核任务库不参与替换。暂存、校验和交换均在同一卷；启动确认前一直保留旧二进制。
    static func deploy(from source: URL, to target: URL,
                       staged: ((URL) throws -> Void)? = nil) throws -> Deployment {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        func executable(_ url: URL) -> Bool {
            let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            return type == .typeRegular && fm.isExecutableFile(atPath: url.path)
        }
        let replacing = fm.fileExists(atPath: target.path)
        guard source.standardizedFileURL != target.standardizedFileURL,
              executable(source), !replacing || executable(target) else { throw Failure.invalidFile }
        let temporary = parent.appendingPathComponent(".gopeed-stage-" + UUID().uuidString)
        var switched = false
        defer { if !switched { try? fm.removeItem(at: temporary) } }
        let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
        try fm.copyItem(at: source, to: temporary)
        try staged?(temporary)
        guard !bytes.isEmpty, executable(temporary),
              try Data(contentsOf: temporary, options: .mappedIfSafe) == bytes
        else { throw Failure.invalidFile }
        let flags = replacing ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(temporary.path, target.path, UInt32(flags)) == 0 else { throw Failure.cannotSwap }
        switched = true
        return Deployment(target: target, previous: replacing ? temporary : nil)
    }
}
