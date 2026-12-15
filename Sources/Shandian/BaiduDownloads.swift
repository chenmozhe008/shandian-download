import CryptoKit
import Foundation

/// Uses Baidu's authorized CLI, independently of the HTTP download engine.
@MainActor
final class BaiduDownloads {
    struct SharePreviewFile: Identifiable, Hashable, Sendable {
        let id: String
        let fsID: String?
        let name: String
        let relativePath: String
        let size: Int64

        init(id: String, fsID: String? = nil, name: String, relativePath: String, size: Int64) {
            self.id = id
            self.fsID = fsID
            self.name = name
            self.relativePath = relativePath
            self.size = size
        }
    }

    struct SharePreview: Sendable {
        let title: String?
        let files: [SharePreviewFile]
        let totalBytes: Int64
        let truncated: Bool
    }

    @MainActor static var cachedAccountStatus: AccountStatus?

    struct AccountStatus: Sendable {
        let version: String?
        let authorized: Bool
        let freeBytes: Int64?
        let message: String
    }

    private struct Record: Codable {
        var id = UUID()
        let key: String
        let directory: URL
        var createdAt = Date()
        var file: URL?
        var bytes: Int64 = 0
        var failure: Failure?
        var failureMessage: String?
        var cleanCloudCopy: Bool?
        var transferID: UUID?
        var expectedFiles: [String: Int64]?
        var knownTitle: String?
        var knownTotalBytes: Int64?
        var selectedFSIDs: [String]?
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
        case expiredShare, unavailableShare, ownShare, wrongPasscode, downloadFailed, recoveryUnavailable

        var message: String {
            switch self {
            case .expiredShare: L("百度网盘分享已过期，请向分享者索取新链接。")
            case .unavailableShare: L("百度网盘报告分享链接异常，请打开分享页确认。")
            case .ownShare: L("百度网盘不允许转存自己分享的文件。请从网盘中的原文件下载。")
            case .wrongPasscode: L("百度网盘提取码错误，请核对提取码后重试。")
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

        init(code: Int, error: String?, status: String? = nil, data: Details? = nil) {
            self.code = code
            self.error = error
            self.status = status
            self.data = data
        }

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
            if error?.contains("errno=13002") == true || error?.contains("已过期") == true || error?.contains("已失效") == true { return .expiredShare }
            if error?.contains("errno=13001") == true || error?.contains("不存在") == true { return .unavailableShare }
            if error?.contains("errno=13045") == true || error?.contains("自己分享") == true { return .ownShare }
            if error?.contains("提取码错误") == true || error?.contains("errno=-9") == true || error?.contains("密码错误") == true { return .wrongPasscode }
            return .downloadFailed
        }

        var readableError: String? {
            guard let failure else { return nil }
            if failure != .downloadFailed { return failure.message }
            if let raw = error?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let sanitized = raw.replacingOccurrences(of: #"https?://[^\s]+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !sanitized.isEmpty {
                    return String(format: L("百度网盘下载未完成：%@"), String(sanitized.prefix(160)))
                }
            }
            return failure.message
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
        var smoothSpeed: Int64 = 0
    }

    private struct ShareListing: Decodable {
        struct Entry: Decodable {
            let name: String
            let size: Int64
            let isDirectory: Bool
            let path: String?
            let fsID: String?

            enum CodingKeys: String, CodingKey {
                case name, size, path
                case isDirectory = "is_dir"
                case fsID = "fs_id"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decode(String.self, forKey: .name)
                size = (try? c.decode(Int64.self, forKey: .size)) ?? 0
                isDirectory = (try? c.decode(Bool.self, forKey: .isDirectory)) ?? false
                path = try? c.decode(String.self, forKey: .path)
                if let str = try? c.decode(String.self, forKey: .fsID) {
                    fsID = str
                } else if let num = try? c.decode(Int64.self, forKey: .fsID) {
                    fsID = String(num)
                } else {
                    fsID = nil
                }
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
            let cleanTitle = record.file?.lastPathComponent ?? record.knownTitle ?? listing?.singleName ?? knownName ?? L("百度网盘分享文件")
            var title = cleanTitle
            if let picked = record.selectedFSIDs, !picked.isEmpty {
                title += String(format: L(" · 部分下载（%d 个文件）"), picked.count)
            }
            let status: Item.Status
            if record.file != nil { status = .done }
            else if runs[record.id] != nil { status = .running }
            else {
                let message = record.failureMessage ?? (record.failure ?? .downloadFailed).message
                status = .failed(message)
            }
            let sample = progress[record.id]
            let downloaded = sample?.bytes ?? record.bytes
            let total = record.file == nil
                ? (listing?.totalBytes ?? record.knownTotalBytes ?? expected?.values.reduce(0, +) ?? 0)
                : record.bytes
            let staging = stage(record)
            let revealTarget = record.file ?? (FileManager.default.fileExists(atPath: staging.path) ? staging : record.directory)
            return Item(id: record.id.uuidString, source: .baidu(record.id), title: title, rawTitle: cleanTitle,
                        origin: "百度网盘", category: .cloud, status: status,
                        downloaded: downloaded, total: total >= downloaded ? total : 0,
                        speed: sample?.speed ?? 0, file: record.file,
                        createdAt: record.createdAt, thumbRemote: nil, linkKey: record.key, location: revealTarget,
                        avgSpeed: sample?.smoothSpeed ?? sample?.speed ?? 0, cleanupNotice: record.cleanup?.message(transferID: record.transferID))
        }
    }

    func refreshProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        for record in records where runs[record.id] != nil {
            let bytes = Self.stagedBytes(stage(record))
            guard var sample = progress[record.id], now > sample.time else { continue }
            if bytes > sample.bytes {
                let elapsed = now - (sample.speed > 0 ? sample.lastWrite : sample.time)
                let instant = Int64(Double(bytes - sample.bytes) / max(elapsed, 0.1))
                sample.speed = instant
                sample.smoothSpeed = sample.smoothSpeed > 0
                    ? Int64(Double(sample.smoothSpeed) * 0.8 + Double(instant) * 0.2)
                    : instant
                sample.lastWrite = now
            } else if bytes < sample.bytes || now - sample.lastWrite >= 5 {
                sample.speed = 0
                sample.smoothSpeed = 0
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

    private nonisolated static func sanitizedShareURL(_ share: URL) -> URL {
        guard var parts = URLComponents(url: share, resolvingAgainstBaseURL: false) else { return share }
        parts.fragment = nil
        return parts.url ?? share
    }

    static func arguments(share: URL, local: URL, id: UUID) -> [String] {
        ["download", sanitizedShareURL(share).absoluteString, local.path + "/", "-t", transferPath(id), "--no-check-update", "--json"]
    }

    private nonisolated static func transferPath(_ id: UUID) -> String { "Shandian/\(id.uuidString)" }

    func start(share: URL, directory: URL, executable: URL, cleanCloudCopy: Bool = false,
               knownTitle: String? = nil, knownTotalBytes: Int64? = nil, selectedFSIDs: [String]? = nil) {
        var identity = URLComponents(url: share, resolvingAgainstBaseURL: false)
        identity?.scheme = "https"
        identity?.host = "pan.baidu.com"
        identity?.fragment = nil
        let identityQuery = identity?.queryItems?.filter { ["surl", "uk", "shareid"].contains($0.name) } ?? []
        identity?.queryItems = identityQuery.isEmpty ? nil : identityQuery
        let key = "baidu-share-" + SHA256.hash(data: Data((identity?.string ?? share.absoluteString).utf8)).description
        let normalizedSelected = selectedFSIDs?.isEmpty == false ? selectedFSIDs : nil
        if let index = records.firstIndex(where: { $0.key == key && $0.file == nil }) {
            let previous = records[index]
            guard runs[previous.id] == nil else {
                onNotice?(L("这条百度网盘分享正在下载"))
                return
            }
            shares[previous.id] = share
            records[index].cleanCloudCopy = cleanCloudCopy
            if records[index].selectedFSIDs != normalizedSelected {
                records[index].transferID = nil
                records[index].expectedFiles = nil
                records[index].selectedFSIDs = normalizedSelected
            }
            if let knownTitle, !knownTitle.isEmpty { records[index].knownTitle = knownTitle }
            if let knownTotalBytes, knownTotalBytes > 0 { records[index].knownTotalBytes = knownTotalBytes }
            records[index].failureMessage = nil
            run(records[index], share: share, executable: executable)
            return
        }
        let record = Record(key: key, directory: directory, cleanCloudCopy: cleanCloudCopy,
                            knownTitle: knownTitle, knownTotalBytes: knownTotalBytes, selectedFSIDs: normalizedSelected)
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
            if let share, record.selectedFSIDs == nil { fetchListing(for: record.id, share: share, executable: executable) }
            // Interrupted transfers may have reached the cloud before the separate listing completed.
            // On retry, resolve the expected files before reusing that transfer; never guess from local names.
            if record.transferID != nil, record.expectedFiles == nil {
                await waitForRecoveryListing(record.id)
            }
            let recoveryRecord = records.first(where: { $0.id == record.id }) ?? record
            let result: (failure: Failure?, message: String?)
            if let transferID = recoveryRecord.transferID, let expected = recoveryRecord.expectedFiles {
                if let files = await cloudFiles(for: record.id, transferID: transferID, expected: expected, executable: executable) {
                    result = await recover(files, in: staging, id: record.id, executable: executable)
                } else if let share, Self.stagedBytes(staging) == 0, !Task.isCancelled {
                    if let fsIDs = record.selectedFSIDs, !fsIDs.isEmpty {
                        result = await downloadSelected(record, share: share, fsIDs: fsIDs, executable: executable)
                    } else {
                        result = await downloadShare(record, share: share, executable: executable)
                    }
                } else {
                    result = (.recoveryUnavailable, nil)
                }
            } else if recoveryRecord.transferID != nil, Self.stagedBytes(staging) > 0 {
                result = (.recoveryUnavailable, nil)
            } else if let share, !Task.isCancelled {
                if let fsIDs = record.selectedFSIDs, !fsIDs.isEmpty {
                    result = await downloadSelected(record, share: share, fsIDs: fsIDs, executable: executable)
                } else {
                    result = await downloadShare(record, share: share, executable: executable)
                }
            } else {
                result = (.downloadFailed, nil)
            }
            if result.failure == .downloadFailed,
               records.contains(where: { $0.id == record.id && $0.transferID != nil && $0.expectedFiles == nil }) {
                await waitForRecoveryListing(record.id)
            }
            runs.removeValue(forKey: record.id)
            if Task.isCancelled {
                if !records.contains(where: { $0.id == record.id }) {
                    try? FileManager.default.removeItem(at: staging)
                }
                return
            }
            finish(record, failure: result.failure, failureMessage: result.message, executable: executable)
        }
        publish()
    }

    private func downloadSelected(_ record: Record, share: URL, fsIDs: [String], executable: URL) async -> (failure: Failure?, message: String?) {
        let staging = stage(record)
        let transferID = UUID()
        do {
            if FileManager.default.fileExists(atPath: staging.path) {
                try FileManager.default.removeItem(at: staging)
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            onNotice?(L("无法启动百度网盘下载，请检查 bdpan 和本地保存位置。"))
            return (.downloadFailed, nil)
        }
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return (.downloadFailed, nil) }
        records[index].transferID = transferID
        records[index].bytes = 0
        records[index].failureMessage = nil
        publish()

        let directory = Self.transferPath(transferID)
        let selectArgs = ["transfer", "select", Self.sanitizedShareURL(share).absoluteString,
                          "-d", directory, "--fsid", fsIDs.joined(separator: ","),
                          "--no-check-update", "--json"]
        struct SelectResponse: Decodable {
            let code: Int?
            let status: String?
            let error: String?
        }

        // 先建好转存目录；百度偶尔会对建目录返回临时错误（errno=20013），选择性转存本身不会自动重试，这里重试几次
        _ = await output(executable, ["mkdir", directory, "--no-check-update", "--json"], id: record.id)
        var selectOK = false
        var lastFailure: (failure: Failure?, message: String?) = (.downloadFailed, nil)
        for attempt in 0..<4 {
            guard !Task.isCancelled else { return (.downloadFailed, nil) }
            let captured = await captureOutput(executable, selectArgs, id: record.id)
            guard !Task.isCancelled else { return (.downloadFailed, nil) }
            let sliced = captured.stdout.flatMap { Self.extractJSONObject(from: $0) }
            let json = sliced ?? captured.stdout
            if let json, let errResp = try? JSONDecoder().decode(CLIResponse.self, from: json), errResp.code != 0 {
                lastFailure = (errResp.failure, errResp.readableError)
                let raw = errResp.error ?? ""
                let transient = raw.contains("20013") || raw.contains("mkdir") || raw.contains("403")
                if transient && attempt < 3 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                if transient { lastFailure = (.downloadFailed, L("百度网盘暂时拒绝了转存请求，请稍后点重试。")) }
                return lastFailure
            }
            if captured.reason == .exit, captured.status == 0, let json,
               let resp = try? JSONDecoder().decode(SelectResponse.self, from: json) {
                let ok = resp.code.map { $0 == 0 } ?? (resp.status == "submitted" || resp.status == "ok")
                if ok { selectOK = true; break }
            }
            let errText = Self.meaningfulErrorText(from: captured.stderr)
                ?? Self.meaningfulErrorText(from: captured.stdout)
            if let errText {
                let cli = CLIResponse(code: captured.status != 0 ? Int(captured.status) : 1, error: errText)
                lastFailure = (cli.failure, cli.readableError)
                let transient = errText.contains("20013") || errText.contains("mkdir") || errText.contains("403")
                if transient && attempt < 3 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                if transient { lastFailure = (.downloadFailed, L("百度网盘暂时拒绝了转存请求，请稍后点重试。")) }
            }
            break
        }
        if !selectOK { return lastFailure }

        // 异步转存任务提交后轮询云端目录直至所选文件就绪
        var transferredFiles: [CloudFile] = []
        var stablePolls = 0
        var lastCount = 0
        for attempt in 0..<25 {
            guard !Task.isCancelled else { return (.downloadFailed, nil) }
            if let data = await output(executable, ["ls", directory, "--limit", String(max(fsIDs.count * 4, 100)),
                                                    "--no-check-update", "--json"], id: record.id),
               let listing = try? JSONDecoder().decode(CloudListing.self, from: data) {
                let regular = listing.files.filter { !$0.isdir }
                if regular.count >= fsIDs.count {
                    transferredFiles = regular
                    break
                }
                if !regular.isEmpty {
                    transferredFiles = regular
                    if regular.count == lastCount {
                        stablePolls += 1
                    } else {
                        lastCount = regular.count
                        stablePolls = 0
                    }
                    if attempt >= 5 && stablePolls >= 2 { break }
                }
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        guard !transferredFiles.isEmpty else {
            return (.downloadFailed, L("百度网盘转存所选文件超时，请稍后重试。"))
        }

        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx].expectedFiles = Dictionary(transferredFiles.map { ($0.name, $0.size) }, uniquingKeysWith: { first, _ in first })
            records[idx].knownTotalBytes = transferredFiles.reduce(0) { $0 + $1.size }
            publish()
        }

        for file in transferredFiles {
            guard !Task.isCancelled else { return (.downloadFailed, nil) }
            let remote = String(file.path.dropFirst("/apps/bdpan/".count))
            let local = staging.appendingPathComponent(file.name)
            guard let result = await invoke(executable, ["download", remote, local.path, "--no-check-update", "--json"], id: record.id)
            else { return (.downloadFailed, nil) }
            if let failure = result.failure { return (failure, result.readableError) }
            guard !Task.isCancelled,
                  await Task.detached(priority: .utility, operation: { Self.matchesSize(local, file) }).value
            else { return (.downloadFailed, nil) }
        }
        return (nil, nil)
    }

    private func downloadShare(_ record: Record, share: URL, executable: URL) async -> (failure: Failure?, message: String?) {
        let staging = stage(record)
        let transferID = UUID()
        do {
            if FileManager.default.fileExists(atPath: staging.path) {
                try FileManager.default.removeItem(at: staging)
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            onNotice?(L("无法启动百度网盘下载，请检查 bdpan 和本地保存位置。"))
            return (.downloadFailed, nil)
        }
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return (.downloadFailed, nil) }
        records[index].transferID = transferID
        records[index].bytes = 0
        records[index].failureMessage = nil
        publish()
        guard let result = await invoke(executable, Self.arguments(share: share, local: staging, id: transferID), id: record.id)
        else { return (.downloadFailed, nil) }
        return (result.failure, result.readableError)
    }

    private func invoke(_ executable: URL, _ arguments: [String], id: UUID) async -> CLIResponse? {
        let captured = await captureOutput(executable, arguments, id: id)
        if let stdout = captured.stdout {
            if let decoded = try? JSONDecoder().decode(CLIResponse.self, from: stdout) {
                return decoded
            }
            if let sliced = Self.extractJSONObject(from: stdout),
               let decoded = try? JSONDecoder().decode(CLIResponse.self, from: sliced) {
                return decoded
            }
        }
        let errText = Self.meaningfulErrorText(from: captured.stderr)
            ?? Self.meaningfulErrorText(from: captured.stdout)
        if let errText {
            return CLIResponse(code: captured.status != 0 ? Int(captured.status) : 1, error: errText)
        }
        return nil
    }

    private func output(_ executable: URL, _ arguments: [String], id: UUID) async -> Data? {
        let captured = await captureOutput(executable, arguments, id: id)
        guard captured.reason == .exit, captured.status == 0 else { return nil }
        return captured.stdout
    }

    private func captureOutput(_ executable: URL, _ arguments: [String], id: UUID) async -> (stdout: Data?, stderr: Data?, reason: Process.TerminationReason, status: Int32) {
        guard !Task.isCancelled else { return (nil, nil, .exit, -1) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() }
        catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return (nil, nil, .exit, -1)
        }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        processes[id] = process
        let captured = await Task.detached { Self.readPipes(stdout: outPipe.fileHandleForReading, stderr: errPipe.fileHandleForReading, process: process) }.value
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()
        processes.removeValue(forKey: id)
        return captured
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

    private func recover(_ files: [CloudFile], in staging: URL, id: UUID, executable: URL) async -> (failure: Failure?, message: String?) {
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try staging.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { return (.downloadFailed, nil) }
        } catch {
            return (.downloadFailed, nil)
        }
        for file in files {
            guard !Task.isCancelled else { return (.downloadFailed, nil) }
            let local = staging.appendingPathComponent(file.name)
            if await Task.detached(priority: .utility, operation: { Self.matches(local, file) }).value { continue }
            let remote = String(file.path.dropFirst("/apps/bdpan/".count))
            let scratch = staging.appendingPathComponent(".shandian-recovery-\(UUID())", isDirectory: true)
            let candidate = scratch.appendingPathComponent(file.name)
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: scratch) }
                guard let result = await invoke(executable, ["download", remote, candidate.path, "--no-check-update", "--json"], id: id)
                else { return (.downloadFailed, nil) }
                if let failure = result.failure { return (failure, result.readableError) }
                guard !Task.isCancelled,
                      await Task.detached(priority: .utility, operation: { Self.matchesSize(candidate, file) }).value
                else { return (.downloadFailed, nil) }
                if FileManager.default.fileExists(atPath: local.path) {
                    _ = try FileManager.default.replaceItemAt(local, withItemAt: candidate)
                } else {
                    try FileManager.default.moveItem(at: candidate, to: local)
                }
            } catch {
                return (.downloadFailed, nil)
            }
        }
        let names = Set(files.map(\.name))
        do {
            for leftover in try FileManager.default.contentsOfDirectory(atPath: staging.path) where !names.contains(leftover) {
                try FileManager.default.removeItem(at: staging.appendingPathComponent(leftover))
            }
            return (nil, nil)
        } catch {
            return (.downloadFailed, nil)
        }
    }

    private nonisolated static func matchesSize(_ url: URL, _ file: CloudFile) -> Bool {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, Int64(info.fileSize ?? -1) == file.size else { return false }
        return true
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

    private func waitForRecoveryListing(_ id: UUID) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while listingProcesses[id] != nil,
              records.contains(where: { $0.id == id && $0.expectedFiles == nil }),
              clock.now < deadline, !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    private func fetchListing(for id: UUID, share: URL, executable: URL) {
        guard listingProcesses[id] == nil else { return }
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["transfer", "list", Self.sanitizedShareURL(share).absoluteString, "--json", "--no-check-update"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { return }
        listingProcesses[id] = process
        Task.detached { [weak self] in
            let listing = Self.readOutput(from: output.fileHandleForReading, process: process)
                .flatMap { try? JSONDecoder().decode(ShareListing.self, from: $0) }
            var preview: SharePreview?
            if let listing, listing.items.contains(where: \.isDirectory) {
                preview = try? await Self.previewShare(url: share, executable: executable)
            }
            await self?.receiveListing(listing, preview: preview, for: id, process: process)
        }
    }

    private func receiveListing(_ listing: ShareListing?, preview: SharePreview?, for id: UUID, process: Process) {
        guard listingProcesses[id] === process else { return }
        listingProcesses.removeValue(forKey: id)
        if let listing {
            listings[id] = listing
            if let index = records.firstIndex(where: { $0.id == id }) {
                if records[index].expectedFiles == nil {
                    records[index].expectedFiles = listing.flatFiles
                }
                if let preview {
                    if records[index].knownTitle == nil { records[index].knownTitle = preview.title }
                    if records[index].knownTotalBytes == nil, preview.totalBytes > 0 {
                        records[index].knownTotalBytes = preview.totalBytes
                    }
                }
            }
            publish()
        }
    }

    private func clearListing(_ id: UUID) {
        listings.removeValue(forKey: id)
        if let process = listingProcesses.removeValue(forKey: id), process.isRunning { process.terminate() }
    }

    private nonisolated static func readPipes(stdout: FileHandle, stderr: FileHandle, process: Process) -> (stdout: Data?, stderr: Data?, reason: Process.TerminationReason, status: Int32) {
        let limit = 1024 * 1024
        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            while let chunk = try? stdout.read(upToCount: 16 * 1024), !chunk.isEmpty {
                if outData.count <= limit { outData.append(chunk) }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            while let chunk = try? stderr.read(upToCount: 16 * 1024), !chunk.isEmpty {
                if errData.count <= limit { errData.append(chunk) }
            }
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        return (
            outData.count <= limit ? outData : nil,
            errData.count <= limit ? errData : nil,
            process.terminationReason,
            process.terminationStatus
        )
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

    private nonisolated static func extractJSONObject(from data: Data) -> Data? {
        guard let start = data.firstIndex(of: UInt8(ascii: "{")),
              let end = data.lastIndex(of: UInt8(ascii: "}")),
              start < end else { return nil }
        return Data(data[start...end])
    }

    private nonisolated static func meaningfulErrorText(from data: Data?) -> String? {
        guard let data, let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: CharacterSet.newlines)
            .map { $0.replacingOccurrences(of: #"\x1B\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter {
                !$0.isEmpty
                    && !$0.hasPrefix("下载中")
                    && !$0.contains("|")
                    && !$0.contains("反馈给官方客服")
                    && !$0.contains("如果问题持续")
            }
        guard !lines.isEmpty else { return nil }
        let relevant = lines.filter { $0.contains("错误") || $0.contains("HTTP") || $0.contains("失败") }
        let chosen = (relevant.isEmpty ? Array(lines.suffix(2)) : Array(relevant.suffix(3)))
        return chosen.joined(separator: " · ")
    }

    private nonisolated static func runSync(_ executable: URL, _ arguments: [String], timeout: TimeInterval = 12) -> (stdout: Data?, stderr: Data?, status: Int32)? {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() }
        catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return nil
        }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        let timer = DispatchWorkItem {
            if process.isRunning { process.terminate() }
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        defer {
            timer.cancel()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }
        let captured = readPipes(stdout: outPipe.fileHandleForReading, stderr: errPipe.fileHandleForReading, process: process)
        return (captured.stdout, captured.stderr, captured.status)
    }

    nonisolated static func previewShare(url: URL, executable: URL) async throws -> SharePreview {
        try await Task.detached(priority: .userInitiated) {
            let clean = sanitizedShareURL(url).absoluteString
            var files: [SharePreviewFile] = []
            var queue: [(dir: String?, depth: Int)] = [(nil, 0)]
            var topTitle: String?
            var truncated = false
            let maxFiles = 200
            let maxDepth = 4

            while let current = queue.first {
                queue.removeFirst()
                var args = ["transfer", "list", clean, "--json", "--no-check-update"]
                if let dir = current.dir { args += ["--source-dir", dir] }
                guard let res = runSync(executable, args, timeout: 15) else {
                    throw NSError(domain: "BaiduDownloads", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无法运行 bdpan 检查分享链接")])
                }
                if let stdout = res.stdout, let resp = try? JSONDecoder().decode(CLIResponse.self, from: stdout), resp.code != 0 {
                    throw NSError(domain: "BaiduDownloads", code: resp.code, userInfo: [NSLocalizedDescriptionKey: resp.readableError ?? L("百度网盘分享链接检查失败")])
                }
                guard let stdout = res.stdout, let listing = try? JSONDecoder().decode(ShareListing.self, from: stdout) else {
                    let errMsg = meaningfulErrorText(from: res.stderr) ?? meaningfulErrorText(from: res.stdout)
                    let cliMsg = errMsg.flatMap { CLIResponse(code: Int(res.status), error: $0).readableError }
                    throw NSError(domain: "BaiduDownloads", code: Int(res.status), userInfo: [NSLocalizedDescriptionKey: cliMsg ?? L("无法解析百度网盘分享内容，请核对链接与提取码")])
                }
                if current.dir == nil {
                    if listing.items.count == 1 {
                        topTitle = listing.items[0].name
                    } else if !listing.items.isEmpty {
                        topTitle = String(format: L("百度网盘分享（%d 项）"), listing.items.count)
                    }
                }
                if listing.hasMore { truncated = true }
                for item in listing.items {
                    let rel = item.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        ?? (current.dir.map { "\($0.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/\(item.name)" } ?? item.name)
                    if item.isDirectory {
                        if current.depth < maxDepth && files.count + queue.count < maxFiles {
                            let nextDir = item.path ?? ("/" + rel)
                            queue.append((nextDir, current.depth + 1))
                        } else {
                            truncated = true
                        }
                    } else {
                        files.append(SharePreviewFile(id: rel, fsID: item.fsID, name: item.name, relativePath: rel, size: max(0, item.size)))
                        if files.count >= maxFiles { truncated = true; break }
                    }
                }
                if files.count >= maxFiles { break }
            }
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            return SharePreview(title: topTitle, files: files, totalBytes: total, truncated: truncated)
        }.value
    }

    nonisolated static func checkAccountStatus(executable: URL) async -> AccountStatus {
        await Task.detached(priority: .utility) {
            let verRes = runSync(executable, ["--version"], timeout: 5)
            let versionText = verRes?.stdout
                .flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "bdpan ", with: "")
            struct QuotaData: Decodable { let free_bytes: Int64?; let free_display: String? }
            struct QuotaResp: Decodable { let code: Int; let data: QuotaData?; let error: String? }
            guard let qRes = runSync(executable, ["quota", "--json", "--no-check-update"], timeout: 10),
                  let stdout = qRes.stdout,
                  let decoded = try? JSONDecoder().decode(QuotaResp.self, from: stdout) else {
                return AccountStatus(version: versionText, authorized: false, freeBytes: nil,
                                     message: L("未检测到有效的百度账号授权，请先在终端完成 bdpan 登录授权。"))
            }
            if decoded.code == 0 {
                let free = decoded.data?.free_display ?? ""
                let msg = free.isEmpty
                    ? L("已授权 · 可用")
                    : String(format: L("已授权 · 剩余空间 %@"), free)
                return AccountStatus(version: versionText, authorized: true, freeBytes: decoded.data?.free_bytes, message: msg)
            }
            return AccountStatus(version: versionText, authorized: false, freeBytes: nil,
                                 message: decoded.error ?? L("百度账号授权已失效，请重新授权。"))
        }.value
    }

    nonisolated static func cleanAllShandianTemp(executable: URL) async -> (ok: Bool, message: String) {
        await Task.detached(priority: .utility) {
            guard let res = runSync(executable, ["rm", "Shandian", "--force", "--json", "--no-check-update"], timeout: 30),
                  let stdout = res.stdout else {
                return (false, L("清理失败，请检查 bdpan 授权与网络连接。"))
            }
            if let decoded = try? JSONDecoder().decode(CleanupResponse.self, from: stdout), decoded.succeeded {
                return (true, L("已清理百度网盘「我的应用数据 → bdpan → Shandian」临时转存目录"))
            }
            if let cli = try? JSONDecoder().decode(CLIResponse.self, from: stdout),
               let err = cli.error, err.contains("not found") || err.contains("不存在") || err.contains("errno=-9") {
                return (true, L("百度网盘临时转存目录已是空的"))
            }
            return (false, meaningfulErrorText(from: res.stdout) ?? meaningfulErrorText(from: res.stderr) ?? L("清理失败，请打开百度网盘手动检查。"))
        }.value
    }

    private func finish(_ record: Record, failure: Failure?, failureMessage: String? = nil, executable: URL) {
        processes.removeValue(forKey: record.id)
        progress.removeValue(forKey: record.id)
        let expectedBytes = records.first(where: { $0.id == record.id })?.expectedFiles?.values.reduce(0, +)
            ?? listings[record.id]?.totalBytes ?? record.knownTotalBytes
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
            records[index].failureMessage = nil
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
            let resolvedMessage = failureMessage ?? reason.message
            records[index].failureMessage = resolvedMessage
            let stagedBytes = Self.stagedBytes(staging)
            if (reason == .downloadFailed || reason == .recoveryUnavailable), records[index].transferID != nil,
               records[index].expectedFiles != nil || stagedBytes > 0 {
                // A slow or failed listing is not permission to delete partial bytes or forget the cloud transfer.
                records[index].bytes = stagedBytes
            } else {
                records[index].transferID = nil
                records[index].expectedFiles = nil
                records[index].bytes = 0
                try? FileManager.default.removeItem(at: staging)
            }
            onNotice?(resolvedMessage)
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
