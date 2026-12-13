import Foundation
import CryptoKit
import Darwin

/// GitHub 正式版检查只接受指定仓库、精确的日期标签、唯一文件名和两个匹配的官方摘要。
/// 每次安装写入独立目录。新任务只切换一个指针，不替换正在运行的进程或依赖。
enum VerifiedYtDlp {
    static let api = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
    static let release = "https://github.com/yt-dlp/yt-dlp/releases/"
    static let filename = "yt-dlp_macos.zip"
    struct Artifact: Codable, Equatable, Sendable {
        let tag: String, sha: String, size: Int64
        var valid: Bool {
            VerifiedYtDlp.validTag(tag) && size > 0 && size <= 160 * 1024 * 1024 &&
            sha.count == 64 && sha.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
        }
        var archive: URL { URL(string: release + "download/" + tag + "/" + filename)! }
        var checksums: URL { URL(string: release + "download/" + tag + "/SHA2-256SUMS")! }
        func matches(_ checksums: Data) -> Bool {
            guard let body = String(data: checksums, encoding: .utf8) else { return false }
            var matches = [String]()
            for line in body.split(whereSeparator: \.isNewline) {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count == 2 else { continue }
                let file = String(parts[1])
                if file == filename || file == "*" + filename { matches.append(String(parts[0])) }
            }
            return matches == [sha]
        }
    }

    static func validTag(_ tag: String) -> Bool {
        guard tag.utf8.count == 10, tag.range(of: #"^20[0-9]{2}\.[0-9]{2}\.[0-9]{2}$"#, options: .regularExpression) != nil else { return false }
        let values = tag.split(separator: ".").compactMap { Int($0) }
        return DateComponents(calendar: Calendar(identifier: .gregorian), year: values[0],
                              month: values[1], day: values[2]).isValidDate
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String, browser_download_url: String, state: String
            let digest: String?
            let size: Int64
        }
        let tag_name: String, html_url: String
        let draft: Bool, prerelease: Bool
        let assets: [Asset]
    }

    static func parse(_ metadata: Data) -> Artifact? {
        guard let entry = try? JSONDecoder().decode(Release.self, from: metadata),
              !entry.draft, !entry.prerelease, validTag(entry.tag_name),
              entry.html_url == release + "tag/" + entry.tag_name else { return nil }
        let assets = entry.assets.filter { $0.name == filename }
        let checks = entry.assets.filter { $0.name == "SHA2-256SUMS" }
        guard assets.count == 1, checks.count == 1, assets[0].state == "uploaded", checks[0].state == "uploaded",
              let digest = assets[0].digest, digest.hasPrefix("sha256:") else { return nil }
        let result = Artifact(tag: entry.tag_name, sha: String(digest.dropFirst(7)), size: assets[0].size)
        guard result.valid, assets[0].browser_download_url == result.archive.absoluteString,
              checks[0].browser_download_url == result.checksums.absoluteString else { return nil }
        return result
    }

    private static func permittedAsset(_ url: URL) -> Bool {
        url.scheme == "https" && url.port == nil && url.user == nil && url.password == nil &&
        ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host?.lowercased() ?? "")
    }

    final class GitHubOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard task.originalRequest?.url?.host == "github.com", let url = request.url, permittedAsset(url) else {
                completionHandler(nil); return
            }
            completionHandler(request)
        }
    }

    private static func fetch(_ url: URL, session: URLSession, limit: Int64) async -> URL? {
        guard let (file, response) = try? await session.download(from: url) else { return nil }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let final = http.url,
              final == url || (url.host == "github.com" && permittedAsset(final)),
              let size = MediaToolIntegrity.Stamp(file)?.size, size > 0, size <= limit else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return file
    }

    /// 同时覆盖可执行文件与内部解释器、库。只接受常规文件和目录，拒绝符号链接。
    static func treeDigest(_ directory: URL) -> String? {
        let fm = FileManager.default
        var failed = false
        guard MediaToolIntegrity.directory(directory),
              MediaToolIntegrity.directory(directory.appendingPathComponent("_internal")),
              fm.isExecutableFile(atPath: directory.appendingPathComponent("yt-dlp_macos").path),
              let entries = fm.enumerator(at: directory, includingPropertiesForKeys: nil,
                                          errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var rows = [String](), bytes: Int64 = 0
        for case let file as URL in entries {
            if MediaToolIntegrity.directory(file) { continue }
            let key = String(file.path.dropFirst(directory.path.count + 1))
            guard (key == "yt-dlp_macos" || key.hasPrefix("_internal/")),
                  !key.contains(where: \.isNewline), let stamp = MediaToolIntegrity.Stamp(file),
                  stamp.size <= 350 * 1024 * 1024 - bytes, rows.count < 4096,
                  let hash = MediaToolIntegrity.digest(file) else { return nil }
            bytes += stamp.size
            rows.append(hash + " " + key)
        }
        guard !failed, rows.count > 1 else { return nil }
        return SHA256.hash(data: Data(rows.sorted().joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct Pointer: Codable {
        let release: Artifact
        let folder: UUID
        let treeSHA: String
        func directory(in root: URL) -> URL { root.appendingPathComponent(folder.uuidString, isDirectory: true) }
        func tool(in root: URL) -> URL { directory(in: root).appendingPathComponent("yt-dlp_macos") }
    }

    static func verifyVersion(_ tool: URL, tag: String) -> Bool {
        MediaToolIntegrity.run(tool, ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir", "--version"], timeout: 45) == tag
    }

    static func restored(in root: URL, minimum: String) -> Pointer? {
        let index = root.appendingPathComponent("current.json")
        guard MediaToolIntegrity.directory(root), let size = MediaToolIntegrity.Stamp(index)?.size, size < 4096,
              let bytes = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode(Pointer.self, from: bytes),
              saved.release.valid, saved.release.tag >= minimum, treeDigest(saved.directory(in: root)) == saved.treeSHA,
              verifyVersion(saved.tool(in: root), tag: saved.release.tag) else { return nil }
        return saved
    }

    /// 同卷同目录发布，不借用系统的通用临时区。旧索引在最后一次 rename 成功前有效。
    static func publish(_ data: Data, to target: URL) throws {
        let staged = target.deletingLastPathComponent().appendingPathComponent(".index-" + UUID().uuidString)
        let fd = open(staged.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: staged) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(staged.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func stage(_ artifact: Artifact, sums: Data, zip: URL, in root: URL, minimum: String) -> Pointer? {
        guard artifact.valid, artifact.tag > minimum, artifact.matches(sums),
              MediaToolIntegrity.Stamp(zip)?.size == artifact.size, MediaToolIntegrity.digest(zip) == artifact.sha else { return nil }
        let id = UUID(), fm = FileManager.default
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard MediaToolIntegrity.directory(root) else { return nil }
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var committed = false
            defer { if !committed { try? fm.removeItem(at: directory) } }
            guard !Task.isCancelled, MediaToolIntegrity.run(URL(fileURLWithPath: "/usr/bin/ditto"),
                  ["-x", "-k", "--norsrc", "--noextattr", "--noacl", zip.path, directory.path], timeout: 70) != nil,
                  let before = treeDigest(directory) else { return nil }
            let pointer = Pointer(release: artifact, folder: id, treeSHA: before)
            guard verifyVersion(pointer.tool(in: root), tag: artifact.tag), treeDigest(directory) == before,
                  !Task.isCancelled else { return nil }
            try publish(JSONEncoder().encode(pointer), to: root.appendingPathComponent("current.json"))
            committed = true
            return pointer
        } catch { return nil }
    }

    final class Selected: @unchecked Sendable {
        private let lock = NSLock()
        private var tool: String?
        var path: String? { lock.withLock { tool } }
        func select(_ url: URL) { lock.withLock { tool = url.path } }
    }
    static let selected = Selected()

    actor Checker {
        static let shared = Checker()
        private var checking = false
        func check(in root: URL, fallback: String, session: URLSession) async {
            guard !checking, validTag(fallback) else { return }
            checking = true
            defer { checking = false }
            let fm = FileManager.default
            var minimum = fallback
            if let current = restored(in: root, minimum: minimum) {
                minimum = current.release.tag
                selected.select(current.tool(in: root))
            }
            let checked = root.appendingPathComponent("checked-" + minimum)
            if let last = try? checked.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                let age = Date().timeIntervalSince(last)
                if age >= 0 && age < 7 * 86400 { return }
            }
            guard let metadata = await fetch(api, session: session, limit: 2_000_000) else { return }
            defer { try? fm.removeItem(at: metadata) }
            guard let data = try? Data(contentsOf: metadata), let item = parse(data), item.tag >= minimum else { return }
            if item.tag > minimum {
                guard let sums = await fetch(item.checksums, session: session, limit: 1_000_000) else { return }
                defer { try? fm.removeItem(at: sums) }
                guard let checks = try? Data(contentsOf: sums), item.matches(checks),
                      let archive = await fetch(item.archive, session: session, limit: item.size) else { return }
                defer { try? fm.removeItem(at: archive) }
                guard let new = stage(item, sums: checks, zip: archive, in: root, minimum: minimum) else { return }
                selected.select(new.tool(in: root))
            }
            try? fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if MediaToolIntegrity.directory(root) {
                try? publish(Data(), to: root.appendingPathComponent("checked-" + item.tag))
            }
        }
    }
}
