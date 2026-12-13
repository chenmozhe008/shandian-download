import Foundation
import CryptoKit
import Darwin

/// 给视频工具的下载、校验、试运行和切换使用。禁止跟随未审核的第三方跳转。
enum MediaToolIntegrity {
    final class FixedSource: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func digest(_ file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        } catch { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    struct Stamp: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, changed: Int, nanoseconds: Int
        init?(_ url: URL) {
            var s = stat()
            guard lstat(url.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { return nil }
            device = s.st_dev; inode = s.st_ino; size = s.st_size
            changed = s.st_ctimespec.tv_sec; nanoseconds = s.st_ctimespec.tv_nsec
        }
    }

    static func directory(_ url: URL) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0 && (s.st_mode & S_IFMT) == S_IFDIR
    }

    /// 版本检查只取首行，避免工具挂起阻塞应用。解压时直接写独立临时文件。
    static func run(_ executable: URL, _ arguments: [String], output: FileHandle? = nil, timeout: Int = 12) -> String? {
        let p = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        p.executableURL = executable; p.arguments = arguments
        p.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": NSTemporaryDirectory(),
                         "TMPDIR": NSTemporaryDirectory(), "PYTHONNOUSERSITE": "1"]
        p.standardInput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        if let output { p.standardOutput = output } else { p.standardOutput = pipe }
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return nil }
        guard done.wait(timeout: .now() + .seconds(timeout)) == .success else {
            if p.isRunning { p.terminate() }
            return nil
        }
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { return nil }
        if output != nil { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data.prefix(1024), as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    /// 先验暂存，再一次切换整个目录。只处理本版本专属的目录，拒绝符号链接。
    static func activate(_ stage: URL, at target: URL, validate: (URL) -> Bool) -> Bool {
        guard directory(stage), stage.deletingLastPathComponent().standardizedFileURL ==
                target.deletingLastPathComponent().standardizedFileURL, validate(stage) else { return false }
        if directory(target) {
            guard renamex_np(stage.path, target.path, UInt32(RENAME_SWAP)) == 0 else { return false }
            if validate(target) { return true }
            _ = renamex_np(stage.path, target.path, UInt32(RENAME_SWAP))
            return false
        }
        guard renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 else { return false }
        if validate(target) { return true }
        _ = renamex_np(target.path, stage.path, UInt32(RENAME_EXCL))
        return false
    }
}

/// 不从旧版 bin/ffmpeg、bin/ffprobe 或 PATH 猜测工具。音画合并与探测必须来自同一目录。
enum VerifiedFFmpeg {
    struct Asset: Sendable {
        let name: String, archiveBytes: Int64, archiveSHA: String, bytes: Int64, sha: String
    }
    static let team = "KU3N25YGLU"
    static let version = "9.1"
    #if arch(arm64)
    static let base = URL(string: "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1")!
    static let assets = [
        Asset(name: "ffmpeg", archiveBytes: 28623086,
              archiveSHA: "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1",
              bytes: 66848272, sha: "bc18dd239c4e699e080f0d92d3707004a160da54e12f8d4946e4145080143d40"),
        Asset(name: "ffprobe", archiveBytes: 28541295,
              archiveSHA: "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd",
              bytes: 66656944, sha: "9f0f5582b5d59c26279309b71fa8d7e2cec23910a2dfb0212e6724f2e18a521d"),
    ]
    #else
    static let base = URL(string: "https://ffmpeg.martin-riedl.de/download/macos/amd64/1795212433_9.1")!
    static let assets = [
        Asset(name: "ffmpeg", archiveBytes: 34064287,
              archiveSHA: "35b3d82cccc2c1d644d49d15f5e57eb913a08ef68f798042c90eecec62c51f1e",
              bytes: 95329264, sha: "1d6e304464619a50c36dfc9a6a2f08bc124cef7f7901fa66158b9d5df1da9be2"),
        Asset(name: "ffprobe", archiveBytes: 33959464,
              archiveSHA: "41ca7b7cba7992e33f1da3f1bf54db8ec103a4d387b1bfac3162062e8b1074ad",
              bytes: 95121072, sha: "08628babfba2b69c83f5071586d75207feb698594304e4bee0c5c134a258f1d1"),
    ]
    #endif
    static var folder: String { "media-\(version)-\(assets[0].archiveSHA.prefix(12))" }

    struct Pair: Equatable {
        let directory: URL
        let stamps: [MediaToolIntegrity.Stamp]
        init?(_ dir: URL) {
            let files = assets.map { dir.appendingPathComponent($0.name) }
            let info = files.compactMap { MediaToolIntegrity.Stamp($0) }
            guard MediaToolIntegrity.directory(dir), info.count == 2,
                  files.allSatisfy({ FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }
            directory = dir; stamps = info
        }
        var ffmpeg: String { directory.appendingPathComponent("ffmpeg").path }
        var ffprobe: String { directory.appendingPathComponent("ffprobe").path }
    }

    /// 常用路径只检查文件身份。首次签名、哈希和版本校验不阻塞界面。
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Pair?
        private var retryAfter = Date.distantPast
        func current(in bin: URL, refresh: Bool = false) -> Pair? {
            let old = lock.withLock { (value, retryAfter) }
            if !refresh, let cached = old.0, Pair(cached.directory) == cached { return cached }
            if Thread.isMainThread || (!refresh && old.0 == nil && old.1 > Date()) { return nil }
            let found = discover(in: bin)
            lock.withLock { value = found; retryAfter = Date().addingTimeInterval(5) }
            return found
        }
    }
    static let cache = Cache()

    static func source(_ asset: Asset) -> URL { base.appendingPathComponent(asset.name + ".zip") }
    static func matches(_ file: URL, _ bytes: Int64, _ sha: String) -> Bool {
        MediaToolIntegrity.Stamp(file)?.size == bytes && MediaToolIntegrity.digest(file) == sha
    }

    private static func signed(_ file: URL, as name: String) -> Bool {
        let requirement = "=anchor apple generic and identifier \"\(name)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        return MediaToolIntegrity.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                                      ["--verify", "--strict", "-R", requirement, file.path]) != nil
    }

    static func versionLine(_ line: String, name: String) -> String? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[0] == name, parts[1] == "version" else { return nil }
        let tag = String(parts[2].prefix { $0 != "-" })
        guard tag.range(of: #"^[0-9]{1,3}\.[0-9]{1,3}(\.[0-9]{1,3})?$"#, options: .regularExpression) != nil,
              tag.compare(version, options: .numeric) != .orderedAscending else { return nil }
        return tag
    }

    private static func usable(_ dir: URL, pinned: Bool) -> Bool {
        var versions = [String]()
        for asset in assets {
            guard let line = MediaToolIntegrity.run(dir.appendingPathComponent(asset.name), ["-version"]),
                  let tag = versionLine(line, name: asset.name) else { return false }
            versions.append(tag)
        }
        return versions[0] == versions[1] && (!pinned || versions[0] == version)
    }

    static func validManaged(_ dir: URL) -> Bool {
        guard let before = Pair(dir) else { return false }
        for asset in assets {
            let file = dir.appendingPathComponent(asset.name)
            guard matches(file, asset.bytes, asset.sha), signed(file, as: asset.name) else { return false }
        }
        return usable(dir, pinned: true) && Pair(dir) == before
    }

    static func discover(in bin: URL, prefixes: [String] = ["/opt/homebrew", "/usr/local"]) -> Pair? {
        for prefix in prefixes {
            let files = assets.map {
                URL(fileURLWithPath: prefix + "/bin/" + $0.name).resolvingSymlinksInPath()
            }
            let dir = files[0].deletingLastPathComponent()
            guard let before = Pair(dir), files[0].path == before.ffmpeg, files[1].path == before.ffprobe else { continue }
            let keg = dir.deletingLastPathComponent()
            let brewed = dir.lastPathComponent == "bin" && keg.deletingLastPathComponent().path == prefix + "/Cellar/ffmpeg"
                && MediaToolIntegrity.Stamp(keg.appendingPathComponent("INSTALL_RECEIPT.json")) != nil
            guard brewed || zip(files, assets).allSatisfy({ signed($0.0, as: $0.1.name) }) else { continue }
            if usable(dir, pinned: false), Pair(dir) == before { return before }
        }
        let dir = bin.appendingPathComponent(folder, isDirectory: true)
        return validManaged(dir) ? Pair(dir) : nil
    }

    /// 归档及单文件分别在使用前核验。只把指定成员写入固定目的文件，不按 ZIP 内部路径落盘。
    static func extract(_ zip: URL, asset: Asset, into stage: URL) -> Bool {
        guard matches(zip, asset.archiveBytes, asset.archiveSHA) else { return false }
        let file = stage.appendingPathComponent(asset.name)
        let fd = open(file.path, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let ok = MediaToolIntegrity.run(URL(fileURLWithPath: "/usr/bin/unzip"),
                                         ["-p", zip.path, asset.name], output: handle, timeout: 45)
        try? handle.close()
        return ok != nil && matches(file, asset.bytes, asset.sha) && signed(file, as: asset.name)
            && chmod(file.path, 0o700) == 0
    }

    static func install(into bin: URL, session: URLSession) async -> Bool {
        let fm = FileManager.default
        let stage = bin.appendingPathComponent(".media-stage-" + UUID().uuidString, isDirectory: true)
        let target = bin.appendingPathComponent(folder, isDirectory: true)
        do {
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            guard MediaToolIntegrity.directory(bin) else { return false }
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: stage) }
            for asset in assets {
                try Task.checkCancellation()
                let url = source(asset)
                let (file, response) = try await session.download(from: url)
                defer { try? fm.removeItem(at: file) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
                      extract(file, asset: asset, into: stage) else { return false }
            }
            try Task.checkCancellation()
            return MediaToolIntegrity.activate(stage, at: target, validate: validManaged)
        } catch { return false }
    }
}
