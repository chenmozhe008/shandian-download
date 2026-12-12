import AppKit
import SwiftUI

/// 自带浏览器扩展（仓库 `browser-extension/`）。打包进 App，启动时拷到 Application Support：
/// 浏览器记的是「已解压扩展」所在路径，放在 App 包里每次重新打包都会变。
/// Chrome / Edge 不允许第三方程序静默安装扩展，只能用户在扩展页打开开发者模式、把文件夹拖进去，一次就好。
enum BrowserExtension {
    static let folder = EngineConfig.supportDir.appendingPathComponent("BrowserExtension")

    /// App 带的扩展版本；扩展和应用的版本号分别管理。
    static var bundledVersion: String {
        guard let u = Bundle.main.resourceURL?.appendingPathComponent("BrowserExtension/manifest.json"),
              let d = try? Data(contentsOf: u), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return "" }
        return o["version"] as? String ?? ""
    }

    static func reloadNotice(for browser: String) -> (text: String, action: String, help: String) {
        let help = browser == "Chrome"
            ? L("在 Chrome 扩展页，点击闪电卡片右下角的刷新图标。")
            : L("在 Edge 扩展页，点击闪电卡片上的「重新加载」。")
        return (L("扩展已更新，刷新后生效。"), L("去默认浏览器刷新"), help)
    }

    static func install() {
        guard let src = Bundle.main.resourceURL?.appendingPathComponent("BrowserExtension") else { return }
        let fm = FileManager.default
        let old = try? Data(contentsOf: folder.appendingPathComponent("manifest.json"))
        let new = try? Data(contentsOf: src.appendingPathComponent("manifest.json"))
        let oldJS = try? Data(contentsOf: folder.appendingPathComponent("background.js"))
        let newJS = try? Data(contentsOf: src.appendingPathComponent("background.js"))
        guard new != nil, old != new || oldJS != newJS else { return }
        // 逐个文件覆盖，不删整个目录：浏览器正开着这个扩展
        for f in (try? fm.subpathsOfDirectory(atPath: src.path)) ?? [] {
            let s = src.appendingPathComponent(f), d = folder.appendingPathComponent(f)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: s.path, isDirectory: &isDir)
            if isDir.boolValue { try? fm.createDirectory(at: d, withIntermediateDirectories: true); continue }
            try? fm.createDirectory(at: d.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: d)
            try? fm.copyItem(at: s, to: d)
        }
    }

    /// 扩展连上 App 的记录（`Chrome.full` 这样的键 → 时间），窗口据此显示状态。不读浏览器配置文件：新版系统上会弹隐私权限框
    static let statusChanged = Notification.Name("BrowserExtensionStatusChanged")
    static let versionKey = "extensionLastVersion"
    static let dismissedReloadKey = "extensionReloadDismissedVersionsByBrowser"

    @MainActor static func markConnected(_ browser: String, store: Bool, version: String? = nil) {
        var seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Date] ?? [:]
        seen["\(browser).\(store ? "store" : "full")"] = Date()
        UserDefaults.standard.set(seen, forKey: seenKey)
        if !store, let version, !version.isEmpty {
            var versions = UserDefaults.standard.dictionary(forKey: versionKey) as? [String: String] ?? [:]
            versions[browser] = version
            UserDefaults.standard.set(versions, forKey: versionKey)
        }
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }
    static let seenKey = "extensionLastSeen"

    /// 是否已配置并连通过浏览器扩展（用于首页自动收起安装引导）
    static var hasConnectedExtension: Bool {
        let seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Date] ?? [:]
        return !seen.isEmpty
    }

    static func installedVersion(for browser: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: versionKey) as? [String: String])?[browser]
    }

    /// 只提醒需要重载的系统默认浏览器，不因别的浏览器也装了扩展而打开它。
    static func reloadBrowser(defaultBundleID: String?, bundledVersion: String,
                              seenFull: Set<String>, versions: [String: String],
                              dismissed: [String: String]) -> String? {
        guard let browser = browserName(bundleID: defaultBundleID),
              !bundledVersion.isEmpty, seenFull.contains(browser), dismissed[browser] != bundledVersion else { return nil }
        guard let reported = versions[browser], !reported.isEmpty else { return browser }
        return reported.compare(bundledVersion, options: .numeric) == .orderedAscending ? browser : nil
    }

    static func browserName(bundleID: String?) -> String? {
        switch bundleID {
        case "com.google.Chrome": return "Chrome"
        case "com.microsoft.edgemac": return "Edge"
        default: return nil
        }
    }

    private static var defaultBrowserBundleID: String? {
        // 只查询 URL 的系统处理程序；不访问网络。
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
    }

    static func shouldSuggestSecondaryReload(browser: String, defaultBundleID: String?, installed: String?,
                                              bundled: String, prompted: String?, dismissed: String?) -> Bool {
        guard ["Chrome", "Edge"].contains(browser), browser != browserName(bundleID: defaultBundleID),
              let installed, !installed.isEmpty, !bundled.isEmpty, prompted != bundled, dismissed != bundled
        else { return false }
        return installed.compare(bundled, options: .numeric) == .orderedAscending
    }

    @MainActor static func secondaryReloadVersion(for browser: String) -> String? {
        let prefs = UserDefaults.standard
        let target = bundledVersion
        let shown = prefs.dictionary(forKey: secondaryNoticeKey) as? [String: String] ?? [:]
        let dismissed = prefs.dictionary(forKey: dismissedReloadKey) as? [String: String] ?? [:]
        return shouldSuggestSecondaryReload(browser: browser, defaultBundleID: defaultBrowserBundleID,
                                           installed: installedVersion(for: browser), bundled: target,
                                           prompted: shown[browser], dismissed: dismissed[browser]) ? target : nil
    }

    private static let secondaryNoticeKey = "secondaryExtensionReloadNoticedVersions"
    @MainActor static func markSecondaryReloadNotice(for browser: String, version: String) {
        let prefs = UserDefaults.standard
        var shown = prefs.dictionary(forKey: secondaryNoticeKey) as? [String: String] ?? [:]
        shown[browser] = version
        prefs.set(shown, forKey: secondaryNoticeKey)
    }

    static var needsReloadBrowser: String? {
        let browserID = defaultBrowserBundleID
        let prefs = UserDefaults.standard
        let seen = prefs.dictionary(forKey: seenKey) as? [String: Date] ?? [:]
        let seenFull = Set(seen.keys.filter { $0.hasSuffix(".full") }.map { String($0.dropLast(5)) })
        return reloadBrowser(defaultBundleID: browserID, bundledVersion: bundledVersion, seenFull: seenFull,
                             versions: prefs.dictionary(forKey: versionKey) as? [String: String] ?? [:],
                             dismissed: prefs.dictionary(forKey: dismissedReloadKey) as? [String: String] ?? [:])
    }

    static func dismissReloadPrompt(for browser: String) {
        let current = bundledVersion
        if !current.isEmpty {
            let prefs = UserDefaults.standard
            var dismissed = prefs.dictionary(forKey: dismissedReloadKey) as? [String: String] ?? [:]
            dismissed[browser] = current
            prefs.set(dismissed, forKey: dismissedReloadKey)
        }
        NotificationCenter.default.post(name: statusChanged, object: nil)
    }

    static func openExtensionsPage(for browser: String) {
        let map: [String: (app: String, url: String)] = [
            "Chrome": ("Google Chrome", "chrome://extensions"),
            "Edge": ("Microsoft Edge", "edge://extensions"),
        ]
        guard let target = map[browser] else { return }
        let src = "tell application \"\(target.app)\" to open location \"\(target.url)\"\ntell application \"\(target.app)\" to activate"
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
    }
}

/// 「浏览器扩展」设置页：一张对照表讲清两个版本能干什么，安装按钮放在对应列下面，不用切换就能选
struct BrowserSetupView: View {
    private enum Cell { case yes, no, note(String), text(String) }
    private static let abilities: [(String, Cell, Cell)] = [
        (L("右键下载压缩包、安装包、文档"), .yes, .yes),
        (L("网页上点下载，自动交给软件"), .yes, .note(L("0.2.0 起"))),
        (L("右键下载磁力、电驴链接"), .yes, .no),
        (L("点种子文件，直接交给软件"), .yes, .note(L("0.2.0 起"))),
        (L("视频上出现「下载」按钮"), .yes, .no),
        (L("抖音、小红书、视频号等视频"), .yes, .no),
        (L("网页音视频侦测与批量下载"), .yes, .no),
        (L("需要登录才能下的文件"), .yes, .note(L("可能失败"))),
    ]
    private static let setup: [(String, Cell, Cell)] = [
        (L("需要的权限"), .text(L("较多，要读取网页和登录状态")), .text(L("很少，看不到网页内容"))),
        (L("以后更新"), .text(L("Chrome 点卡片右下角刷新图标 ↻；Edge 点「重新加载」")), .text(L("自动更新"))),
        (L("怎么装"), .text(L("点下方「手动安装」或「手动更新」→ 打开开关（Chrome 右上角「开发者模式」/ Edge 左下角「开发人员模式」）→ 拖入文件夹")),
                  .text(L("点下面的按钮到商店页，再点页面上的添加"))),
    ]
    private static let labelWidth: CGFloat = 200, columnWidth: CGFloat = 196, gap: CGFloat = 12, tablePadding: CGFloat = 16
    let token: String
    @State private var seen: [String: Date] = [:]
    @State private var copied = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("浏览器扩展").font(.system(size: 20, weight: .bold))
                Text("下电影、视频、网盘文件，选完整版；只偶尔下安装包、文档，选商店版。")
                    .font(.system(size: 13.5)).fixedSize(horizontal: false, vertical: true)
                Text("两个都不装也能用：复制链接后在软件里按 ⌘V。")
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
            }

            let chromeStatus = status("Chrome", store: false)
            let edgeStatus = status("Edge", store: false)
            let anyOutdated = chromeStatus.outdated || edgeStatus.outdated
            let anyInstalled = chromeStatus.installed || edgeStatus.installed
            // Codex 风格分步安装与固定引导（明确标注两个浏览器开发者开关的不同位置，并根据安装/更新状态动态切换文案）
            VStack(alignment: .leading, spacing: 10) {
                if anyOutdated {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.tint)
                        Text("已检测到扩展有新版本：点下方「手动更新」打开扩展页，Chrome 点卡片右下角 ↻，Edge 点「重新加载」即可。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if anyInstalled {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                        Text("完整版扩展已安装：如需重新加载或查看扩展，点下方「打开扩展页」即可。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .systemGreen).opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                stepRow("1",
                        title: anyOutdated ? L("点下方「手动更新」（首次安装点「手动安装」）") : L("点下方「手动安装」"),
                        subtitle: anyOutdated
                            ? L("会自动打开浏览器扩展页；Chrome 点卡片右下角 ↻，Edge 点「重新加载」完成更新")
                            : L("会自动打开浏览器扩展页，并在访达选中 BrowserExtension 文件夹"))
                Divider().padding(.leading, 30)
                HStack(alignment: .top, spacing: 10) {
                    stepNumber("2")
                    VStack(alignment: .leading, spacing: 6) {
                        Text("打开开发者开关（两个浏览器名称和位置不同）").font(.system(size: 12.5, weight: .semibold))
                        HStack(spacing: 8) {
                            browserDevBadge(browser: "Chrome", location: L("右上角"), label: L("「开发者模式」"))
                            browserDevBadge(browser: "Edge", location: L("左下角"), label: L("「开发人员模式」"))
                        }
                    }
                }
                Divider().padding(.leading, 30)
                    HStack(alignment: .top, spacing: 10) {
                        stepNumber("3")
                        VStack(alignment: .leading, spacing: 4) {
                            Text("拖入文件夹并固定图标").font(.system(size: 12.5, weight: .semibold))
                            HStack(spacing: 4) {
                                Text("把访达选中的文件夹拖进扩展页；装好后点地址栏右侧")
                                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                                Image(systemName: "puzzlepiece.extension")
                                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text)
                                Text("→ 再点闪电旁的")
                                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                                Image(systemName: "pin")
                                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text)
                                Text("即可固定到工具栏")
                                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))

            ExtensionDemoStrip()
            VStack(spacing: 0) {
                tableRow(alignment: .top) { Color.clear.frame(height: 1) } full: {
                    columnTitle(L("完整版"), hint: L("功能齐全"), recommended: true)
                } store: {
                    columnTitle(L("商店版"), hint: L("安装简单"), recommended: false)
                }
                .padding(.bottom, 12)
                ForEach(Self.abilities, id: \.0) { contentRow($0) }
                sectionGap
                ForEach(Self.setup, id: \.0) { contentRow($0) }
                sectionGap
                browserRow("Chrome", bundle: "com.google.Chrome", page: "chrome://extensions",
                           store: "https://chromewebstore.google.com/detail/achpnnoffkoeomkmofbcjpnmifaeanjg")
                browserRow("Edge", bundle: "com.microsoft.edgemac", page: "edge://extensions",
                           store: "https://microsoftedge.microsoft.com/addons/detail/onnpjcddpnfmaahjjdcibcofebfgopei")
            }
            .padding(Self.tablePadding)
            // 推荐的一列整列铺浅色，一眼看出该选哪个
            .background(alignment: .leading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.tint.opacity(0.08))
                    .frame(width: Self.columnWidth + 12)
                    .padding(.vertical, 8)
                    .padding(.leading, Self.tablePadding + Self.labelWidth + Self.gap - 6)
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line))
        }
        .padding(26)
        .frame(width: 708)
        .background(Theme.window)
        .tint(Theme.tint)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in reload() }
    }

    private func tableRow<L: View, F: View, S: View>(alignment: VerticalAlignment = .firstTextBaseline, @ViewBuilder label: () -> L, @ViewBuilder full: () -> F, @ViewBuilder store: () -> S) -> some View {
        HStack(alignment: alignment, spacing: Self.gap) {
            label().frame(width: Self.labelWidth, alignment: .leading)
            full().frame(width: Self.columnWidth, alignment: .leading)
            store().frame(width: Self.columnWidth, alignment: .leading)
        }
    }

    private func contentRow(_ row: (String, Cell, Cell)) -> some View {
        tableRow {
            Text(L(row.0)).font(.system(size: 13))
        } full: {
            cell(row.1)
        } store: {
            cell(row.2)
        }
        .padding(.vertical, 6)
    }

    private var sectionGap: some View {
        Rectangle().fill(Theme.line).frame(height: 1).padding(.vertical, 8)
    }

    private func columnTitle(_ title: String, hint: String, recommended: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(L(title)).font(.system(size: 15, weight: .bold))
                if recommended {
                    Text("推荐").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.tint))
                }
            }
            .frame(height: 20)
            Text(L(hint)).font(.system(size: 12)).foregroundStyle(Theme.sub)
        }
    }

    @ViewBuilder private func cell(_ value: Cell) -> some View {
        switch value {
        case .yes: Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.tint)
        case .no: Text("不支持").font(.system(size: 12.5)).foregroundStyle(Theme.sub)
        case .note(let text): Text(L(text)).font(.system(size: 12.5)).foregroundStyle(Theme.sub)
        case .text(let text): Text(L(text)).font(.system(size: 12.5)).foregroundStyle(Theme.text.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func stepNumber(_ num: String) -> some View {
        Text(num)
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Circle().fill(Theme.tint))
    }

    private func stepRow(_ num: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            stepNumber(num)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func browserDevBadge(browser: String, location: String, label: String) -> some View {
        HStack(spacing: 5) {
            Text(browser).font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.tint)
            Text(location).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text)
            Text(label).font(.system(size: 11.5)).foregroundStyle(Theme.sub)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.faint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.line))
    }

    private func reload() { seen = UserDefaults.standard.dictionary(forKey: BrowserExtension.seenKey) as? [String: Date] ?? [:] }

    /// 完整版曾连过即记为已安装，近 20 分钟连过为已连接；商店版只在发送链接时连接，所以只能说「用过」
    private func status(_ browser: String, store: Bool) -> (text: String, installed: Bool, connected: Bool, outdated: Bool) {
        let at = seen["\(browser).\(store ? "store" : "full")"]
        if store { return at == nil ? ("", false, false, false) : (L("已用过"), true, true, false) }
        guard let at else { return ("", false, false, false) }
        let connected = Date().timeIntervalSince(at) < 1200
        let reported = BrowserExtension.installedVersion(for: browser)
        let current = BrowserExtension.bundledVersion
        let outdated = !current.isEmpty && (reported == nil || reported!.compare(current, options: .numeric) == .orderedAscending)
        let text = outdated ? L("有新版本") : (connected ? L("已连接") : L("已安装"))
        return (text, true, connected, outdated)
    }

    private func browserRow(_ name: String, bundle: String, page: String, store: String) -> some View {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
        let fullStatus = status(name, store: false)
        return HStack(spacing: Self.gap) {
            HStack(spacing: 9) {
                if let app {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 24, height: 24)
                } else {
                    Image(systemName: "globe").font(.system(size: 18)).foregroundStyle(Theme.sub).frame(width: 24, height: 24)
                }
                Text(app == nil ? String(localized: "\(name)（未安装）") : name).font(.system(size: 13.5, weight: .semibold))
            }
            .frame(width: Self.labelWidth, alignment: .leading)
            let buttonTitle = fullStatus.outdated ? L("手动更新") : (fullStatus.installed ? L("打开扩展页") : L("手动安装"))
            installCell(fullStatus, title: buttonTitle, prominent: !fullStatus.installed || fullStatus.outdated, enabled: app != nil) {
                guard let app else { return }
                BrowserExtension.install()
                if fullStatus.outdated || fullStatus.installed {
                    BrowserExtension.dismissReloadPrompt(for: name)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([BrowserExtension.folder])
                }
                openPage(page, app: app.deletingPathExtension().lastPathComponent)
            }
            .frame(width: Self.columnWidth, alignment: .leading)
            installCell(status(name, store: true), title: L("去商店添加"), prominent: false, enabled: app != nil) {
                guard let app else { return }
                NSWorkspace.shared.open([URL(string: store)!], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
            .frame(width: Self.columnWidth, alignment: .leading)
        }
        .padding(.vertical, 5)
    }

    private func installCell(_ status: (text: String, installed: Bool, connected: Bool, outdated: Bool), title: String, prominent: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            if prominent {
                Button(L(title), action: action).buttonStyle(.borderedProminent).disabled(!enabled)
            } else {
                Button(L(title), action: action).buttonStyle(.bordered).disabled(!enabled)
            }
            if status.installed {
                Label(L(status.text), systemImage: status.outdated ? "arrow.clockwise.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(status.outdated ? Theme.tint : Theme.sub)
                    .fixedSize()
            }
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Theme.sub).frame(width: 84, alignment: .leading)
            Text(String(repeating: "•", count: 16)).font(.system(size: 12.5, design: .monospaced)).lineLimit(1)
            Spacer()
            Button(copied == value ? L("已复制") : L("复制")) { AppInfo.copy(value); copied = value }.controlSize(.small)
        }
        .padding(.horizontal, 12).frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.faint))
    }

    /// chrome:// / edge:// 页面不能当普通网址打开，用 AppleScript 让浏览器自己开新标签
    private func openPage(_ url: String, app: String) {
        let src = "tell application \"\(app)\" to open location \"\(url)\"\ntell application \"\(app)\" to activate"
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
    }

    private func open(_ url: String, app: String) {
        let appURL = URL(fileURLWithPath: "/Applications/\(app).app")
        NSWorkspace.shared.open([URL(string: url)!], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }
}

private enum DemoBrowser: String, CaseIterable, Identifiable {
    case chrome = "Chrome"
    case edge = "Edge"
    var id: String { rawValue }
    var accent: Color {
        self == .chrome ? Color(red: 0.10, green: 0.45, blue: 0.91) : Color(red: 0.0, green: 0.50, blue: 0.52)
    }
}

/// 模仿 Codex 的直观操作演示：支持 Chrome / Edge 切换，循环演示「安装扩展」与「固定到工具栏」两步真实操作。
private struct ExtensionDemoStrip: View {
    @State private var browser: DemoBrowser = .chrome
    @State private var step = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("操作演示").font(.system(size: 13.5, weight: .semibold))
                Text("切换浏览器查看对应开关位置与图标反馈")
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
                Spacer()
                Picker("", selection: $browser) {
                    ForEach(DemoBrowser.allCases) { b in
                        Text(b.rawValue).tag(b)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }

            HStack(spacing: 12) {
                installDemoCard
                pinDemoCard
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_150_000_000)
                withAnimation(.spring(response: 0.44, dampingFraction: 0.84)) {
                    step = (step + 1) % 5
                }
            }
        }
    }

    private var installDemoCard: some View {
        let devOn = step >= 1
        let dragging = step == 2
        let installed = step >= 3
        let celebrating = step >= 4

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("步骤 1 · 安装扩展").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    if installed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                    }
                    Text(installCaption)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(installed ? Color(nsColor: .systemGreen) : Theme.tint)
                }
            }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.window)
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))

                VStack(spacing: 0) {
                    // 迷你浏览器顶栏
                    HStack(spacing: 5) {
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 5, height: 5)
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 5, height: 5)
                        Text(browser == .chrome ? "chrome://extensions" : "edge://extensions")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Theme.sub)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Theme.faint, in: Capsule())
                        Spacer()
                        if browser == .chrome {
                            devToggle(title: L("开发者模式"), on: devOn, pulse: step == 1)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Theme.raised)

                    Divider()

                    // 扩展页主体
                    ZStack {
                        if browser == .edge {
                            // Edge 左侧栏 + 左下角开关
                            HStack(spacing: 0) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("扩展").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.sub)
                                    Spacer()
                                    devToggle(title: L("开发人员模式"), on: devOn, pulse: step == 1)
                                }
                                .padding(7)
                                .frame(width: 96, alignment: .leading)
                                .background(Theme.faint.opacity(0.6))
                                Divider()
                                dropArea(dragging: dragging, installed: installed, celebrating: celebrating)
                            }
                        } else {
                            dropArea(dragging: dragging, installed: installed, celebrating: celebrating)
                        }
                    }
                }

                // 模拟鼠标指针
                Image(systemName: "cursorarrow")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .shadow(color: .white.opacity(0.8), radius: 1.5)
                    .offset(installCursorOffset)
                    .opacity(celebrating ? 0.35 : 1)
            }
            .frame(height: 132)
            .clipped()
        }
        .padding(11)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
    }

    private func devToggle(title: String, on: Bool, pulse: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 8.5, weight: .medium)).foregroundStyle(Theme.text)
            Capsule()
                .fill(on ? browser.accent : Color.primary.opacity(0.18))
                .frame(width: 20, height: 11)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 9, height: 9).padding(1)
                }
                .overlay {
                    if pulse {
                        Capsule()
                            .strokeBorder(browser.accent.opacity(0.55), lineWidth: 1.5)
                            .scaleEffect(1.35)
                    }
                }
        }
    }

    private func dropArea(dragging: Bool, installed: Bool, celebrating: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(dragging ? Theme.tint.opacity(0.08) : Color.clear)
                .padding(8)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: dragging ? 1.5 : 1.2, dash: [4, 3]))
                .foregroundStyle(dragging ? Theme.tint : Color.primary.opacity(0.15))
                .padding(8)

            if installed {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.tint)
                        .frame(width: 24, height: 24)
                        .overlay { Image(systemName: "bolt.fill").font(.system(size: 11.5)).foregroundStyle(.white) }
                        .shadow(color: Theme.tint.opacity(celebrating ? 0.35 : 0), radius: 5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("闪电全能下载").font(.system(size: 10.5, weight: .semibold))
                        Text("已启用")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color(nsColor: .systemGreen).opacity(0.12), in: Capsule())
                    }
                    Spacer()
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color(nsColor: .systemGreen))
                        .scaleEffect(celebrating ? 1.12 : 1.0)
                }
                .padding(8)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(celebrating ? Color(nsColor: .systemGreen).opacity(0.45) : Theme.line, lineWidth: celebrating ? 1.2 : 1)
                )
                .padding(14)
                .transition(.scale(scale: 0.90).combined(with: .opacity))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(Theme.tint)
                    Text("BrowserExtension").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.text)
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(dragging ? Theme.tint.opacity(0.5) : Theme.line))
                .shadow(color: .black.opacity(dragging ? 0.18 : 0.06), radius: dragging ? 6 : 2, y: 2)
                .scaleEffect(dragging ? 1.05 : 1.0)
                .offset(x: dragging ? 0 : -44, y: dragging ? 0 : 28)
                .opacity(step >= 1 ? 1 : 0.50)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pinDemoCard: some View {
        let menuOpen = step >= 1 && step <= 3
        let pinned = step >= 2
        let celebrating = step >= 3

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("步骤 2 · 固定到工具栏").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    if celebrating {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                    }
                    Text(pinCaption)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(celebrating ? Color(nsColor: .systemGreen) : Theme.tint)
                }
            }

            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.window)
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))

                VStack(spacing: 0) {
                    // 地址栏 + 右侧工具栏图标
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Theme.faint)
                            .frame(height: 16)
                            .overlay(alignment: .leading) {
                                Text("https://...").font(.system(size: 8.5)).foregroundStyle(Theme.sub).padding(.leading, 6)
                            }
                        if pinned {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Theme.tint)
                                .frame(width: 16, height: 16)
                                .overlay { Image(systemName: "bolt.fill").font(.system(size: 9.5)).foregroundStyle(.white) }
                                .scaleEffect(step == 3 ? 1.18 : 1.0)
                                .overlay {
                                    if celebrating {
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(Theme.tint.opacity(step == 4 ? 0.70 : 0.45), lineWidth: 1.8)
                                            .scaleEffect(step == 4 ? 1.48 : 1.25)
                                            .opacity(step == 4 ? 0.85 : 1)
                                    }
                                }
                                .transition(.scale(scale: 0.5).combined(with: .opacity))
                        }
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(menuOpen ? Theme.text : Theme.sub)
                            .padding(3)
                            .background(menuOpen ? Theme.faint : Color.clear, in: Circle())
                            .overlay {
                                if step == 1 {
                                    Circle()
                                        .strokeBorder(browser.accent.opacity(0.55), lineWidth: 1.5)
                                        .scaleEffect(1.25)
                                }
                            }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Theme.raised)

                    Divider()

                    if step == 4 {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.tint)
                            Text("工具栏已出现橙色闪电图标，随时一键点击下载")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Theme.sub)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                    } else {
                        Spacer()
                    }
                }

                // 扩展下拉菜单
                if menuOpen {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(browser == .chrome ? "扩展程序" : "扩展")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Theme.sub)
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Theme.tint)
                                .frame(width: 15, height: 15)
                                .overlay { Image(systemName: "bolt.fill").font(.system(size: 8.5)).foregroundStyle(.white) }
                            Text("闪电全能下载").font(.system(size: 10, weight: .medium))
                            Spacer()
                            Image(systemName: pinned ? (browser == .chrome ? "pin.fill" : "pin.slash") : "pin")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(pinned ? browser.accent : Theme.sub)
                                .overlay {
                                    if step == 2 {
                                        Circle()
                                            .strokeBorder(browser.accent.opacity(0.6), lineWidth: 1.5)
                                            .frame(width: 18, height: 18)
                                    }
                                }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(Theme.faint.opacity(0.8), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .padding(8)
                    .frame(width: 186)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                    .padding(.top, 28)
                    .padding(.trailing, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 模拟鼠标指针
                Image(systemName: "cursorarrow")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .shadow(color: .white.opacity(0.8), radius: 1.5)
                    .offset(pinCursorOffset)
                    .opacity(step == 4 ? 0.35 : 1)
            }
            .frame(height: 132)
            .clipped()
        }
        .padding(11)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
    }

    private var installCaption: String {
        switch step {
        case 0: return browser == .chrome ? L("定位右上角开关") : L("定位左下角开关")
        case 1: return L("打开开发者开关")
        case 2: return L("拖入扩展文件夹")
        case 3: return L("扩展卡片已启用")
        default: return L("安装完成")
        }
    }

    private var pinCaption: String {
        switch step {
        case 0: return L("点右上角拼图")
        case 1: return L("找到闪电全能下载")
        case 2: return browser == .chrome ? L("点图钉变蓝") : L("点图钉固定")
        case 3: return L("图标固定到工具栏")
        default: return L("已固定 · 完成")
        }
    }

    private var installCursorOffset: CGSize {
        switch step {
        case 0: return browser == .chrome ? CGSize(width: 266, height: 14) : CGSize(width: 72, height: 108)
        case 1: return browser == .chrome ? CGSize(width: 266, height: 14) : CGSize(width: 72, height: 108)
        case 2: return CGSize(width: 175, height: 76)
        default: return CGSize(width: 210, height: 82)
        }
    }

    private var pinCursorOffset: CGSize {
        switch step {
        case 0: return CGSize(width: -11, height: 14)
        case 1: return CGSize(width: -18, height: 64)
        case 2: return CGSize(width: -20, height: 64)
        default: return CGSize(width: -36, height: 14)
        }
    }
}
