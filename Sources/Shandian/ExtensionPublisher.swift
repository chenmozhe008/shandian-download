import Foundation
import CryptoKit
import Darwin

/// 浏览器只认固定目录。先完整暂存，再在同一父目录下原子交换，绝不逐文件覆盖正在使用的目录。
final class ExtensionPublisher: @unchecked Sendable {
    enum Failure: Error { case invalid, raced, cannotSwap, cannotRestore }
    enum Outcome: Equatable { case unchanged, installed, replaced }
    enum Checkpoint { case staged, switched }

    private let lock = NSLock()
    private var published = ""
    var publishedVersion: String { lock.withLock { published } }

    private struct Tree: Equatable {
        let version: String
        let hashes: [String: SHA256.Digest]
    }

    /// 只接受正常文件；任何缺项、空文件、链接、越界引用或不合法的扩展描述都中止此次更新。
    private static func inventory(_ root: URL, installed: Bool = false) throws -> Tree {
        let fm = FileManager.default
        var hashes: [String: SHA256.Digest] = [:]
        var bytes: UInt64 = 0
        func visit(_ file: URL, _ key: String, _ depth: Int) throws {
            let info = try fm.attributesOfItem(atPath: file.path)
            guard depth < 10, hashes.count < 1024 else { throw Failure.invalid }
            switch info[.type] as? FileAttributeType {
            case .typeDirectory:
                for child in try fm.contentsOfDirectory(at: file, includingPropertiesForKeys: nil) {
                    let name = child.lastPathComponent
                    // Chrome 会自行写 _metadata；它不是扩展源文件，不应每次启动都触发替换。
                    if name == ".DS_Store" || (depth == 0 && installed && name == "_metadata") { continue }
                    try visit(child, key.isEmpty ? name : key + "/" + name, depth + 1)
                }
            case .typeRegular:
                guard !key.isEmpty, let size = (info[.size] as? NSNumber)?.uint64Value,
                      size > 0, size <= 16 << 20 else { throw Failure.invalid }
                bytes += size
                guard bytes <= 64 << 20 else { throw Failure.invalid }
                hashes[key] = SHA256.hash(data: try Data(contentsOf: file))
            default: throw Failure.invalid
            }
        }
        try visit(root, "", 0)
        struct Manifest: Decodable {
            struct Background: Decodable { var service_worker: String }
            struct Action: Decodable { var default_popup: String; var default_icon: [String: String] }
            struct Script: Decodable { var js: [String]; var css: [String]? }
            var manifest_version: Int
            var version, default_locale, key: String
            var background: Background
            var action: Action
            var icons: [String: String]
            var content_scripts: [Script]
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: root.appendingPathComponent("manifest.json")))
        let parts = manifest.version.split(separator: ".", omittingEmptySubsequences: false)
        guard manifest.manifest_version == 3, !manifest.key.isEmpty,
              !manifest.content_scripts.isEmpty, !manifest.icons.isEmpty, !manifest.action.default_icon.isEmpty,
              (1...4).contains(parts.count), parts.allSatisfy({ UInt16($0).map { String($0) } == String($0) }),
              parts.contains(where: { $0 != "0" }) else { throw Failure.invalid }
        // 除清单引用还需核对通过 popup 和后台脚本间接载入的文件。
        var required = ["manifest.json", manifest.background.service_worker, manifest.action.default_popup,
                        "_locales/\(manifest.default_locale)/messages.json", "_locales/zh_CN/messages.json",
                        "popup.js", "i18n.js", "zip-pack.js", "batch-ui.js", "facebook-media.js", "media-groups.js",
                        "network-capture.js", "qingque-media.js", "ali.js", "quark.js", "wechat-channel.js", "welcome.html"]
        required += Array(manifest.icons.values) + Array(manifest.action.default_icon.values)
        required += manifest.content_scripts.flatMap { $0.js + ($0.css ?? []) }
        guard required.allSatisfy({ hashes[$0] != nil }) else { throw Failure.invalid }
        return Tree(version: manifest.version, hashes: hashes)
    }

    /// 目录由闪电维护；如发现外来文件或链接，不把它们当作旧扩展一起删除。
    private static func ensureManaged(_ directory: URL, expected: Tree, prefix: String = "") throws {
        let fm = FileManager.default
        for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let key = prefix + file.lastPathComponent
            let type = try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            if type == .typeRegular && (expected.hashes[key] != nil || file.lastPathComponent == ".DS_Store") { continue }
            if type == .typeDirectory && key == "_metadata" { continue }
            guard type == .typeDirectory, expected.hashes.keys.contains(where: { $0.hasPrefix(key + "/") })
            else { throw Failure.invalid }
            try ensureManaged(file, expected: expected, prefix: key + "/")
        }
    }

    @discardableResult
    func publish(from source: URL, to destination: URL,
                 probe: ((Checkpoint, URL) throws -> Void)? = nil) throws -> Outcome {
        try lock.withLock {
            let fm = FileManager.default
            published = "" // 失败时不把包内版本冒充已就绪、催用户刷新。
            let expected = try Self.inventory(source)
            let parent = destination.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            guard source.standardizedFileURL != destination.standardizedFileURL else { throw Failure.invalid }
            let exists = fm.fileExists(atPath: destination.path)
            if exists {
                guard try fm.attributesOfItem(atPath: destination.path)[.type] as? FileAttributeType == .typeDirectory
                    else { throw Failure.invalid }
                try Self.ensureManaged(destination, expected: expected)
                if (try? Self.inventory(destination, installed: true)) == expected {
                    published = expected.version
                    return .unchanged
                }
            }
            let staged = parent.appendingPathComponent(".extension-stage-" + UUID().uuidString, isDirectory: true)
            var disposable = true
            defer { if disposable { try? fm.removeItem(at: staged) } }
            try fm.copyItem(at: source, to: staged)
            try probe?(.staged, staged)
            guard try Self.inventory(staged) == expected else { throw Failure.invalid }
            guard renamex_np(staged.path, destination.path, UInt32(exists ? RENAME_SWAP : RENAME_EXCL)) == 0
            else { throw Failure.cannotSwap }
            // 成功交换后，旧目录仍完整留在 staged，直至二次验完。
            do {
                // 复制期间如有人把资料放入原目录，先复验即将移除的旧目录，不删除其他程序新放的文件。
                if exists {
                    guard try fm.attributesOfItem(atPath: staged.path)[.type] as? FileAttributeType == .typeDirectory
                        else { throw Failure.raced }
                    try Self.ensureManaged(staged, expected: expected)
                }
                try probe?(.switched, destination)
                guard try Self.inventory(destination, installed: true) == expected else { throw Failure.raced }
            } catch {
                let status = exists
                    ? renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP))
                    : renamex_np(destination.path, staged.path, UInt32(RENAME_EXCL))
                guard status == 0 else {
                    disposable = false // 极端情况下保留旧目录供恢复，绝不把它当临时文件清除。
                    throw Failure.cannotRestore
                }
                throw error
            }
            published = expected.version
            return exists ? .replaced : .installed
        }
    }
}
