import CryptoKit
import Foundation

/// Uses Baidu's authorized CLI, independently of the HTTP download engine.
@MainActor
final class BaiduDownloads {
    private struct Record: Codable {
        var id = UUID()
        let key: String
        let directory: URL
        var createdAt = Date()
        var file: URL?
        var bytes: Int64 = 0
        var failure: Failure?
        var cleanCloudCopy: Bool?
        var transferID: UUID?
        var expectedFiles: [String: Int64]?
        var cleanup: Cleanup?
    }

    private enum Cleanup: String, Codable {
        case pending, done, failed

        func message(transferID: UUID?) -> String {
            switch self {
            case .pending: L("正在清理网盘转存")
            case .done: L("网盘转存已清理")
            case .failed:
                String(format: L("网盘转存目录可在「我的应用数据 → bdpan → %@」手动清理。"),
                       transferID.map(BaiduDownloads.transferPath) ?? "Shandian")
            }
        }
    }

    private enum Failure: String, Codable {
        case expiredShare, unavailableShare, ownShare, downloadFailed, recoveryUnavailable

        var message: String {
            switch self {
            case .expiredShare: L("百度网盘分享已过期，请向分享者索取新链接。")
            case .unavailableShare: L("百度网盘报告分享链接异常，请打开分享页确认。")
            case .ownShare: L("百度网盘不允许转存自己分享的文件。请从网盘中的原文件下载。")
            case .downloadFailed: L("百度网盘下载未完成。请检查 bdpan 授权、转存空间和分享有效期。")
            case .recoveryUnavailable: L("暂时无法核对网盘转存，已保留本地临时文件。请检查百度网盘授权后重试。")
            }
        }
    }

    private struct CLIResponse: Decodable {
        struct Details: Decodable { let status: String? }
        let code: Int
        let error: String?
        let status: String?
        let data: Details?

        enum CodingKeys: String, CodingKey { case code, error, status, data }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            code = try fields.decode(Int.self, forKey: .code)
            error = try? fields.decode(String.self, forKey: .error)
            status = try? fields.decode(String.self, forKey: .status)
            data = try? fields.decode(Details.self, forKey: .data)
        }

        var failure: Failure? {
            if (data?.status ?? status) == "submitted" { return .downloadFailed }
            guard code != 0 else { return nil }
            if error?.contains("errno=13002,") == true { return .expiredShare }
            if error?.contains("errno=13001,") == true { return .unavailableShare }
            if error?.contains("errno=13045,") == true { return .ownShare }
            return .downloadFailed
        }
    }

    private struct CleanupResponse: Decodable {
        let code: Int?
        let status: String?

        var succeeded: Bool {
            if let code { return code == 0 }
            return status == "ok"
        }
    }

    private struct Progress {
        var time: TimeInterval
        var lastWrite: TimeInterval
        var bytes: Int64 = 0
        var speed: Int64 = 0
    }

    private struct ShareListing: Decodable {
        struct Entry: Decodable {
            let name: String
            let size: Int64
            let isDirectory: Bool

            enum CodingKeys: String, CodingKey {
                case name, size
                case isDirectory = "is_dir"
            }
        }

        let hasMore: Bool
        let items: [Entry]

        enum CodingKeys: String, CodingKey {
            case items
            case hasMore = "has_more"
        }

        var singleName: String? { !hasMore && items.count == 1 ? items.first?.name : nil }

        var totalBytes: Int64? {
            guard !hasMore, !items.isEmpty else { return nil }
            var total: Int64 = 0
            for item in items {
                guard !item.isDirectory, item.size >= 0, item.size <= Int64.max - total else { return nil }
                total += item.size
            }
            return total
        }

        var flatFiles: [String: Int64]? {
            guard totalBytes != nil else { return nil }
            var files: [String: Int64] = [:]
            for item in items {
                guard Self.validFilename(item.name), files.updateValue(item.size, forKey: item.name) == nil else {
                    return nil
                }
            }
            return files
        }

        private static func validFilename(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
        }
    }

    private struct CloudFile: Decodable, Sendable {
        let path: String
        let size: Int64
        let md5: String
        let isdir: Bool

        var name: String { (path as NSString).lastPathComponent }

        var contentMD5: String? {
            let bytes = Array(md5.lowercased().utf8)
            guard bytes.count == 32 else { return nil }
            let hex = Array("0123456789abcdef".utf8)
            if bytes.allSatisfy(hex.contains) { return String(decoding: bytes, as: UTF8.self) }

            // bdpan can return the alternate checksum format also handled by Windows.
            var digest = [UInt8](repeating: 0, count: 32)
            for (index, byte) in bytes.enumerated() {
                let digit: Int
                if index == 9 {
                    guard (103...118).contains(byte) else { return nil }
                    digit = Int(byte - 103)
                } else {
                    guard let value = hex.firstIndex(of: byte) else { return nil }
                    digit = value
                }
                digest[index ^ 8] = hex[digit ^ (index & 15)]
            }
            return String(decoding: digest, as: UTF8.self)
        }
    }

    private struct CloudListing: Decodable {
        struct Details: Decodable { let list: [CloudFile] }
        let files: [CloudFile]

        enum CodingKeys: String, CodingKey { case code, data }

        init(from decoder: Decoder) throws {
            if let entries = try? decoder.singleValueContainer().decode([CloudFile].self) {
                files = entries
                return
            }
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            guard try fields.decode(Int.self, forKey: .code) == 0 else {
                throw DecodingError.dataCorruptedError(forKey: .code, in: fields, debugDescription: "Unsuccessful bdpan listing")
            }
            if let entries = try? fields.decode([CloudFile].self, forKey: .data) {
                files = entries
            } else {
                files = try fields.decode(Details.self, forKey: .data).list
            }
        }
    }

    static let setupURL = URL(string: "https://github.com/baidu-netdisk/bdpan-storage")!

    static var executable: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".local/bin/bdpan"),
            URL(fileURLWithPath: "/opt/homebrew/bin/bdpan"),
            URL(fileURLWithPath: "/usr/local/bin/bdpan")
        ].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private let storage: URL
    private var records: [Record]
    private var runs: [UUID: Task<Void, Never>] = [:]
    private var processes: [UUID: Process] = [:]
    private var progress: [UUID: Progress] = [:]
    private var listingProcesses: [UUID: Process] = [:]
    private var listings: [UUID: ShareListing] = [:]
    private var shares: [UUID: URL] = [:]
    var onChange: (() -> Void)?
    var onNotice: ((String) -> Void)?

    init(storage: URL = EngineConfig.supportDir.appendingPathComponent("baidu-downloads.json")) {
        self.storage = storage
        records = (try? JSONDecoder().decode([Record].self, from: Data(contentsOf: storage))) ?? []
        for index in records.indices where records[index].cleanup == .pending {
            records[index].cleanup = .failed
        }
    }

    var items: [Item] {
        records.map { record in
            let listing = listings[record.id]
            let expected = record.expectedFiles
            let knownName = expected?.count == 1 ? expected?.keys.first : nil
            let title = record.file?.lastPathComponent ?? listing?.singleName ?? knownName ?? L("百度网盘分享文件")
            let status: Item.Status
            if record.file != nil { status = .done }
            else if runs[record.id] != nil { status = .running }
            else { status = .failed((record.failure ?? .downloadFailed).message) }
            let sample = progress[record.id]
            let downloaded = sample?.bytes ?? record.bytes
            let total = record.file == nil ? (listing?.totalBytes ?? expected?.values.reduce(0, +) ?? 0) : record.bytes
            return Item(id: record.id.uuidString, source: .baidu(record.id), title: title, rawTitle: title,
                        origin: "百度网盘", category: .cloud, status: status,
                        downloaded: downloaded, total: total >= downloaded ? total : 0,
                        speed: sample?.speed ?? 0, file: record.file,
                        createdAt: record.createdAt, thumbRemote: nil, linkKey: record.key, location: record.file,
                        avgSpeed: sample?.speed ?? 0, cleanupNotice: record.cleanup?.message(transferID: record.transferID))
        }
    }

    func refreshProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        for record in records where runs[record.id] != nil {
            let bytes = Self.stagedBytes(stage(record))
            guard var sample = progress[record.id], now > sample.time else { continue }
            if bytes > sample.bytes {
                let elapsed = now - (sample.speed > 0 ? sample.lastWrite : sample.time)
                sample.speed = Int64(Double(bytes - sample.bytes) / max(elapsed, 0.1))
                sample.lastWrite = now
            } else if bytes < sample.bytes || now - sample.lastWrite >= 5 {
                sample.speed = 0
            }
            sample.time = now
            sample.bytes = bytes
            progress[record.id] = sample
        }
    }

    private static func stagedBytes(_ staging: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(at: staging, includingPropertiesForKeys: keys) else { return 0 }
        var bytes: Int64 = 0
        for case let path as URL in files {
            guard let values = try? path.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            bytes += Int64(values.fileSize ?? 0)
        }
        return bytes
    }

    static func arguments(share: URL, local: URL, id: UUID) -> [String] {
        ["download", share.absoluteString, local.path + "/", "-t", transferPath(id), "--no-check-update", "--json"]
    }

    private nonisolated static func transferPath(_ id: UUID) -> String { "Shandian/\(id.uuidString)" }

    func start(share: URL, directory: URL, executable: URL, cleanCloudCopy: Bool = false) {
        var identity = URLComponents(url: share, resolvingAgainstBaseURL: false)
        identity?.scheme = "https"
        identity?.host = "pan.baidu.com"
        identity?.fragment = nil
        let identityQuery = identity?.queryItems?.filter { ["surl", "uk", "shareid"].contains($0.name) } ?? []
        identity?.queryItems = identityQuery.isEmpty ? nil : identityQuery
        let key = "baidu-share-" + SHA256.hash(data: Data((identity?.string ?? share.absoluteString).utf8)).description
        if let index = records.firstIndex(where: { $0.key == key && $0.file == nil }) {
            let previous = records[index]
            guard runs[previous.id] == nil else {
                onNotice?(L("这条百度网盘分享正在下载"))
                return
            }
            shares[previous.id] = share
            records[index].cleanCloudCopy = cleanCloudCopy
            run(records[index], share: share, executable: executable)
            return
        }
        let record = Record(key: key, directory: directory, cleanCloudCopy: cleanCloudCopy)
        records.append(record)
        shares[record.id] = share
        run(record, share: share, executable: executable)
    }

    func retry(_ id: UUID, executable: URL? = BaiduDownloads.executable) {
        guard runs[id] == nil, let record = records.first(where: { $0.id == id && $0.file == nil }) else { return }
        let share = shares[id]
        guard let executable, share != nil || (record.transferID != nil && record.expectedFiles != nil) else {
            onNotice?(L("请完成 bdpan 安装和百度账号授权，再粘贴原分享链接重试。"))
            return
        }
        run(record, share: share, executable: executable)
    }

    func remove(_ id: UUID) {
        runs[id]?.cancel()
        if let record = records.first(where: { $0.id == id }), runs[id] == nil {
            try? FileManager.default.removeItem(at: stage(record))
        }
        records.removeAll { $0.id == id }
        progress.removeValue(forKey: id)
        clearListing(id)
        shares.removeValue(forKey: id)
        if let task = processes[id], task.isRunning { task.terminate() }
        publish()
    }

    func shutdown() {
        for task in runs.values { task.cancel() }
        for process in processes.values where process.isRunning { process.terminate() }
        for process in listingProcesses.values where process.isRunning { process.terminate() }
    }

    private func stage(_ record: Record) -> URL {
        record.directory.appendingPathComponent(".shandian-baidu-\(record.id.uuidString)", isDirectory: true)
    }

    private func run(_ record: Record, share: URL?, executable: URL) {
        let staging = stage(record)
        runs[record.id] = Task {
            let now = ProcessInfo.processInfo.systemUptime
            progress[record.id] = Progress(time: now, lastWrite: now, bytes: record.bytes)
            if let share { fetchListing(for: record.id, share: share, executable: executable) }
            let failure: Failure?
            if let transferID = record.transferID, let expected = record.expectedFiles {
                if let files = await cloudFiles(for: record.id, transferID: transferID, expected: expected, executable: executable) {
                    failure = await recover(files, in: staging, id: record.id, executable: executable)
                } else if let share, Self.stagedBytes(staging) == 0, !Task.isCancelled {
                    failure = await downloadShare(record, share: share, executable: executable)
                } else {
                    failure = .recoveryUnavailable
                }
            } else if let share, !Task.isCancelled {
                failure = await downloadShare(record, share: share, executable: executable)
            } else {
                failure = .downloadFailed
            }
            runs.removeValue(forKey: record.id)
            if Task.isCancelled {
                if !records.contains(where: { $0.id == record.id }) {
                    try? FileManager.default.removeItem(at: staging)
                }
                return
            }
            finish(record, failure: failure, executable: executable)
        }
        publish()
    }

    private func downloadShare(_ record: Record, share: URL, executable: URL) async -> Failure? {
        let staging = stage(record)
        let transferID = UUID()
        do {
            if FileManager.default.fileExists(atPath: staging.path) {
                try FileManager.default.removeItem(at: staging)
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            onNotice?(L("无法启动百度网盘下载，请检查 bdpan 和本地保存位置。"))
            return .downloadFailed
        }
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return .downloadFailed }
        records[index].transferID = transferID
        records[index].bytes = 0
        publish()
        guard let result = await invoke(executable, Self.arguments(share: share, local: staging, id: transferID), id: record.id)
        else { return .downloadFailed }
        return result.failure
    }

    private func invoke(_ executable: URL, _ arguments: [String], id: UUID) async -> CLIResponse? {
        await output(executable, arguments, id: id).flatMap { try? JSONDecoder().decode(CLIResponse.self, from: $0) }
    }

    private func output(_ executable: URL, _ arguments: [String], id: UUID) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { return nil }
        processes[id] = process
        let data = await Task.detached { Self.readOutput(from: output.fileHandleForReading, process: process) }.value
        processes.removeValue(forKey: id)
        return data
    }

    private func cloudFiles(for id: UUID, transferID: UUID, expected: [String: Int64],
                            executable: URL) async -> [CloudFile]? {
        let directory = Self.transferPath(transferID)
        guard let data = await output(executable, ["ls", directory, "--limit", String(expected.count + 1),
                                                   "--no-check-update", "--json"], id: id),
              let listing = try? JSONDecoder().decode(CloudListing.self, from: data),
              listing.files.count == expected.count else { return nil }
        var names = Set<String>()
        for file in listing.files {
            guard !file.isdir, file.path == "/apps/bdpan/\(directory)/\(file.name)",
                  expected[file.name] == file.size, names.insert(file.name).inserted,
                  file.contentMD5 != nil
            else { return nil }
        }
        return listing.files
    }

    private func recover(_ files: [CloudFile], in staging: URL, id: UUID, executable: URL) async -> Failure? {
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try staging.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return .downloadFailed }
        } catch {
            return .downloadFailed
        }
        for file in files {
            guard !Task.isCancelled else { return .downloadFailed }
            let local = staging.appendingPathComponent(file.name)
            if await Task.detached(priority: .utility, operation: { Self.matches(local, file) }).value { continue }
            let remote = String(file.path.dropFirst("/apps/bdpan/".count))
            let scratch = staging.appendingPathComponent(".shandian-recovery-\(UUID())", isDirectory: true)
            let candidate = scratch.appendingPathComponent(file.name)
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: scratch) }
                guard let result = await invoke(executable, ["download", remote, candidate.path, "--no-check-update", "--json"], id: id)
                else { return .downloadFailed }
                if let failure = result.failure { return failure }
                guard !Task.isCancelled,
                      await Task.detached(priority: .utility, operation: { Self.matches(candidate, file) }).value
                else { return .downloadFailed }
                if FileManager.default.fileExists(atPath: local.path) {
                    _ = try FileManager.default.replaceItemAt(local, withItemAt: candidate)
                } else {
                    try FileManager.default.moveItem(at: candidate, to: local)
                }
            } catch {
                return .downloadFailed
            }
        }
        let names = Set(files.map(\.name))
        do {
            for leftover in try FileManager.default.contentsOfDirectory(atPath: staging.path) where !names.contains(leftover) {
                try FileManager.default.removeItem(at: staging.appendingPathComponent(leftover))
            }
            return nil
        } catch {
            return .downloadFailed
        }
    }

    private nonisolated static func matches(_ url: URL, _ file: CloudFile) -> Bool {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, Int64(info.fileSize ?? -1) == file.size,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var digest = Insecure.MD5()
        do {
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
            return digest.finalize().map { String(format: "%02x", $0) }.joined() == file.contentMD5
        } catch {
            return false
        }
    }

    private func fetchListing(for id: UUID, share: URL, executable: URL) {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["transfer", "list", share.absoluteString, "--json", "--no-check-update"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { return }
        listingProcesses[id] = process
        Task.detached { [weak self] in
            let listing = Self.readOutput(from: output.fileHandleForReading, process: process)
                .flatMap { try? JSONDecoder().decode(ShareListing.self, from: $0) }
            await self?.receiveListing(listing, for: id, process: process)
        }
    }

    private func receiveListing(_ listing: ShareListing?, for id: UUID, process: Process) {
        guard listingProcesses[id] === process else { return }
        listingProcesses.removeValue(forKey: id)
        if let listing {
            listings[id] = listing
            if let index = records.firstIndex(where: { $0.id == id }), records[index].expectedFiles == nil {
                records[index].expectedFiles = listing.flatFiles
            }
            publish()
        }
    }

    private func clearListing(_ id: UUID) {
        listings.removeValue(forKey: id)
        if let process = listingProcesses.removeValue(forKey: id), process.isRunning { process.terminate() }
    }

    private nonisolated static func readOutput(from output: FileHandle, process: Process) -> Data? {
        // Drain the pipe while bdpan runs. Never persist raw output from the CLI.
        let limit = 1024 * 1024
        var data = Data()
        while let chunk = try? output.read(upToCount: 16 * 1024), !chunk.isEmpty {
            if data.count <= limit { data.append(chunk) }
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0, data.count <= limit else { return nil }
        return data
    }

    private func finish(_ record: Record, failure: Failure?, executable: URL) {
        processes.removeValue(forKey: record.id)
        progress.removeValue(forKey: record.id)
        let expectedBytes = record.expectedFiles?.values.reduce(0, +) ?? listings[record.id]?.totalBytes
        clearListing(record.id)
        let staging = stage(record)
        guard let index = records.firstIndex(where: { $0.id == record.id }) else {
            try? FileManager.default.removeItem(at: staging)
            return
        }
        if failure == nil, let output = try? Self.commit(staging: staging, to: record.directory, expectedBytes: expectedBytes) {
            records[index].file = output.file
            records[index].bytes = output.bytes
            records[index].failure = nil
            shares.removeValue(forKey: record.id)
            if record.cleanCloudCopy == true, let transferID = records[index].transferID {
                records[index].cleanup = .pending
                guard publish() else {
                    records[index].cleanup = .failed
                    onChange?()
                    return
                }
                Task.detached { [weak self] in
                    let cleaned = Self.cleanTransfer(transferID, executable: executable)
                    await self?.finishCleanup(record.id, transferID: transferID, cleaned: cleaned)
                }
                return
            }
        } else {
            let reason = failure ?? .downloadFailed
            records[index].failure = reason
            if (reason == .downloadFailed || reason == .recoveryUnavailable), records[index].expectedFiles != nil {
                records[index].bytes = Self.stagedBytes(staging)
            } else {
                records[index].transferID = nil
                records[index].expectedFiles = nil
                records[index].bytes = 0
                try? FileManager.default.removeItem(at: staging)
            }
            onNotice?(reason.message)
        }
        publish()
    }

    private func finishCleanup(_ id: UUID, transferID: UUID, cleaned: Bool) {
        guard let index = records.firstIndex(where: { $0.id == id && $0.transferID == transferID }) else { return }
        records[index].cleanup = cleaned ? .done : .failed
        if !cleaned { onNotice?(Cleanup.failed.message(transferID: transferID)) }
        publish()
    }

    private nonisolated static func cleanTransfer(_ id: UUID, executable: URL) -> Bool {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["rm", transferPath(id), "--force", "--json", "--no-check-update"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { return false }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
        defer { timeout.cancel() }
        guard let data = readOutput(from: output.fileHandleForReading, process: process),
              let result = try? JSONDecoder().decode(CleanupResponse.self, from: data) else { return false }
        return result.succeeded
    }

    nonisolated static func commit(staging: URL, to directory: URL, expectedBytes: Int64? = nil) throws -> (file: URL, bytes: Int64) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        let children = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: Array(keys))
        let files = fm.enumerator(at: staging, includingPropertiesForKeys: Array(keys))
        var count = 0
        var bytes: Int64 = 0
        while let entry = files?.nextObject() as? URL {
            let metadata = try entry.resourceValues(forKeys: keys)
            guard metadata.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
            if metadata.isRegularFile == true {
                count += 1
                bytes += Int64(metadata.fileSize ?? 0)
            }
        }
        guard count > 0, !children.isEmpty, expectedBytes.map({ $0 == bytes }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let single = children.count == 1
        let source = single ? children[0] : staging
        let name = single ? source.lastPathComponent : L("百度网盘分享文件")
        let ext = single ? (name as NSString).pathExtension : ""
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var target = directory.appendingPathComponent(name)
        var sequence = 2
        while true {
            do {
                try fm.moveItem(at: source, to: target)
                if single { try? fm.removeItem(at: staging) }
                return (target, bytes)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                let suffix = ext.isEmpty ? "" : "." + ext
                target = directory.appendingPathComponent("\(stem) (\(sequence))\(suffix)")
                sequence += 1
            }
        }
    }

    @discardableResult
    private func publish() -> Bool {
        defer { onChange?() }
        do {
            try PrivateFile.write(JSONEncoder().encode(records), to: storage)
            return true
        } catch {
            onNotice?(L("无法保存百度网盘下载记录"))
            return false
        }
    }
}
