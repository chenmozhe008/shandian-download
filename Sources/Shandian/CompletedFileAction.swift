import Foundation

/// 已完成任务双击（或回车）后的默认动作分层：
/// - 媒体/文档：直接用系统默认应用打开
/// - 安装包/镜像：交给系统打开/挂载，并配合「正在打开…」即时反馈与前台激活
/// - 文件夹：直接打开该目录
/// - 压缩包与脚本/可执行文件：统一在访达中显示，避免误解压或误执行
enum CompletedOpenMode: Equatable {
    case openDefault
    case openInstaller
    case openFolder
    case revealInFinder
}

enum CompletedFileAction {
    static let installerExtensions: Set<String> = [
        "dmg", "pkg", "mpkg", "iso"
    ]

    static let archiveExtensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz2",
        "xz", "txz", "zst", "lz", "lz4", "cab", "xip"
    ]

    static let scriptOrExecutableExtensions: Set<String> = [
        "sh", "bash", "zsh", "command", "py", "rb", "pl", "php",
        "js", "mjs", "cjs", "jar", "scpt", "applescript", "workflow",
        "mobileconfig", "terminal", "action", "exe", "bat", "cmd", "msi", "ps1"
    ]

    static let bundleExtensions: Set<String> = [
        "app", "pkg", "mpkg", "bundle", "framework", "plugin", "kext", "prefpane"
    ]

    static func mode(for url: URL?, isDirectory: Bool? = nil) -> CompletedOpenMode {
        guard let url else { return .revealInFinder }
        let ext = url.pathExtension.lowercased()

        if installerExtensions.contains(ext) {
            return .openInstaller
        }
        if archiveExtensions.contains(ext) || scriptOrExecutableExtensions.contains(ext) {
            return .revealInFinder
        }

        let dir: Bool
        if let isDirectory {
            dir = isDirectory
        } else {
            var flag: ObjCBool = false
            dir = FileManager.default.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
        }

        if dir && !bundleExtensions.contains(ext) {
            return .openFolder
        }
        return .openDefault
    }

    static func mode(for item: Item) -> CompletedOpenMode {
        mode(for: item.file ?? item.location)
    }

    static func rowTooltip(for item: Item) -> String {
        if item.fileGone {
            return L("文件已不在原位置，可右键从列表移除")
        }
        switch mode(for: item) {
        case .openInstaller:
            return L("双击打开安装（支持 ⌘ / Shift 多选）")
        case .revealInFinder:
            return L("双击在访达中显示（支持 ⌘ / Shift 多选）")
        case .openFolder:
            return L("双击打开文件夹（支持 ⌘ / Shift 多选）")
        case .openDefault:
            return L("双击打开（支持 ⌘ / Shift 多选）")
        }
    }

    static func menuTitle(for item: Item) -> String? {
        switch mode(for: item) {
        case .openInstaller: return L("打开安装")
        case .openFolder: return L("打开文件夹")
        case .openDefault: return L("打开")
        case .revealInFinder: return nil
        }
    }
}
