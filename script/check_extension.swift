import Foundation

/// 仅在临时目录中运行，不启动 App 或浏览器。脚本编译时使用真实扩展资源与生产发布器。
@main struct CheckExtension {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("flash-check-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("资源/完整扩展")
        let installed = root.appendingPathComponent("应用支持/BrowserExtension")
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "browser-extension"), to: source)
        let publisher = ExtensionPublisher()
        func publish(_ check: ((ExtensionPublisher.Checkpoint, URL) throws -> Void)? = nil) throws -> ExtensionPublisher.Outcome {
            try publisher.publish(from: source, to: installed, probe: check)
        }
        func expect(_ label: String, _ allowed: @autoclosure () throws -> Bool) throws {
            guard try allowed() else { fatalError(label) }
            let paths = (try? fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)) ?? []
            precondition(!paths.contains { $0.hasPrefix(".extension-stage-") }, "暂存未回收")
            print("PASS", label)
        }
        func bytes(_ dir: URL, _ filename: String) throws -> Data {
            try Data(contentsOf: dir.appendingPathComponent(filename))
        }
        let first = try? publish { point, _ in
            if point == .switched { throw CocoaError(.fileWriteOutOfSpace) }
        }
        try expect("首装中断不留半包", first == nil && !fm.fileExists(atPath: installed.path))
        try expect("干净首装", try publish() == .installed && !publisher.publishedVersion.isEmpty)
        try fm.createDirectory(at: installed.appendingPathComponent("_metadata"), withIntermediateDirectories: true)
        try expect("同版全量一致且浏览器自有元数据不触发重装", try publish() == .unchanged)
        let foreign = installed.appendingPathComponent("个人资料.txt")
        try Data("private".utf8).write(to: foreign)
        try expect("不删除用户放入的额外资料", try (try? publish()) == nil && Data(contentsOf: foreign) == Data("private".utf8))
        try fm.removeItem(at: foreign)
        try fm.removeItem(at: installed.appendingPathComponent("popup.js"))
        try expect("可修复历史缺件目录", try publish() == .replaced)
        let alias = installed.deletingLastPathComponent().appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: installed)
        try expect("目的目录软链接拒收", (try? publisher.publish(from: source, to: alias)) == nil)
        try fm.removeItem(at: alias)
        let name = "_locales/zh_CN/messages.json"
        let changed = try bytes(source,name) + Data("  ".utf8)
        try changed.write(to: source.appendingPathComponent(name))
        try expect("只改嵌套语言文件也能替换", try publish() == .replaced && bytes(installed,name) == changed)
        let old = try bytes(installed,"popup.js")
        let updated = old + Data("\n// changed".utf8)
        try updated.write(to: source.appendingPathComponent("popup.js"))
        let late = try? publish { point, _ in
            if point == .staged { try Data("other document".utf8).write(to: foreign) }
        }
        try expect("暂存时新增个人资料不删除", try late == nil && bytes(installed,"popup.js") == old && fm.fileExists(atPath: foreign.path))
        try fm.removeItem(at: foreign)
        let incomplete = try? publish { point, dir in
            if point == .staged { try Data("// corrupt".utf8).write(to: dir.appendingPathComponent("popup.js")) }
        }
        try expect("暂存损坏不污染旧版、不冒报可刷新版本", try incomplete == nil && bytes(installed,"popup.js") == old && publisher.publishedVersion.isEmpty)
        let failed = try? publish { point, dir in
            if point == .switched { try Data().write(to: dir.appendingPathComponent("background.js")) }
        }
        try expect("交换后复验不通过回旧", try failed == nil && bytes(installed,"popup.js") == old && !bytes(installed,"background.js").isEmpty)
        try expect("回退后重试", try publish() == .replaced && bytes(installed,"popup.js") == updated)
        let manifest = try bytes(source,"manifest.json")
        try Data("{}".utf8).write(to: source.appendingPathComponent("manifest.json"))
        try expect("坏清单拒收", (try? publish()) == nil)
        try manifest.write(to: source.appendingPathComponent("manifest.json"))
        let linked = source.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: linked, withDestinationURL: installed)
        try expect("源文件软链接拒收", (try? publish()) == nil)
        try fm.removeItem(at: linked)
        try fm.removeItem(at: source.appendingPathComponent("zip-pack.js"))
        try expect("缺间接引用脚本拒收", (try? publish()) == nil)
    }
}
