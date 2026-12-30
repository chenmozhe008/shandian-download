import Foundation
import Network

/// 本机网关 127.0.0.1:6800（只监听本机），让浏览器里的下载也走 App 的规则（存哪、只选正片、片名整理）：
/// - POST /jsonrpc：兼容 Aria2 RPC（LinkSwift 推网盘直链用，aria2.addUri / getVersion），密钥＝内核 token
/// - POST /extension/add：自带的浏览器扩展（`browser-extension/`）交下载用，只认该扩展的 Origin，不用密钥
/// - /api/v1/*：代理 Gopeed 浏览器扩展；新建任务改走 App 的添加流程，其余请求原样转给内核
final class Gateway: @unchecked Sendable {
    static let port: UInt16 = 6800
    /// 本地开发版与浏览器商店扩展的 ID，均为精确匹配。
    static let extensionOrigin = "chrome-extension://pggchniffhkcgigajlapkboikmgdipel"
    static let edgeStoreOrigin = "chrome-extension://onnpjcddpnfmaahjjdcibcofebfgopei"
    static let chromeStoreOrigin = "chrome-extension://achpnnoffkoeomkmofbcjpnmifaeanjg"
    static let storeOrigins: Set<String> = [edgeStoreOrigin, chromeStoreOrigin]
    static let allowedExtensionOrigins: Set<String> = storeOrigins.union([extensionOrigin])
    static func allowsExtensionOrigin(_ origin: String?) -> Bool {
        guard let origin else { return false }
        return allowedExtensionOrigins.contains(origin)
    }
    static func allowsExtensionRequest(origin: String?, method: String, path: String) -> Bool {
        guard allowsExtensionOrigin(origin) else { return false }
        if let origin, storeOrigins.contains(origin) {
            return method == "POST" && (path == "/extension/ping" || path == "/extension/add")
        }
        return true
    }
    static func isCompletedExtensionUse(origin: String?, method: String, path: String, status: Int) -> Bool {
        origin == extensionOrigin && method == "POST" && status == 200 &&
            ["/extension/add", "/extension/batch", "/extension/zip", "/extension/wechat", "/extension/feishu-media/download"].contains(path)
    }
    static func validStorePayload(_ obj: [String: Any]) -> Bool {
        guard Set(obj.keys) == ["url"], let raw = obj["url"] as? String, raw.utf8.count <= 8192,
              let parts = URLComponents(string: raw), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host != nil, parts.user == nil, parts.password == nil,
              // 普通文件和网页上的种子链接（商店版 0.2.0 接管点种子）；磁力、视频站等仍只给完整版
              [.http, .torrentFile].contains(LinkKind.of(raw)) else { return false }
        return true
    }
    // Only automatic browser handoffs carry this receipt. Keeping it on the
    // main actor makes retries atomic with dispatch to the download store.
    private let browserHandoffEpoch = UUID().uuidString
    private struct BrowserHandoffReceipt {
        let url: String
        let time: Date
        var ownerID: String?
        var terminalState: String?
    }
    @MainActor private var browserHandoffReceipts: [UUID: BrowserHandoffReceipt] = [:]

    private var listener: NWListener?
    private weak var store: DownloadStore?
    private let token: String
    private let handoffReady: @MainActor () -> Bool
    private let handoffConflict: @MainActor (String) -> Bool
    private let handoffDispatch: @MainActor (String, [String: String], String?, Bool, Int64?) -> Void

    @MainActor convenience init(store: DownloadStore) {
        self.init(store: store, token: store.engineToken,
                  handoffReady: { [weak store] in store?.engineState == .running },
                  handoffConflict: { [weak store] url in
                      NewTaskPanels.shared.handoffState(for: url) == "pending"
                          || store?.existingLinks(in: [url]).isEmpty == false
                  },
                  handoffDispatch: { [weak store] url, headers, name, forceVideo, knownSize in
                      NewTaskPanels.shared.resetHandoffCancellation(for: url)
                      store?.add(link: url, headers: headers, name: name, forceVideo: forceVideo, knownSize: knownSize)
                      store?.section = .active
                  })
    }

    @MainActor init(store: DownloadStore?, token: String,
                    handoffReady: @escaping @MainActor () -> Bool,
                    handoffConflict: @escaping @MainActor (String) -> Bool = { _ in false },
                    handoffDispatch: @escaping @MainActor (String, [String: String], String?, Bool, Int64?) -> Void) {
        self.store = store
        self.token = token
        self.handoffReady = handoffReady
        self.handoffConflict = handoffConflict
        self.handoffDispatch = handoffDispatch
    }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: .global())
        listener = l
    }

    // MARK: 极简 HTTP：读完头和 Content-Length 指定的正文，回一个 JSON

    private func serve(_ c: NWConnection) {
        c.start(queue: .global())
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Request(buf) {
                Task {
                    let (status, body) = await self.handle(req)
                    self.reply(c, status: status, body: body, html: status == 200 && req.path == WeChatHandoff.pagePath)
                }
            } else if done || err != nil || buf.count > 8 << 20 {
                c.cancel()
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private func reply(_ c: NWConnection, status: Int, body: Data, html: Bool) {
        let contentType = html ? "text/html; charset=utf-8" : "application/json"
        let headers = html
            ? "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
            : "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n"
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
            + headers + "Connection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    struct Request {
        var method: String, path: String, headers: [String: String], body: Data
        init?(_ data: Data) {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)),
                  let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { return nil }
            var h: [String: String] = [:]
            for l in lines.dropFirst() {
                if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            let len = Int(h["content-length"] ?? "0") ?? 0
            let body = data[end.upperBound...]
            guard body.count >= len else { return nil }
            method = String(first[0]); path = String(first[1]); headers = h; self.body = Data(body.prefix(len))
        }
    }

    private func json(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8) }

    func handle(_ r: Request) async -> (Int, Data) {
        if r.path == "/mcp/subtitles" {
            guard r.method == "POST", r.headers["host"] == "127.0.0.1:\(Self.port)",
                  r.headers["origin"] == nil, r.headers["sec-fetch-site"] == nil,
                  !token.isEmpty, r.headers["x-api-token"] == token else {
                return (403, json(["error": "需要闪电本机 MCP 的授权连接。"]))
            }
            guard r.body.count <= 16_384, let request = try? JSONDecoder().decode(MCPSubtitleRequest.self, from: r.body),
                  let store else {
                return (400, json(["error": "闪电未就绪或字幕请求格式不正确。"]))
            }
            let response = await store.handleMCPSubtitles(request)
            return (200, (try? JSONEncoder().encode(response)) ?? Data("{}".utf8))
        }
        if r.method == "OPTIONS" { return (200, Data()) }
        if r.method == "GET", r.path == WeChatHandoff.pagePath, r.headers["host"] == "127.0.0.1:\(Self.port)" {
            let status = L("正在连接闪电完整版扩展。如果页面没有变化，请确认扩展已启用或重新加载扩展。")
            return (200, Data("""
                <!doctype html><meta charset="utf-8"><title>Shandian</title>
                <main><p id="channel-status" role="status">\(status)</p><button id="channel-retry" hidden></button></main>
                """.utf8))
        }
        if r.path.hasPrefix("/jsonrpc") { return (200, await aria2(r.body)) }
        if r.path.hasPrefix("/extension/") {
            let response = await fromExtension(r)
            if Self.isCompletedExtensionUse(origin: r.headers["origin"], method: r.method, path: r.path, status: response.0),
               let body = try? JSONSerialization.jsonObject(with: response.1) as? [String: Any], body["ok"] as? Bool == true {
                let browser = r.headers["user-agent"]?.contains("Edg/") == true ? "Edge" : "Chrome"
                await MainActor.run { store?.suggestSecondaryBrowserReload(for: browser) }
            }
            return response
        }
        if r.path.hasPrefix("/api/v1/") { return await gopeed(r) }
        return (404, json(["error": "not found"]))
    }

    // MARK: Aria2 RPC

    private func aria2(_ body: Data) async -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: body) else { return json(["jsonrpc": "2.0", "error": ["code": -32700, "message": "Parse error"]]) }
        if let batch = obj as? [[String: Any]] {
            var out: [[String: Any]] = []
            for call in batch { out.append(await aria2Call(call)) }
            return json(out)
        }
        return json(await aria2Call(obj as? [String: Any] ?? [:]))
    }

    private func aria2Call(_ call: [String: Any]) async -> [String: Any] {
        let id = call["id"] ?? NSNull()
        var params = call["params"] as? [Any] ?? []
        func fail(_ code: Int, _ msg: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": msg]] }
        if let first = params.first as? String, first.hasPrefix("token:") {
            guard first.dropFirst(6) == token else { return fail(1, "Unauthorized") }
            params.removeFirst()
        } else { return fail(1, "Unauthorized") }
        switch call["method"] as? String ?? "" {
        case "aria2.getVersion":
            return ["jsonrpc": "2.0", "id": id, "result": ["version": "1.37.0", "enabledFeatures": ["Shandian"]]]
        case "aria2.addUri":
            let uris = params.first as? [String] ?? []
            let opts = params.count > 1 ? params[1] as? [String: Any] ?? [:] : [:]
            guard let url = uris.first else { return fail(1, "No URI") }
            if LinkKind.douyinBrowserURL(url) != nil { return fail(1, await DownloadStore.douyinBrowserHelp) }
            var headers: [String: String] = [:]
            for line in opts["header"] as? [String] ?? [] {
                if let i = line.firstIndex(of: ":") { headers[String(line[..<i])] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            let name = opts["out"] as? String
            await MainActor.run { store?.add(link: url, headers: headers, name: name); store?.section = .active }
            return ["jsonrpc": "2.0", "id": id, "result": String(format: "%016llx", UInt64.random(in: 0...UInt64.max))]
        case "aria2.tellActive", "aria2.tellWaiting", "aria2.tellStopped":
            return ["jsonrpc": "2.0", "id": id, "result": []]
        default:
            return fail(1, "Method not supported")
        }
    }

    // MARK: 自带扩展

    private func fromExtension(_ r: Request) async -> (Int, Data) {
        guard Self.allowsExtensionRequest(origin: r.headers["origin"], method: r.method, path: r.path) else { return (403, json(["ok": false])) }
        let browser = r.headers["user-agent"]?.contains("Edg/") == true ? "Edge" : "Chrome"
        let fromStore = r.headers["origin"].map { Self.storeOrigins.contains($0) } ?? false
        let pingVersion = r.path.hasPrefix("/extension/ping")
            ? ((try? JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["version"] as? String)
            : nil
        await MainActor.run {
            if store != nil { BrowserExtension.markConnected(browser, store: fromStore, version: pingVersion) }
        }
        if r.path.hasPrefix("/extension/pikpak"), r.method == "POST",
           let o = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any],
           let key = o["key"] as? String, let c = o["c"] as? [String: Any],
           let at = c["access_token"] as? String, let rt = c["refresh_token"] as? String {
            // 浏览器里登录着的 PikPak：键名 credentials_<client_id>[@<sub>]
            let client = String(key.dropFirst("credentials_".count).split(separator: "@").first ?? "")
            var device = o["device"] as? String ?? ""
            device = device.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let name = (c["username"] as? String) ?? (c["email"] as? String) ?? L("PikPak 账号")
            do {
                try await PikPak.shared.adoptWebSession(clientID: client.isEmpty ? PikPak.web.clientID : client, deviceID: device,
                                                        accessToken: at, refreshToken: rt, userID: c["sub"] as? String ?? "", name: name)
                await MainActor.run { NotificationCenter.default.post(name: PikPak.loginChanged, object: nil) }
                return (200, json(["ok": true]))
            } catch { return (500, json(["ok": false])) }
        }
        if r.path.hasPrefix("/extension/ping") {
            // ready：内核已就绪。扩展拉起 App 后等到它为 true 再交任务，否则任务要排队等内核启动
            let ready = await MainActor.run { handoffReady() }
            return (200, json(["ok": true, "version": BrowserExtension.bundledVersion, "ready": ready, "browserHandoffVersion": 1, "browserHandoffEpoch": browserHandoffEpoch, "youtubeLoginAssist": Prefs.youtubeLoginAssist]))
        }
        guard r.method == "POST", let obj = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any] else { return (400, json(["ok": false])) }
        if let origin = r.headers["origin"], Self.storeOrigins.contains(origin), !Self.validStorePayload(obj) { return (400, json(["ok": false])) }
        if r.path == "/extension/feishu-media" || r.path == "/extension/feishu-media/download" {
            guard let raw = obj["url"] as? String, raw.utf8.count <= 8192,
                  let url = FeishuMedia.documentURL(raw) else { return (400, json(["ok": false])) }
            guard let executable = FeishuMedia.executable else { return (200, json(["ok": false, "setup": true])) }
            if r.path == "/extension/feishu-media/download" {
                guard let ids = obj["ids"] as? [String], !ids.isEmpty, ids.count <= 10_000,
                      ids.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } })
                else { return (400, json(["ok": false])) }
                let selected = Set(ids)
                guard selected.count == ids.count else { return (400, json(["ok": false])) }
                let accepted = await MainActor.run {
                    store?.downloadFeishuMedia(url, executable: executable, selectedIDs: selected)
                }
                return (200, json(["ok": accepted == true, "busy": accepted == false]))
            }
            let document = await Task.detached {
                try? FeishuMedia.list(url, executable: executable)
            }.value
            guard let document else { return (200, json(["ok": false])) }
            let items = document.files.map { file -> [String: Any] in
                var item: [String: Any] = ["id": file.selectionID, "name": file.name]
                if let size = file.size { item["size"] = size }
                return item
            }
            return (200, json(["ok": true, "title": document.title, "items": items]))
        }
        if r.path == "/extension/wechat-handoff" {
            guard let raw = obj["ticket"] as? String, let ticket = UUID(uuidString: raw),
                  let action = obj["action"] as? String else { return (400, json(["ok": false])) }
            switch action {
            case "claim":
                guard let share = await MainActor.run(body: { store?.claimWeChatHandoff(ticket) }) else {
                    return (409, json(["ok": false]))
                }
                return (200, json(["ok": true, "share": share]))
            case "login", "retry":
                let accepted = await MainActor.run { store?.retryWeChatHandoff(ticket, needsLogin: action == "login") == true }
                return (accepted ? 200 : 409, json(["ok": accepted]))
            default: return (400, json(["ok": false]))
            }
        }
        if r.path == "/extension/wechat" {
            guard let raw = obj["share"] as? String, raw.utf8.count <= 8192,
                  let share = WeChatHandoff.canonicalShare(raw),
                  let playable = obj["playable"] as? String, playable.utf8.count <= 16384,
                  let url = URL(string: playable), WeChatChannels.trusted(url, exact: "channels.weixin.qq.com") else { return (400, json(["ok": false])) }
            let title = String((obj["title"] as? String ?? L("微信视频号")).prefix(100))
            if let raw = obj["ticket"] {
                guard let raw = raw as? String, let ticket = UUID(uuidString: raw) else { return (400, json(["ok": false])) }
                let accepted = await MainActor.run { store?.acceptWeChatHandoff(ticket, share: share, playable: playable, title: title) == true }
                return (accepted ? 200 : 409, json(["ok": accepted]))
            }
            await MainActor.run { store?.startWeChat(share: share, playable: playable, title: title); store?.section = .active }
            return (200, json(["ok": true]))
        }
        if r.path == "/extension/zip" {
            guard let rawItems = obj["items"] as? [[String: Any]], rawItems.count >= 2, rawItems.count <= 100 else { return (400, json(["ok": false])) }
            var entries: [ArchiveDownloads.Entry] = []
            for item in rawItems {
                guard let rawUrl = item["url"] as? String, rawUrl.utf8.count <= 8192,
                      let url = URL(string: rawUrl), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { continue }
                let name = String((item["name"] as? String ?? url.lastPathComponent).prefix(120))
                let headers = item["headers"] as? [String: String] ?? [:]
                let expectedBytes = (item["expectedBytes"] as? Int64).flatMap { $0 > 0 ? $0 : nil }
                entries.append(ArchiveDownloads.Entry(url: url, name: name, headers: headers, expectedBytes: expectedBytes))
            }
            guard entries.count == rawItems.count else { return (400, json(["ok": false])) }
            let rawArchive = String((obj["archiveName"] as? String ?? L("音频合集")).prefix(100))
            await MainActor.run { store?.startZipBundle(archiveName: rawArchive, entries: entries) }
            return (200, json(["ok": true]))
        }
        if r.path == "/extension/batch" || r.path == "/extension/known" {
            guard let links = obj["urls"] as? [String], !links.isEmpty, links.count <= 100,
                  links.allSatisfy({ $0.utf8.count <= 8192 && LinkKind.of($0) != nil }) else { return (400, json(["ok": false])) }
            guard await MainActor.run(body: { store?.engineState == .running }) else { return (503, json(["ok": false])) }
            if r.path == "/extension/known" {
                let known = await MainActor.run { store?.existingLinks(in: links) ?? [] }
                return (200, json(["ok": true, "known": known]))
            }
            let referer = (obj["referrer"] as? String).flatMap { URL(string: $0) }
            let headers: [String: String]
            if let referer, ["http", "https"].contains(referer.scheme?.lowercased() ?? ""), referer.host != nil {
                headers = ["Referer": referer.absoluteString]
            } else { headers = [:] }
            await MainActor.run { store?.request(links, headers: headers); store?.section = .active }
            return (200, json(["ok": true]))
        }
        guard let url = obj["url"] as? String, LinkKind.of(url) != nil else { return (400, json(["ok": false])) }
        let handoffID: UUID?
        if let raw = obj["browserHandoffId"] {
            guard !fromStore, (r.path == "/extension/add" || r.path == "/extension/status"),
                  let text = raw as? String, let id = UUID(uuidString: text) else { return (400, json(["ok": false])) }
            handoffID = id
        } else { handoffID = nil }
        if handoffID != nil, let epoch = obj["browserHandoffEpoch"] as? String, epoch != browserHandoffEpoch {
            // A restarted App cannot attest to any prior process's receipts.
            if r.path == "/extension/status" { return (200, json(["ok": true, "state": "unknown"])) }
            return (409, json(["ok": false]))
        }
        if r.path.hasPrefix("/extension/status") {
            // 扩展接管的下载交过来后会来问几次：失败了就由 App 移除、扩展交回浏览器重下
            let state = await MainActor.run {
                if let handoffID {
                    guard var receipt = browserHandoffReceipts[handoffID], receipt.url == url else { return "notAccepted" }
                    if let terminal = receipt.terminalState { return terminal }
                    // Never act on an unrelated old or replacement row. Legacy URL-only calls retain their behavior.
                    if receipt.ownerID == nil, let state = NewTaskPanels.shared.handoffState(for: url) {
                        if state == "cancelled" {
                            receipt.terminalState = state
                            browserHandoffReceipts[handoffID] = receipt
                        }
                        return state
                    }
                    guard let store else { return "none" }
                    let matching = store.items.filter { $0.linkKey == DownloadStore.linkKey(url) }
                    guard matching.count == 1, let item = matching.first,
                          receipt.ownerID == nil || receipt.ownerID == item.id else { return "unknown" }
                    if case .pending = item.source { return "waiting" }
                    receipt.ownerID = item.id
                    let state = store.handBackIfFailed(link: url)
                    if state == "failed" || state == "done" { receipt.terminalState = state }
                    browserHandoffReceipts[handoffID] = receipt
                    return state
                }
                if let state = NewTaskPanels.shared.handoffState(for: url) { return state }
                return store?.handBackIfFailed(link: url) ?? "none"
            }
            return (200, json(["ok": true, "state": state]))
        }
        if LinkKind.douyinBrowserURL(url) != nil {
            return (422, json(["ok": false, "reason": "browser_required"]))
        }
        let headers = obj["headers"] as? [String: String] ?? [:]
        if let cookies = obj["cookies"] as? [[String: Any]] { SiteCookies.save(cookies, for: url) }   // 抖音、小红书的登录信息
        let forceVideo = obj["mediaType"] as? String == "stream" && ["http", "https"].contains(URL(string: url)?.scheme?.lowercased() ?? "")
        if let origin = r.headers["origin"], Self.storeOrigins.contains(origin) {
            let accepted = await MainActor.run { () -> Bool in
                guard let store, store.engineState == .running else { return false }
                store.add(link: url, headers: [:], name: nil)
                store.section = .active
                return true
            }
            return accepted ? (200, json(["ok": true])) : (503, json(["ok": false]))
        }
        let knownSize: Int64? = (obj["size"] as? Int64)
            ?? (obj["size"] as? Int).map(Int64.init)
            ?? (obj["totalBytes"] as? Int64)
            ?? (obj["totalBytes"] as? Int).map(Int64.init)
        let code = await MainActor.run { () -> Int in
            if let handoffID {
                if let prior = browserHandoffReceipts[handoffID] { return prior.url == url ? 200 : 409 }
                guard handoffReady() else { return 503 }
                browserHandoffReceipts = browserHandoffReceipts.filter { Date().timeIntervalSince($0.value.time) < 21_600 }
                guard browserHandoffReceipts.count < 1024 else { return 503 }
                let key = DownloadStore.linkKey(url)
                guard !handoffConflict(url), !browserHandoffReceipts.values.contains(where: {
                    $0.terminalState == nil && DownloadStore.linkKey($0.url) == key
                }) else { return 409 }
                browserHandoffReceipts[handoffID] = BrowserHandoffReceipt(url: url, time: Date())
            }
            handoffDispatch(url, headers, Self.sanitizedExtensionFilename(obj["name"] as? String), forceVideo, knownSize)
            return 200
        }
        return (code, json(["ok": code == 200]))
    }

    /// 浏览器扩展在 downloads.onCreated 时可能还未解析到 Content-Disposition，
    /// 会把重定向前的路径末段（如 darwin-arm64）当成文件名传过来；无扩展名或临时后缀时交由内核按响应头命名。
    static func sanitizedExtensionFilename(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let leaf = (trimmed as NSString).lastPathComponent
        let ext = (leaf as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !["crdownload", "part", "tmp"].contains(ext) else { return nil }
        return leaf
    }

    // MARK: Gopeed 扩展

    private func gopeed(_ r: Request) async -> (Int, Data) {
        guard r.headers["x-api-token"] == token else { return (401, json(["code": 1, "msg": "unauthorized"])) }
        let path = r.path.components(separatedBy: "?")[0]
        if r.method == "POST", path == "/api/v1/tasks",
           let obj = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any],
           let req = obj["req"] as? [String: Any], let url = req["url"] as? String, LinkKind.of(url) != nil {
            if LinkKind.douyinBrowserURL(url) != nil {
                return (422, json(["code": 1, "msg": await DownloadStore.douyinBrowserHelp]))
            }
            let headers = ((req["extra"] as? [String: Any])?["header"] as? [String: String]) ?? [:]
            let name = (obj["opts"] as? [String: Any])?["name"] as? String
            await MainActor.run { store?.add(link: url, headers: headers, name: name); store?.section = .active }
            return (200, json(["code": 0, "msg": "", "data": "shandian-" + UUID().uuidString]))
        }
        guard let store else { return (502, Data()) }
        return await store.forwardToEngine(method: r.method, path: r.path, body: r.body)
    }
}
