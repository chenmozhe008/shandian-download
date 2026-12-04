import AppKit

/// 桌面端只在用户提交下载后登记票据。交接页地址只带一次性票据，分享链接通过完整版扩展的网关读取。
@MainActor
final class WeChatHandoff {
    nonisolated static let pagePath = "/wechat-channel"

    private enum Phase { case waiting, parsing, retry }
    private struct Request {
        let share: String
        var phase: Phase
        var expires: Date
    }
    private var requests: [UUID: Request] = [:]

    nonisolated static func canonicalShare(_ raw: String) -> String? {
        guard LinkKind.isWeChatChannelShare(raw),
              let url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.user == nil, url.password == nil, url.port == nil,
              let id = url.path.split(separator: "/").last,
              id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return nil }
        return "https://weixin.qq.com/sph/" + id
    }

    func prepare(share: String, now: Date = .now) -> UUID? {
        requests = requests.filter { $0.value.expires > now }
        if let pending = requests.first(where: { $0.value.share == share }) {
            guard pending.value.phase == .retry else { return nil }
            requests.removeValue(forKey: pending.key)
        }
        let ticket = UUID()
        requests[ticket] = Request(share: share, phase: .waiting, expires: now.addingTimeInterval(18))
        return ticket
    }

    func claim(_ ticket: UUID, now: Date = .now) -> String? {
        guard var request = requests[ticket], request.expires > now, request.phase != .parsing else { return nil }
        request.phase = .parsing
        request.expires = now.addingTimeInterval(35)
        requests[ticket] = request
        return request.share
    }

    func allowRetry(_ ticket: UUID, now: Date = .now) -> String? {
        guard var request = requests[ticket], request.expires > now, request.phase == .parsing else { return nil }
        request.phase = .retry
        request.expires = now.addingTimeInterval(15 * 60)
        requests[ticket] = request
        return request.share
    }

    func complete(_ ticket: UUID, share: String, now: Date = .now) -> Bool {
        guard let request = requests[ticket], request.expires > now, request.phase == .parsing,
              request.share == share else { return false }
        requests.removeValue(forKey: ticket)
        return true
    }

    func abandonWaiting(_ ticket: UUID) -> String? {
        guard requests[ticket]?.phase == .waiting else { return nil }
        return requests.removeValue(forKey: ticket)?.share
    }

    func expiredParsing(_ ticket: UUID, now: Date = .now) -> String? {
        guard let request = requests[ticket], request.phase == .parsing, request.expires <= now else { return nil }
        return requests.removeValue(forKey: ticket)?.share
    }

    nonisolated static func preferredBrowserOrder(
        frontBundleID: String?,
        defaultBundleID: String?,
        runningBundleIDs: Set<String>,
        seen: [String: Date]
    ) -> [(name: String, bundleID: String)] {
        let browsers: [(name: String, bundleID: String)] = [
            ("Edge", "com.microsoft.edgemac"),
            ("Chrome", "com.google.Chrome"),
        ]
        return browsers.sorted { a, b in
            let aFront = a.bundleID == frontBundleID
            let bFront = b.bundleID == frontBundleID
            if aFront != bFront { return aFront }

            let aDefault = a.bundleID == defaultBundleID
            let bDefault = b.bundleID == defaultBundleID
            if aDefault != bDefault { return aDefault }

            let aRunning = runningBundleIDs.contains(a.bundleID)
            let bRunning = runningBundleIDs.contains(b.bundleID)
            if aRunning != bRunning { return aRunning }

            return (seen[a.name + ".full"] ?? .distantPast) > (seen[b.name + ".full"] ?? .distantPast)
        }
    }

    static func open(_ ticket: UUID, completion: @escaping @MainActor (Bool) -> Void) {
        let workspace = NSWorkspace.shared
        let seen = UserDefaults.standard.dictionary(forKey: BrowserExtension.seenKey) as? [String: Date] ?? [:]
        let front = workspace.frontmostApplication?.bundleIdentifier
        let defaultBrowserURL = URL(string: "https://example.com").flatMap { workspace.urlForApplication(toOpen: $0) }
        let defaultBundleID = defaultBrowserURL.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let runningBundleIDs = Set(workspace.runningApplications.compactMap(\.bundleIdentifier))
        let ordered = preferredBrowserOrder(
            frontBundleID: front,
            defaultBundleID: defaultBundleID,
            runningBundleIDs: runningBundleIDs,
            seen: seen
        )
        guard let browser = ordered.lazy.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0.bundleID) }).first,
              let url = URL(string: "http://127.0.0.1:\(Gateway.port)\(pagePath)#\(ticket.uuidString.lowercased())") else {
            completion(false)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        workspace.open([url], withApplicationAt: browser, configuration: config) { _, error in
            Task { @MainActor in completion(error == nil) }
        }
    }
}
