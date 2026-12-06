import AppKit
import SwiftUI
import WebKit

/// 夸克网盘 / 阿里云盘官方网页登录窗：密码与扫码完全在官方网页内完成，闪电只读取登录后的会话令牌存本机。
@MainActor
final class CloudPanLoginWindow {
    private static var current: NSWindow?

    static func present(provider: CloudPanProvider, onDone: @escaping (Bool) -> Void) {
        current?.close()
        var finished = false
        let finish: (Bool) -> Void = { ok in
            guard !finished else { return }
            finished = true
            let win = current
            current = nil
            win?.close()
            onDone(ok)
        }
        let view = CloudPanLoginView(provider: provider, onDone: finish)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = String(format: L("登录%@"), provider.displayName)
        win.styleMask = [.titled, .closable, .resizable]
        win.setContentSize(NSSize(width: 960, height: 680))
        win.center()
        win.isReleasedWhenClosed = false
        current = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

struct CloudPanLoginView: View {
    let provider: CloudPanProvider
    var onDone: (Bool) -> Void
    @State private var status: String
    @State private var reloadCount = 0

    init(provider: CloudPanProvider, onDone: @escaping (Bool) -> Void) {
        self.provider = provider
        self.onDone = onDone
        _status = State(initialValue: String(format: L("请在下方官方页面登录%@，登录成功后会自动关联"), provider.displayName))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield").foregroundStyle(Theme.tint)
                Text(status).font(.system(size: 13))
                Spacer()
                Button(L("刷新页面")) { reloadCount += 1 }
                Button(L("取消")) { onDone(false) }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            Divider()
            CloudPanWebView(provider: provider, reloadCount: reloadCount) { label in
                status = String(format: L("已关联：%@"), label)
                onDone(true)
            }
        }
        .frame(minWidth: 820, minHeight: 580)
    }
}

private struct CloudPanWebView: NSViewRepresentable {
    let provider: CloudPanProvider
    var reloadCount: Int
    var onLoggedIn: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(provider: provider, onLoggedIn: onLoggedIn)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.uiDelegate = context.coordinator
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        webView.load(URLRequest(url: provider.loginURL))
        context.coordinator.startPolling(webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.reloadCount != reloadCount else { return }
        context.coordinator.reloadCount = reloadCount
        webView.load(URLRequest(url: provider.loginURL))
    }

    @MainActor
    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        let provider: CloudPanProvider
        let onLoggedIn: (String) -> Void
        var reloadCount = 0
        nonisolated(unsafe) private var timer: Timer?
        private var completed = false

        init(provider: CloudPanProvider, onLoggedIn: @escaping (String) -> Void) {
            self.provider = provider
            self.onLoggedIn = onLoggedIn
        }

        deinit { timer?.invalidate() }

        func startPolling(_ webView: WKWebView) {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self, weak webView] _ in
                MainActor.assumeIsolated {
                    guard let self, let webView, !self.completed else { return }
                    self.poll(webView)
                }
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        private func poll(_ webView: WKWebView) {
            switch provider {
            case .quark:
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                    Task { @MainActor [weak self] in
                        guard let self, !self.completed else { return }
                        let quarkCookies = cookies.filter { $0.domain.lowercased().contains("quark.cn") }
                        // __pus 是夸克网盘登录后的核心凭证 Cookie
                        guard quarkCookies.contains(where: { $0.name == "__pus" && !$0.value.isEmpty }) else { return }
                        let header = quarkCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                        self.completed = true
                        self.timer?.invalidate()
                        CloudPanManager.shared.saveQuarkSession(cookie: header, nickname: L("夸克账号"))
                        self.onLoggedIn(L("夸克账号"))
                    }
                }
            case .alipan:
                webView.evaluateJavaScript("localStorage.getItem('token')") { [weak self] raw, _ in
                    Task { @MainActor [weak self] in
                        guard let self, !self.completed,
                              let str = raw as? String,
                              let data = str.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let access = obj["access_token"] as? String, !access.isEmpty else { return }
                        let refresh = (obj["refresh_token"] as? String) ?? ""
                        let nick = (obj["nick_name"] as? String) ?? (obj["user_name"] as? String) ?? L("阿里云盘账号")
                        let driveId = obj["default_drive_id"] as? String
                        self.completed = true
                        self.timer?.invalidate()
                        CloudPanManager.shared.saveAlipanSession(
                            accessToken: access, refreshToken: refresh, nickname: nick, defaultDriveId: driveId
                        )
                        self.onLoggedIn(nick)
                    }
                }
            }
        }
    }
}
