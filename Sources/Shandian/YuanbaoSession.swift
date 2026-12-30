import AppKit
import Foundation
import SwiftUI
import WebKit

/// 腾讯元宝登录态管理与静默直连解析：
/// 首次在应用内登录一次腾讯元宝后，Cookie 保存在本地受限文件（0600）；
/// 后续复制视频号链接直接由桌面端发请求解析，不再打开浏览器或弹出任何标签页。
final class YuanbaoSession: @unchecked Sendable {
    static let shared = YuanbaoSession()

    enum ParseResult: Equatable, Sendable {
        case parsed(playable: String, title: String)
        case needsLogin
        case failed
    }

    struct StoredCookie: Codable, Equatable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let expires: Date?

        func isValid(at now: Date) -> Bool {
            if let expires, expires <= now { return false }
            return !name.isEmpty && !value.isEmpty
        }
    }

    private let lock = NSLock()
    private let fileURL: URL

    init(fileURL: URL = EngineConfig.supportDir.appendingPathComponent("yuanbao.json")) {
        self.fileURL = fileURL
    }

    var hasSession: Bool {
        cookieHeader() != nil
    }

    /// 是否持有已登录账号的会话 Cookie（区分仅访问首页获得的访客 Cookie）
    var hasAuthenticatedSession: Bool {
        let names = Set(loadCookies().map(\.name))
        return names.contains("hy_token") || names.contains("hy_user")
    }

    func loadCookies(now: Date = Date()) -> [StoredCookie] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL),
                  let items = try? JSONDecoder().decode([StoredCookie].self, from: data) else { return [] }
            return items.filter { $0.isValid(at: now) }
        }
    }

    func cookieHeader(now: Date = Date()) -> String? {
        let valid = loadCookies(now: now)
        guard !valid.isEmpty else { return nil }
        return Self.formatCookieHeader(valid)
    }

    static func formatCookieHeader(_ cookies: [StoredCookie]) -> String? {
        var seen = Set<String>()
        var pairs: [String] = []
        for c in cookies where !c.name.isEmpty && !c.value.isEmpty {
            if seen.insert(c.name).inserted {
                pairs.append("\(c.name)=\(c.value)")
            }
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }

    static func isYuanbaoCookieDomain(_ domain: String) -> Bool {
        let d = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return d == "yuanbao.tencent.com" || d == "tencent.com" || d.hasSuffix(".yuanbao.tencent.com")
    }

    static func convert(_ cookies: [HTTPCookie], now: Date = Date()) -> [StoredCookie] {
        cookies.compactMap { c in
            guard isYuanbaoCookieDomain(c.domain) else { return nil }
            let item = StoredCookie(name: c.name, value: c.value, domain: c.domain, path: c.path, expires: c.expiresDate)
            return item.isValid(at: now) ? item : nil
        }
    }

    func save(_ cookies: [StoredCookie]) {
        lock.withLock {
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(cookies) else { return }
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    func mergeResponseCookies(_ response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String] else { return }
        let fresh = Self.convert(HTTPCookie.cookies(withResponseHeaderFields: fields, for: url))
        guard !fresh.isEmpty else { return }
        var map: [String: StoredCookie] = [:]
        for c in loadCookies() { map[c.name] = c }
        for c in fresh { map[c.name] = c }
        save(Array(map.values))
    }

    func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    static func parseResponse(statusCode: Int, data: Data, redirected: Bool) -> ParseResult {
        if statusCode == 401 || statusCode == 403 || redirected { return .needsLogin }
        guard (200..<300).contains(statusCode) else {
            NSLog("[Yuanbao] parse HTTP %d", statusCode)
            return .failed
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            NSLog("[Yuanbao] parse non-JSON response (%d bytes)", data.count)
            return .failed
        }
        let codeStr = (obj["code"].map { "\($0)" } ?? obj["ret"].map { "\($0)" } ?? "")
        let msg = ((obj["msg"] as? String) ?? (obj["message"] as? String) ?? "").lowercased()
        if codeStr == "401" || codeStr == "403" || msg.contains("登录") || msg.contains("login") || msg.contains("unauth") {
            return .needsLogin
        }
        guard let payload = obj["data"] as? [String: Any],
              let playable = (payload["playable_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !playable.isEmpty else {
            NSLog("[Yuanbao] parse missing playable_url (code=%@, msg=%@)", codeStr, String(msg.prefix(80)))
            return .failed
        }
        let titleKeys = ["title", "desc", "description", "feed_desc", "nickname"]
        let title = titleKeys.compactMap { payload[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        return .parsed(playable: playable, title: title)
    }

    /// 首次无会话时先静默访问元宝首页尝试获取访客 Cookie，成功则连首次都不必弹出登录窗。
    func bootstrapGuestSession() async -> Bool {
        guard let url = URL(string: "https://yuanbao.tencent.com/") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 6
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        mergeResponseCookies(http, url: url)
        if let jarCookies = cfg.httpCookieStorage?.cookies(for: url) {
            let converted = Self.convert(jarCookies)
            if !converted.isEmpty {
                var map: [String: StoredCookie] = [:]
                for c in loadCookies() { map[c.name] = c }
                for c in converted { map[c.name] = c }
                save(Array(map.values))
            }
        }
        return hasSession
    }

    /// 用已保存（或临时提供）的元宝 Cookie 直接请求解析视频号，全程不打开浏览器。
    func parse(share: String, overrideCookies: [StoredCookie]? = nil) async -> ParseResult {
        let header: String?
        if let overrideCookies {
            header = Self.formatCookieHeader(overrideCookies)
        } else {
            header = cookieHeader()
        }
        guard let header, !header.isEmpty else { return .needsLogin }
        guard let apiURL = URL(string: "https://yuanbao.tencent.com/api/weixin/get_parse_result"),
              let body = try? JSONSerialization.data(withJSONObject: [
                  "type": "video_channel_url",
                  "url": share,
                  "scene": 1
              ]) else { return .failed }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: apiURL)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://yuanbao.tencent.com", forHTTPHeaderField: "Origin")
        req.setValue("https://yuanbao.tencent.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        req.setValue(header, forHTTPHeaderField: "Cookie")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse else { return .failed }

        let redirected = http.url?.host?.lowercased() != "yuanbao.tencent.com"
            || (http.url?.path != "/api/weixin/get_parse_result")
        let result = Self.parseResponse(statusCode: http.statusCode, data: data, redirected: redirected)
        if case .parsed = result {
            if let overrideCookies { save(overrideCookies) }
            mergeResponseCookies(http, url: apiURL)
        }
        return result
    }
}

/// 应用内首次登录腾讯元宝的小窗：登录成功后自动保存登录态、关闭窗口并立即开始下载，之后全程静默。
@MainActor
final class YuanbaoLoginPanel: NSObject, NSWindowDelegate {
    static let shared = YuanbaoLoginPanel()
    private var window: NSWindow?
    private var cancelHandler: (@MainActor () -> Void)?

    func present(share: String, onSuccess: @escaping @MainActor (String, String) -> Void, onCancel: @escaping @MainActor () -> Void) {
        close(notifyCancel: false)
        cancelHandler = onCancel
        let view = YuanbaoLoginView(share: share, onSuccess: { [weak self] playable, title in
            self?.close(notifyCancel: false)
            onSuccess(playable, title)
        }, onCancel: { [weak self] in
            self?.close(notifyCancel: true)
        })
        let host = NSHostingView(rootView: view)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = L("登录腾讯元宝")
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = host
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let handler = cancelHandler
        cancelHandler = nil
        window?.contentView = nil
        window = nil
        handler?()
    }

    func close(notifyCancel: Bool = false) {
        let handler = notifyCancel ? cancelHandler : nil
        cancelHandler = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        handler?()
    }
}

private struct YuanbaoLoginView: View {
    let share: String
    let onSuccess: (String, String) -> Void
    let onCancel: () -> Void
    @State private var status = L("登录一次腾讯元宝后，以后下载视频号将自动静默完成，不再弹出窗口")
    @State private var reloadCount = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield").foregroundStyle(Theme.tint)
                Text(status).font(.system(size: 13))
                Spacer()
                Button("重新加载") { reloadCount += 1 }
                Button("取消") { onCancel() }
            }
            .padding(.horizontal, 16).frame(height: 44)
            Divider()
            YuanbaoWebView(share: share, reloadCount: reloadCount, onStatus: { status = $0 }, onSuccess: onSuccess)
        }
        .frame(width: 920, height: 680)
    }
}

private struct YuanbaoWebView: NSViewRepresentable {
    let share: String
    let reloadCount: Int
    let onStatus: (String) -> Void
    let onSuccess: (String, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(share: share, onStatus: onStatus, onSuccess: onSuccess)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.uiDelegate = context.coordinator
        v.navigationDelegate = context.coordinator
        v.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        v.load(URLRequest(url: URL(string: "https://yuanbao.tencent.com/")!))
        context.coordinator.start(v)
        return v
    }

    func updateNSView(_ v: WKWebView, context: Context) {
        guard context.coordinator.reloadCount != reloadCount else { return }
        context.coordinator.reloadCount = reloadCount
        if v.url == nil {
            v.load(URLRequest(url: URL(string: "https://yuanbao.tencent.com/")!))
        } else {
            v.reload()
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        let share: String
        let onStatus: (String) -> Void
        let onSuccess: (String, String) -> Void
        var reloadCount = 0
        private var timer: Timer?
        private var finished = false
        private var probing = false
        private var lastFingerprint = ""
        private var popups: [ObjectIdentifier: NSWindow] = [:]

        init(share: String, onStatus: @escaping (String) -> Void, onSuccess: @escaping (String, String) -> Void) {
            self.share = share
            self.onStatus = onStatus
            self.onSuccess = onSuccess
        }

        func stop() {
            finished = true
            timer?.invalidate()
            timer = nil
            popups.values.forEach { $0.close() }
            popups.removeAll()
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let size = NSSize(width: windowFeatures.width?.doubleValue ?? 520, height: windowFeatures.height?.doubleValue ?? 680)
            let popup = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
            popup.uiDelegate = self
            popup.customUserAgent = webView.customUserAgent
            let w = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = L("登录腾讯元宝")
            w.isReleasedWhenClosed = false
            w.contentView = popup
            w.center()
            w.makeKeyAndOrderFront(nil)
            popups[ObjectIdentifier(popup)] = w
            return popup
        }

        func webViewDidClose(_ webView: WKWebView) {
            popups.removeValue(forKey: ObjectIdentifier(webView))?.close()
        }

        func start(_ v: WKWebView) {
            timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self, weak v] _ in
                MainActor.assumeIsolated { if let v { self?.checkCookies(v) } }
            }
        }

        private func checkCookies(_ v: WKWebView) {
            guard !finished, !probing else { return }
            v.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] all in
                MainActor.assumeIsolated {
                    guard let self, !self.finished, !self.probing else { return }
                    let stored = YuanbaoSession.convert(all)
                    guard !stored.isEmpty else { return }
                    let fp = stored.map { "\($0.name)=\($0.value)" }.sorted().joined(separator: ";")
                    guard fp != self.lastFingerprint else { return }
                    self.lastFingerprint = fp
                    self.probing = true
                    Task {
                        let result = await YuanbaoSession.shared.parse(share: self.share, overrideCookies: stored)
                        await MainActor.run {
                            self.probing = false
                            guard !self.finished else { return }
                            if case .parsed(let playable, let title) = result {
                                self.finished = true
                                self.timer?.invalidate()
                                self.popups.values.forEach { $0.close() }
                                self.popups.removeAll()
                                self.onStatus(L("登录成功，正在开始下载…"))
                                self.onSuccess(playable, title)
                            }
                        }
                    }
                }
            }
        }
    }
}
