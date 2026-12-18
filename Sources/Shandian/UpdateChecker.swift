import UniformTypeIdentifiers
import AppKit
import CryptoKit

/// 检查更新与一键更新（沿用小清）：启动和每 4 小时静默检查 GitHub 最新正式版（不含预发布，Windows 的 `win-v…` 不算）。
/// 有新版时在 App 里下载本机芯片对应的安装包（显示进度）→ 对 GitHub 给的 SHA-256 → 核对 bundle id、版本号和签名 →
/// 旧版移到废纸篓、新版放回原处（没有写权限时走系统授权框） → 退出（任务先暂停）后重新打开，下载自动续上。
/// App 自己下载的文件不带隔离标记，Gatekeeper 不会拦新版
@MainActor
final class UpdateChecker: ObservableObject {
    struct Release: Equatable, Codable {
        let version: String
        let page: URL
        /// The zip to install; nil when the release has none (then the button opens the release page).
        let asset: URL?
        /// "sha256:…" from GitHub's asset listing.
        let digest: String?
        /// Bullets of the release's "更新内容" section.
        let notes: [String]
    }

    enum Phase: Equatable {
        case idle
        case checking
        case downloading(Double)
        case waitingForTasks
        case installing
    }

    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    /// Read at both boundaries, including when an update was prepared while a new job started.
    var hasBlockingWork: @MainActor () -> Bool = { false }

    private func waitForIdleWork(_ id: UUID) async throws {
        while hasBlockingWork() {
            guard transferID == id else { throw CancellationError() }
            if phase != .waitingForTasks { phase = .waitingForTasks }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard transferID == id else { throw CancellationError() }
        try Task.checkCancellation()
    }
    @Published private(set) var available: Release?
    @Published private(set) var newVersionNotice: String?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastSuccessfulCheck: Date?
    @Published private(set) var lastCheckFailed = false
    @Published private(set) var postUpdate: HistoryEntry?
    @Published var automatic: Bool {
        didSet {
            guard automatic != oldValue else { return }
            defaults.set(automatic, forKey: Keys.automatic)
            if automatic { startAutomaticChecks() }
            else {
                checkLoop?.cancel(); checkLoop = nil
                available = nil; newVersionNotice = nil
            }
        }
    }

    static let checkInterval: TimeInterval = 4 * 60 * 60
    private let defaults: UserDefaults
    private let currentVersion: String
    private let mayCheckOnStartup: Bool
    private let fetch: @Sendable () async -> Release?
    private let clock: () -> Date
    private var checkLoop: Task<Void, Never>?
    private var lastAttempt: Date?

    private enum Keys {
        static let automatic = "updateAutoCheck"
        static let lastCheck = "updateLastCheck"
        static let latest = "updateLatestRelease"
        static let lastNotified = "updateLastNotifiedVersion"
        static let lastLaunched = "updateHighestLaunchedVersion"
        static let pendingWhatsNew = "updatePendingWhatsNewVersion"
    }

    init(defaults: UserDefaults = .standard, currentVersion: String = AppInfo.version,
         mayCheckOnStartup: Bool = Bundle.main.bundleURL.pathExtension == "app",
         clock: @escaping () -> Date = Date.init, history: [HistoryEntry]? = nil,
         fetch: @escaping @Sendable () async -> Release? = { await UpdateChecker.fetchRelease() }) {
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.mayCheckOnStartup = mayCheckOnStartup
        self.clock = clock
        self.fetch = fetch
        self.automatic = defaults.object(forKey: Keys.automatic) as? Bool ?? true
        self.lastSuccessfulCheck = defaults.object(forKey: Keys.lastCheck) as? Date

        let prior = defaults.string(forKey: Keys.lastLaunched)
        if Self.isNewer(currentVersion, than: "0.0"), prior == nil || Self.isNewer(currentVersion, than: prior ?? "") {
            defaults.set(currentVersion, forKey: Keys.lastLaunched)
            if prior != nil { defaults.set(currentVersion, forKey: Keys.pendingWhatsNew) }
        }
        if defaults.string(forKey: Keys.pendingWhatsNew) == currentVersion {
            postUpdate = (history ?? ReleaseHistory.bundled()).first { $0.version == currentVersion }
                ?? HistoryEntry(version: currentVersion, date: "", notes: [], page: nil, isDevelopment: AppInfo.isDev)
        }
        if automatic, let release = Self.usableCachedRelease(defaults.data(forKey: Keys.latest)),
           Self.isNewer(release.version, than: currentVersion) { available = release }
    }

    func markNewVersionNoticeShown() {
        if let version = newVersionNotice { defaults.set(version, forKey: Keys.lastNotified) }
    }

    func dismissNewVersionNotice() { markNewVersionNoticeShown(); newVersionNotice = nil }

    func markPostUpdateShown() {
        if defaults.string(forKey: Keys.pendingWhatsNew) == postUpdate?.version {
            defaults.removeObject(forKey: Keys.pendingWhatsNew)
        }
    }

    func dismissPostUpdate() { markPostUpdateShown(); postUpdate = nil }

    func startAutomaticChecks() {
        guard automatic, mayCheckOnStartup, checkLoop == nil else { return }
        if let pretend = ProcessInfo.processInfo.environment["SHANDIAN_PRETEND_UPDATE"],
           Self.isNewer(pretend, than: currentVersion) {
            available = Release(version: pretend, page: URL(string: "https://github.com/chenmozhe008/shandian-download/releases/latest")!,
                                asset: nil, digest: nil, notes: [])
            return
        }
        checkLoop = Task { [weak self] in
            await self?.checkIfDue(onLaunch: true)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await self?.checkIfDue()
                if self == nil { return }
            }
        }
    }

    /// Keeps timing relative to the latest attempt, while a failed check never advances the successful timestamp.
    func checkIfDue(onLaunch: Bool = false) async {
        guard automatic, onLaunch || lastAttempt.map({ clock().timeIntervalSince($0) >= Self.checkInterval }) ?? true else { return }
        await check(manual: false)
    }

    nonisolated static func usableCachedRelease(_ data: Data?) -> Release? {
        guard let data, let release = try? JSONDecoder().decode(Release.self, from: data), release.asset != nil else { return nil }
        return release
    }

    /// Both background and manual checks are non-modal. Installation always requires a separate user action.
    @discardableResult
    func check(manual: Bool = true) async -> Release? {
        guard phase == .idle, manual || automatic else { return nil }
        phase = .checking
        lastAttempt = clock()
        lastCheckFailed = false
        defer { phase = .idle }
        guard let release = await fetch() else { lastCheckFailed = true; return nil }
        lastSuccessfulCheck = clock()
        defaults.set(lastSuccessfulCheck, forKey: Keys.lastCheck)
        defaults.set(try? JSONEncoder().encode(release), forKey: Keys.latest)
        guard !Task.isCancelled, manual || automatic else { return release }
        guard Self.isNewer(release.version, than: currentVersion) else {
            available = nil; newVersionNotice = nil
            return release
        }
        available = release
        let lastNotified = defaults.string(forKey: Keys.lastNotified)
        if lastNotified == nil || Self.isNewer(release.version, than: lastNotified ?? "") {
            newVersionNotice = release.version
        }
        return release
    }

    /// The existing fixture hook substitutes a local release feed; it never auto-installs.
    private nonisolated static func fetchRelease() async -> Release? {
        let override = ProcessInfo.processInfo.environment["SHANDIAN_UPDATE_FEED"].flatMap(URL.init(string:))
        let url = override ?? URL(string: "https://api.github.com/repos/chenmozhe008/shandian-download/releases/latest")!
        if url.isFileURL { return (try? Data(contentsOf: url)).flatMap(Self.parse) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let (data, response) = try? await GitHubAPI.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200, let parsed = Self.parse(data) { return parsed }
        if override == nil, let page = await Self.checkReleasePage() { return page }
        if override == nil { return await Self.checkAtomFeed() }
        return nil
    }

    private nonisolated static func checkReleasePage() async -> Release? {
        let url = URL(string: "https://github.com/chenmozhe008/shandian-download/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url else { return nil }
        return releaseFromPage(finalURL)
    }

    private nonisolated static func checkAtomFeed() async -> Release? {
        let url = URL(string: "https://github.com/chenmozhe008/shandian-download/releases.atom")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/atom+xml, application/xml", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await GitHubAPI.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let newest = parseAtomVersions(data).first,
              let page = URL(string: "https://github.com/chenmozhe008/shandian-download/releases/tag/v\(newest)") else { return nil }
        return releaseFromPage(page)
    }

    /// 从 GitHub `releases.atom` 提取所有纯正式版 macOS 版本号（忽略 `-windows`、`rc`、`beta` 等），按版本号降序返回。
    nonisolated static func parseAtomVersions(_ data: Data) -> [String] {
        final class AtomLinkCollector: NSObject, XMLParserDelegate {
            var inEntry = false
            var closedFeed = false
            var hrefs: [String] = []

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                if elementName == "entry" { inEntry = true }
                else if elementName == "link", inEntry, let href = attributeDict["href"] {
                    hrefs.append(href)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                if elementName == "entry" { inEntry = false }
                else if elementName == "feed" { closedFeed = true }
            }
        }
        let collector = AtomLinkCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse(), collector.closedFeed else { return [] }
        let prefix = "https://github.com/chenmozhe008/shandian-download/releases/tag/v"
        var unique = Set<String>()
        for href in collector.hrefs where href.hasPrefix(prefix) {
            let raw = String(href.dropFirst(prefix.count))
            let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { continue }
            unique.insert(raw)
        }
        return unique.sorted { isNewer($0, than: $1) }
    }

    nonisolated static func releaseFromPage(_ url: URL) -> Release? {
        guard url.scheme == "https", url.host == "github.com" else { return nil }
        let parts = url.pathComponents
        guard parts.count == 6, Array(parts[1...4]) == ["chenmozhe008", "shandian-download", "releases", "tag"] else { return nil }
        let tag = parts[5]
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard !version.isEmpty, version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        // API 不通或被限流时只拿得到版本号；附件名固定，地址能直接拼出来，照样走一键更新（发布说明缺省、无 digest）
        let chip = isAppleSilicon ? "AppleSilicon" : "Intel"
        let asset = URL(string: "https://github.com/chenmozhe008/shandian-download/releases/download/\(tag)/Shandian-\(version)-\(chip).zip")
        return Release(version: version, page: url, asset: asset, digest: nil, notes: [])
    }

    nonisolated static func parse(_ data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["draft"] as? Bool != true, json["prerelease"] as? Bool != true,
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let cleanVersion = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isNewer(cleanVersion, than: "0.0") else { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        // 按芯片分包：Shandian-<版本>-AppleSilicon.zip / -Intel.zip（Rosetta 下 uname 不准，看 hw.optional.arm64）
        let chip = isAppleSilicon ? "-AppleSilicon.zip" : "-Intel.zip"
        let zip = assets.first { ($0["name"] as? String)?.hasPrefix("Shandian-") == true && ($0["name"] as? String)?.hasSuffix(chip) == true }
        return Release(version: cleanVersion, page: page,
                       asset: (zip?["browser_download_url"] as? String).flatMap(URL.init(string:)),
                       digest: zip?["digest"] as? String,
                       notes: notes(json["body"] as? String ?? ""))
    }

    /// The "- " lines under the release's "更新内容" heading.
    nonisolated static func notes(_ body: String, isEnglish: Bool = AppLanguage.isEnglish) -> [String] {
        var inSection = false
        var lines: [String] = []
        for line in body.components(separatedBy: .newlines) {
            if line.hasPrefix("#") {
                let heading = line.replacingOccurrences(of: "’", with: "'")
                inSection = heading.contains(isEnglish ? "What's New" : "更新内容")
                continue
            }
            if inSection, line.hasPrefix("- ") { lines.append(String(line.dropFirst(2))) }
        }
        return lines
    }

    func checkFromMenu() { Task { await check() } }

    func startUpdate(confirmedVersion: String? = nil) {
        guard let release = available, phase == .idle,
              confirmedVersion == nil || confirmedVersion == release.version,
              Self.isNewer(release.version, than: currentVersion) else { return }
        dismissNewVersionNotice()
        guard release.asset != nil else {
            showFailure(release, message: L("暂时无法获取安装包信息。"))
            return
        }
        install(release)
    }

    func cancelDownload() {
        switch phase {
        case .downloading, .waitingForTasks: break
        default: return
        }
        transferID = nil
        transfer?.cancel()
        transfer = nil
        phase = .idle
    }

    // 镜像只接收公开正式包地址，校验值必须来自官方发布信息。
    nonisolated static func sources(for release: Release) -> [URL] {
        guard let url = release.asset else { return [] }
        let chip = isAppleSilicon ? "AppleSilicon" : "Intel"
        let expected = "https://github.com/chenmozhe008/shandian-download/releases/download/v\(release.version)/Shandian-\(release.version)-\(chip).zip"
        guard url.absoluteString == expected, isNewer(release.version, than: "0.0"),
              let digest = release.digest, digest.hasPrefix("sha256:"), digest.count == 71,
              digest.dropFirst(7).allSatisfy({ $0.isHexDigit }) else { return [url] }
        return [url] + GitHubMirror.githubMirrors.prefix(2).compactMap { URL(string: $0 + "/" + expected) }
    }

    func install(_ release: Release, localFile: URL? = nil) {
        guard phase == .idle, Self.isNewer(release.version, than: currentVersion),
              localFile != nil || release.asset != nil else { return }
        let id = UUID()
        transferID = id
        phase = localFile == nil ? .downloading(0) : .installing
        transfer = Task { [weak self] in
            guard let self else { return }
            defer {
                if transferID == id { transferID = nil; transfer = nil }
            }
            var message = L("暂时无法下载更新。")
            for source in localFile.map({ [$0] }) ?? Self.sources(for: release) {
                guard transferID == id, !Task.isCancelled else { return }
                do {
                    try await waitForIdleWork(id)
                    let zip: URL
                    if let localFile {
                        zip = localFile
                    } else {
                        phase = .downloading(0)
                        zip = try await Self.download(source) { [weak self] fraction in
                            Task { @MainActor [weak self] in
                                guard let self, self.transferID == id, case .downloading = self.phase else { return }
                                self.phase = .downloading(fraction)
                            }
                        }
                    }
                    defer { if localFile == nil { try? FileManager.default.removeItem(at: zip) } }
                    try Task.checkCancellation()
                    phase = .installing
                    let app = try await Task.detached { try Self.prepare(zip, release: release) }.value
                    do {
                        try await waitForIdleWork(id)
                        try await installPrepared(app, id: id)
                    } catch {
                        // Only prepare()'s own disposable staging directory, never a provided zip.
                        let folder = app.deletingLastPathComponent()
                        if folder.lastPathComponent.hasPrefix("shandian-update-"),
                           folder.standardizedFileURL == FileManager.default.temporaryDirectory.appendingPathComponent(folder.lastPathComponent, isDirectory: true).standardizedFileURL {
                            try? FileManager.default.removeItem(at: folder)
                        }
                        throw error
                    }
                    return
                } catch {
                    guard transferID == id, !Task.isCancelled else { return }
                    message = error.localizedDescription
                }
            }
            phase = .idle
            showFailure(release, message: message)
        }
    }

    nonisolated static func assistantPrompt(current: String, target: String?) -> String {
        let chip = isAppleSilicon ? "Apple Silicon" : "Intel"
        let version = target.map { "v" + $0 } ?? "最新正式版"
        if AppLanguage.isEnglish {
            return "Update Shandian for macOS (\(chip)) from v\(current) to \(version). Use https://github.com/chenmozhe008/shandian-download/releases only. Do not downgrade. Verify the official SHA-256 and publisher signature against the installed app. Stop if verification fails. Preserve settings, tasks and a rollback copy. Reopen and verify the version. Never disable macOS security."
        }
        return "请将 Mac（\(chip)）上的闪电全能下载从 v\(current) 更新到\(version)。从 https://github.com/chenmozhe008/shandian-download/releases 获取对应架构的正式包，禁止降级。核对官方 SHA-256、应用标识和发布者签名与现装版一致，无法验证就停止。保留设置和任务，正常退出，备份旧版，安装后重新打开并核对版本。不要关闭系统安全保护。"
    }

    func copyUpdatePrompt() {
        AppInfo.copy(Self.assistantPrompt(current: currentVersion, target: available?.version))
    }

    private func showFailure(_ release: Release, message: String) {
        let alert = NSAlert()
        alert.messageText = L("未能完成更新")
        alert.informativeText = message
        alert.addButton(withTitle: L("重试"))
        alert.addButton(withTitle: L("取消"))
        alert.addButton(withTitle: L("其他方式"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if release.asset == nil { checkFromMenu() } else { install(release) }
        case .alertThirdButtonReturn:
            let options = NSAlert()
            options.messageText = L("其他更新方式")
            options.informativeText = L("复制指令后，可粘贴到支持本机操作的 AI 助手中。")
            options.addButton(withTitle: L("复制 AI 更新指令"))
            options.addButton(withTitle: L("取消"))
            options.addButton(withTitle: L("选择本地更新包"))
            options.addButton(withTitle: L("前往下载页面"))
            switch options.runModal() {
            case .alertFirstButtonReturn: copyUpdatePrompt()
            case .alertThirdButtonReturn:
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.zip]
                if panel.runModal() == .OK, let url = panel.url { install(release, localFile: url) }
            case NSApplication.ModalResponse(rawValue: 1003): NSWorkspace.shared.open(release.page)
            default: break
            }
        default: break
        }
    }

    private func installPrepared(_ app: URL, id: UUID) async throws {
        try await waitForIdleWork(id)
        do {
            phase = .installing
            try Self.swapAndRelaunch(with: app)
            NSApp.terminate(nil)
        } catch {
            phase = .installing
            let alert = NSAlert()
            alert.messageText = L("未能自动安装更新")
            guard FileManager.default.fileExists(atPath: app.path) else {
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: L("好"))
                alert.runModal()
                phase = .idle
                return
            }
            alert.informativeText = String(localized: "\(error.localizedDescription)\n\n更新包已下载并校验。可以重试，或显示已下载的应用并手动替换；系统可能要求管理员授权。")
            alert.addButton(withTitle: L("重试安装"))
            alert.addButton(withTitle: L("显示已下载的应用"))
            alert.addButton(withTitle: L("取消"))
            let response = alert.runModal()
            if response == .alertFirstButtonReturn { try await installPrepared(app, id: id); return }
            if response == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([app]) }
            phase = .idle
        }
    }

    struct UpdateError: LocalizedError {
        let errorDescription: String?
        var permissionDenied = false
        init(_ message: String, permissionDenied: Bool = false) {
            errorDescription = message
            self.permissionDenied = permissionDenied
        }
    }

    private nonisolated static func download(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let delegate = DownloadDelegate(progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(for: URLRequest(url: url), delegate: delegate)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: file)
            throw UpdateError(String(localized: "下载失败（HTTP \(http.statusCode)）。"))
        }
        return file
    }

    /// Unpacks the download and makes sure it is the app it claims to be, ready to put in place.
    nonisolated static func prepare(_ zip: URL, release: Release) throws -> URL {
        if let digest = release.digest, digest.hasPrefix("sha256:") {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard hash == digest.dropFirst("sha256:".count).lowercased() else { throw UpdateError(L("下载的文件不完整或已损坏。")) }
        }
        // 创建前显式标注目录，避免与解压后带末尾斜杠的父目录 URL 比较时误拒绝同一路径。
        let folder = FileManager.default.temporaryDirectory.appending(path: "shandian-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: folder) } }
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path]) else { throw UpdateError(L("无法解压下载的文件。")) }
        let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" }), let bundle = Bundle(url: app),
              app.resolvingSymlinksInPath().deletingLastPathComponent() == folder.resolvingSymlinksInPath(),
              bundle.bundleIdentifier == "io.github.chenmozhe008.shandian",
              bundle.infoDictionary?["CFBundleShortVersionString"] as? String == release.version else {
            throw UpdateError(String(localized: "下载的文件不是闪电全能下载 \(release.version)。"))
        }
        // 与已发布 Mac 正式包使用的固定签名证书一致。轮换证书前需先发布过渡版本。
        let requirement = #"identifier "io.github.chenmozhe008.shandian" and certificate leaf = H"71974a60428b1e6b5fa4beafc296e4b3746aa187""#
        let architecture = isAppleSilicon ? NSBundleExecutableArchitectureARM64 : NSBundleExecutableArchitectureX86_64
        guard bundle.executableArchitectures?.contains(NSNumber(value: architecture)) == true,
              run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement, app.path]) else { throw UpdateError(L("新版本的签名校验未通过。")) }
        _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        keep = true
        return app
    }

    /// Moves the running app to the Trash (macOS allows this; the process keeps running), puts the new one in
    /// its place, and leaves a small script to open it once this process has quit. A failed move puts the old app back.
    /// 没有写权限（标准账号、App 属于别的用户）时弹系统授权框，由管理员密码完成替换，不让用户手动替换。
    private static func swapAndRelaunch(with app: URL) throws {
        let target = installTarget(for: Bundle.main.bundleURL)
        let relaunch = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"",
                                 "shandian-update", String(getpid()), target.path]
            try process.run()
        }
        let backupOld: () throws -> URL? = {
            guard FileManager.default.fileExists(atPath: target.path) else { return nil }
            var trashed: NSURL?
            try FileManager.default.trashItem(at: target, resultingItemURL: &trashed)
            guard let backup = trashed as URL? else {
                throw UpdateError(L("旧版已移入废纸篓，但无法确定其位置；请从废纸篓恢复旧版。"))
            }
            return backup
        }
        do {
            guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
                throw UpdateError(String(localized: "没有权限写入「\(target.deletingLastPathComponent().path)」。"), permissionDenied: true)
            }
            try replaceApp(at: target, with: app, backup: backupOld, scheduleRelaunch: relaunch)
        } catch where isPermissionDenied(error) {
            try replaceAsAdministrator(target: target, with: app)
            try relaunch()
        }
    }

    /// 从「下载」等位置直接运行时系统把 App 放在只读的临时路径（App Translocation），替换不了也留不住，改装进「应用程序」。
    nonisolated static func installTarget(for bundle: URL) -> URL {
        guard bundle.path.contains("/AppTranslocation/") else { return bundle }
        return URL(fileURLWithPath: "/Applications", isDirectory: true).appendingPathComponent(bundle.lastPathComponent)
    }

    nonisolated static func isPermissionDenied(_ error: Error) -> Bool {
        if let error = error as? UpdateError { return error.permissionDenied }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain { return [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(ns.code) }
        return ns.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(ns.code)
    }

    /// 旧版移进废纸篓再放新版，放不进去就把旧版放回；路径单独加引号，可含空格、中文和单引号。
    nonisolated static func replaceCommand(target: URL, app: URL, backup: URL) -> String {
        let quote = { (path: String) in "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let (t, a, b) = (quote(target.path), quote(app.path), quote(backup.path))
        return "if [ -e \(t) ]; then mv \(t) \(b) || exit 1; fi; mv \(a) \(t) || { [ -e \(b) ] && mv \(b) \(t); exit 1; }"
    }

    private static func replaceAsAdministrator(target: URL, with app: URL) throws {
        let backup = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            .appendingPathComponent("闪电全能下载-旧版-\(AppInfo.version)-\(UUID().uuidString.prefix(8)).app")
        let escape = { (text: String) in text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let command = replaceCommand(target: target, app: app, backup: backup)
        let source = "do shell script \"\(escape(command))\" with prompt \"\(escape(L("闪电全能下载需要授权才能安装新版本。")))\" with administrator privileges"
        var failure: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&failure)
        guard let failure else { return }
        if failure[NSAppleScript.errorNumber] as? Int == -128 { throw UpdateError(L("已取消授权，闪电全能下载没有更改。")) }
        let reason = failure[NSAppleScript.errorMessage] as? String ?? L("未知错误")
        throw UpdateError(String(localized: "授权安装失败：\(reason)"))
    }

    /// 把备份和启动操作作为参数，以便在独立临时目录验证失败回滚。
    nonisolated static func replaceApp(at target: URL, with app: URL, backup: () throws -> URL?,
                                       scheduleRelaunch: () throws -> Void) throws {
        let backup = try backup()
        do {
            try FileManager.default.moveItem(at: app, to: target)
        } catch {
            let failure = error.localizedDescription
            let denied = isPermissionDenied(error)
            if let backup {
                do { try FileManager.default.moveItem(at: backup, to: target) }
                catch { throw UpdateError(L("无法替换应用，且自动恢复旧版失败。请从废纸篓恢复旧版。")) }
            }
            throw UpdateError(String(localized: "无法替换闪电全能下载，旧版已恢复：\(failure)"), permissionDenied: denied)
        }
        do {
            try scheduleRelaunch()
        } catch {
            // 重新启动助手未能启动时，恢复旧版；别报告失败却留下已替换的应用。
            do {
                try FileManager.default.moveItem(at: target, to: app)
                if let backup { try FileManager.default.moveItem(at: backup, to: target) }
            } catch {
                throw UpdateError(L("无法启动更新后的应用，且恢复旧版失败；请检查废纸篓中的旧版和更新文件。"))
            }
            throw UpdateError(L("无法启动更新后的应用，旧版已恢复。"))
        }
    }

    private nonisolated static func run(_ tool: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    nonisolated static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }

    /// Numeric, part by part: 1.10.0 is newer than 1.9.2. A development build ("开发版") never asks.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        struct ParsedVersion {
            let core: [Int]
            let devBuild: Int?   // nil 表示正式版，遵循 SemVer：1.1.0-dev.2 < 1.1.0
        }
        func parse(_ value: String) -> ParsedVersion? {
            let parts = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let coreRaw = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard coreRaw.count >= 2, !coreRaw.contains(nil),
                  coreRaw.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
            let core = coreRaw.compactMap { $0 }
            if parts.count == 1 {
                return ParsedVersion(core: core, devBuild: nil)
            }
            let pre = String(parts[1])
            guard pre.hasPrefix("dev."), let build = Int(pre.dropFirst(4)), build >= 0 else { return nil }
            return ParsedVersion(core: core, devBuild: build)
        }
        guard let new = parse(candidate), let old = parse(current) else { return false }
        for index in 0..<max(new.core.count, old.core.count) {
            let a = index < new.core.count ? new.core[index] : 0
            let b = index < old.core.count ? old.core[index] : 0
            if a != b { return a > b }
        }
        switch (new.devBuild, old.devBuild) {
        case (nil, .some): return true
        case (.some, nil): return false
        case (.some(let a), .some(let b)): return a > b
        case (nil, nil): return false
        }
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: @Sendable (Double) -> Void

    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // 异步 download(for:delegate:) 返回临时文件，此处只需实现协议。
    }
}
