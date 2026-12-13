import CryptoKit
import Foundation

/// 下载内核（Gopeed headless）的位置与鉴权。内核和任务库都放在本机 App 支持目录。
enum EngineConfig {
    static let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShandianDownload")
    /// 内核放本机（10-28 用户同意从移动硬盘挪过来）：退出 App 时内核不关，放硬盘上会让硬盘推不出
    static var engineDir: URL { supportDir.appendingPathComponent("engine") }
    static var binary: URL { engineDir.appendingPathComponent("gopeed") }
    static var configFile: URL { supportDir.appendingPathComponent("engine.json") }

    struct Stored: Codable { var token: String; var port: Int }

    /// 读 token；没有就生成一份（第一次运行）
    static func load() -> Stored {
        if let data = try? Data(contentsOf: configFile),
           let s = try? JSONDecoder().decode(Stored.self, from: data) { return s }
        let s = Stored(token: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), port: 9999)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(s) {
            try? PrivateFile.write(data, to: configFile)
        }
        return s
    }
}

// MARK: - 内核返回的数据

struct EngineTask: Decodable {
    struct Meta: Decodable {
        struct Req: Decodable { var url: String }
        struct File: Decodable { var name: String; var path: String?; var size: Int64 }
        struct Res: Decodable { var name: String?; var size: Int64?; var files: [File]?; var hash: String? }
        struct Opts: Decodable { var name: String?; var path: String?; var selectFiles: [Int]? }
        var req: Req
        var res: Res?
        var opts: Opts?
    }
    struct Progress: Decodable { var speed: Int64; var downloaded: Int64 }
    var id: String
    var `protocol`: String?
    var name: String?
    var status: String
    var meta: Meta
    var progress: Progress
    var createdAt: String?
    var updatedAt: String?
    var shandianVerification: String? // 内核实际校验状态
    var shandianError: String?   // 内核补丁：最近一次失败的原因

    /// 失败原因翻译成人话（内核原话如 http request fail, code:429 / connection 2 failed: retries=3, status=403）
    /// 根本没连上服务器（不是服务器拒绝）
    var isConnectionFailure: Bool {
        let e = (shandianError ?? "").lowercased()
        return ["no such host", "timeout", "deadline exceeded", "connection refused", "connection reset", "eof"].contains { e.contains($0) }
    }

    var failureText: String {
        let e = (shandianError ?? "").lowercased()
        let code = e.range(of: #"(code:|status=)\s*([0-9]{3})"#, options: .regularExpression)
            .flatMap { Int(e[$0].filter(\.isNumber)) }
        switch code {
        case 429?: return L("服务器限制了下载频率，请稍后重试")
        case 401?: return L("服务器要求登录，请登录后重新获取下载链接")
        case 403?: return L("服务器拒绝下载（链接可能已过期，或需要登录）")
        case 404?, 410?: return L("文件不存在或链接已失效")
        case let c? where c >= 500: return String(localized: "服务器出错（\(c)），过一会儿再试")
        case let c?: return String(localized: "服务器返回错误（\(c)）")
        case nil: break
        }
        if e.contains("no space left") { return L("磁盘空间不足，请清理空间或更换保存位置后重试") }
        if e.contains("no such host") { return L("找不到服务器，请检查链接和网络连接") }
        if e.contains("timeout") || e.contains("deadline exceeded") { return L("连接服务器超时，请检查网络后重试") }
        if e.contains("connection refused") || e.contains("connection reset") || e.contains("eof") { return L("服务器连接中断，请检查网络后重试") }
        if e.contains("permission denied") || e.contains("operation not permitted") { return L("无法写入保存位置，请检查权限或更换保存位置") }
        return L("下载出错，请检查网络和链接后重试")
    }
}

struct ResolvedResource {
    var name: String
    var files: [EngineTask.Meta.File]
}

enum EngineError: LocalizedError {
    case server(String)
    var errorDescription: String? { if case .server(let m) = self { return m }; return nil }
}

// MARK: - REST 客户端

final class EngineClient: @unchecked Sendable {
    private let base: URL
    private let token: String
    private let session: URLSession

    init(stored: EngineConfig.Stored) {
        base = URL(string: "http://127.0.0.1:\(stored.port)/api/v1/")!
        token = stored.token
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]  // 本机接口，绕开系统代理
        cfg.timeoutIntervalForRequest = 15
        session = URLSession(configuration: cfg)
    }

    private struct Envelope<T: Decodable>: Decodable { var code: Int; var msg: String; var data: T? }

    private func call<T: Decodable>(_ method: String, _ path: String, body: Any? = nil, timeout: TimeInterval = 15) async throws -> T? {
        var req = URLRequest(url: URL(string: path, relativeTo: base)!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue(token, forHTTPHeaderField: "X-Api-Token")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await session.data(for: req)
        let env = try JSONDecoder().decode(Envelope<T>.self, from: data)
        guard env.code == 0 else { throw EngineError.server(env.msg) }
        return env.data
    }

    func isAlive() async -> Bool {
        struct Info: Decodable { var version: String? }
        return ((try? await call("GET", "info") as Info?) ?? nil) != nil
    }

    func tasks() async throws -> [EngineTask] { try await call("GET", "tasks") ?? [] }

    /// 交接需要明确的列表；缺失 data 不能当成没有旧任务。
    func handoffSnapshot() async throws -> [EngineTask] {
        guard let tasks: [EngineTask] = try await call("GET", "tasks") else { throw EngineHandoff.Failure.incomplete }
        return tasks
    }

    /// 解析链接拿文件列表（磁力要先从网络拿到种子信息，可能要等一会）。
    /// 直链带上和真正下载时一样的代理、浏览器请求头，否则要登录 / 防盗链 / 境外的链接在这一步就失败；
    /// 直链用 probe=1（内核补丁）：只要名字和大小，不在后台把整个文件预下载一遍
    func resolve(url: String, headers: [String: String] = [:]) async throws -> ResolvedResource {
        struct R: Decodable { struct Res: Decodable { var name: String?; var files: [EngineTask.Meta.File]? }; var res: Res }
        var req: [String: Any] = ["url": url]
        let http = url.lowercased().hasPrefix("http")
        if http { req["proxy"] = LocalProxy.engineRequest(for: url) }
        if !headers.isEmpty { req["extra"] = ["header": headers] }
        guard let r: R = try await call("POST", http ? "resolve?probe=1" : "resolve", body: ["req": req], timeout: 300) else {
            throw EngineError.server(L("解析失败"))
        }
        return ResolvedResource(name: r.res.name ?? "", files: r.res.files ?? [])
    }

    /// 新建任务。注意参数名是 opts（写成 opt 不报错但设置不生效）
    /// verifyExisting：目录里已有下好的数据（从迅雷收回）时，让内核先校验磁盘上的块再下，
    /// 不然它只信自己记的完成记录、把整份重新下一遍（内核补丁 opts.extra.shandianVerifyExisting）
    @discardableResult
    func create(url: String, directory: String, selectFiles: [Int]? = nil, headers: [String: String] = [:], name: String? = nil, verifyExisting: Bool = false) async throws -> String {
        var opts: [String: Any] = ["path": directory]
        if let selectFiles { opts["selectFiles"] = selectFiles }
        if let name, !name.isEmpty { opts["name"] = name }
        if verifyExisting { opts["extra"] = ["shandianVerifyExisting": true] }
        var req: [String: Any] = ["url": url]
        // 磁力 / 种子不设：内核全局代理已关，BT 直连；国内加速站也不走系统代理
        if url.lowercased().hasPrefix("http") {
            req["proxy"] = GitHubMirror.split(url) != nil ? ["enable": false] : LocalProxy.engineRequest(for: url)
        }
        if !headers.isEmpty { req["extra"] = ["header": headers] }  // 网盘直链要带浏览器的 Cookie、UA、Referer
        let id: String? = try await call("POST", "tasks", body: ["req": req, "opts": opts])
        return try Self.validateTaskID(id)
    }

    static func validateTaskID(_ id: String?) throws -> String {
        guard let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EngineError.server(L("下载引擎未返回任务编号，请检查任务列表后重试"))
        }
        return id
    }

    /// 原样转发给内核（网关代理 Gopeed 浏览器扩展的其它请求用）
    func forward(method: String, path: String, body: Data?) async -> (Int, Data) {
        var req = URLRequest(url: URL(string: path, relativeTo: base)!)  // path 以 / 开头，按主机根路径解析
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: "X-Api-Token")
        if let body, !body.isEmpty { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        guard let (data, resp) = try? await session.data(for: req) else { return (502, Data()) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 502, data)
    }

    func pause(_ id: String) async throws { let _: String? = try await call("PUT", "tasks/\(id)/pause") }
    func resume(_ id: String) async throws { let _: String? = try await call("PUT", "tasks/\(id)/continue") }
    /// 让内核重新校验磁盘上已经下好的数据（内核补丁 opts.extra.shandianVerifyExisting）。
    /// 换内核后任务进度归零、或从迅雷收回时要对一遍磁盘，都用它
    func verifyExisting(id: String) async throws {
        let _: String? = try await call("PATCH", "tasks/\(id)", body: ["opts": ["extra": ["shandianVerifyExisting": true]]])
    }
    /// 更新 HTTP 任务下载地址与请求头（加速站失败换站续传用，保留已下载进度）
    func patchRequest(id: String, url: String, headers: [String: String] = [:]) async throws {
        var req: [String: Any] = ["url": url]
        if url.lowercased().hasPrefix("http") {
            req["proxy"] = GitHubMirror.split(url) != nil ? ["enable": false] : LocalProxy.engineRequest(for: url)
        }
        if !headers.isEmpty { req["extra"] = ["header": headers] }
        let _: String? = try await call("PATCH", "tasks/\(id)", body: ["req": req])
    }

    /// 边下边送的播放地址（内核补丁 /play/{id}/{key}/{文件名}）；key 由 token 和任务 id 派生，和内核里 shandian.PlayKey 一致
    func playURL(id: String, fileName: String) -> URL? {
        let digest = SHA256.hash(data: Data("shandian-play:\(token):\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
        let name = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video"
        return URL(string: "/play/\(id)/\(digest.prefix(24))/\(name)", relativeTo: base)?.absoluteURL  // 以 / 开头，落在主机根路径，不在 /api/v1 下
    }

    /// 边下边播（闪电全能下载给内核加的接口）
    func stream(_ id: String) async throws { let _: String? = try await call("PUT", "tasks/\(id)/stream") }
    func pauseAll() async throws { let _: String? = try await call("PUT", "tasks/pause") }
    func resumeAll() async throws { let _: String? = try await call("PUT", "tasks/continue") }
    func delete(_ id: String, withFiles: Bool) async throws {
        let _: String? = try await call("DELETE", "tasks/\(id)?force=\(withFiles)")
    }
}

// MARK: - 内核进程托管

/// App 启动时确保内核在跑；App 退出时只暂停任务，内核留着（见 suspend）。
final class EngineHost: @unchecked Sendable {
    let stored = EngineConfig.load()
    lazy var client = EngineClient(stored: stored)
    private var process: Process?

    enum StartResult { case running, failed(String) }

    /// App 里带的（打过补丁的）内核和本机装的不一样
    var bundledEngineIsNewer: Bool {
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("gopeed"),
              let a = try? Data(contentsOf: bundled, options: .mappedIfSafe) else { return false }
        guard let b = try? Data(contentsOf: EngineConfig.binary, options: .mappedIfSafe) else { return true }
        return a != b
    }

    /// API 暂无应答不等于进程已停。仅退出码 1 表示没有匹配；其他错误一律不放行。
    var confirmedStopped: Bool {
        if process?.isRunning == true { return false }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        check.arguments = ["-f", EngineConfig.binary.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        do { try check.run(); check.waitUntilExit() } catch { return false }
        return check.terminationReason == .exit && check.terminationStatus == 1
    }

    func start(legacyDirectory: URL? = nil, allowReplacement: Bool = true) async -> StartResult {
        if await client.isAlive() { return .running }
        guard allowReplacement else { return .failed(L("暂时无法确认原任务状态，已推迟更换下载内核。")) }
        Self.migrateFromDisk(from: legacyDirectory, into: EngineConfig.engineDir)
        guard bundledEngineIsNewer else { return await launchInstalled() }
        guard confirmedStopped, !Task.isCancelled,
              let bundled = Bundle.main.resourceURL?.appendingPathComponent("gopeed") else {
            return .failed(L("暂时无法确认原任务状态，已推迟更换下载内核。"))
        }
        do {
            let change = try EngineHandoff.deploy(from: bundled, to: EngineConfig.binary)
            let result = await launchInstalled()
            switch result {
            case .running: change.commit()
            case .failed:
                // 进程仍在运行时不碰文件，保留暂存的旧内核供核查。
                if confirmedStopped { try change.rollback() }
            }
            return result
        } catch {
            return .failed(L("未能安全更新下载内核，请检查磁盘空间和文件权限后重试。"))
        }
    }

    private func launchInstalled() async -> StartResult {
        guard FileManager.default.isExecutableFile(atPath: EngineConfig.binary.path) else { return .failed(L("内核程序缺失")) }
        let dataDir = EngineConfig.engineDir.appendingPathComponent("data")
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = EngineConfig.binary
        p.currentDirectoryURL = EngineConfig.engineDir
        p.arguments = ["-A", "127.0.0.1", "-P", "\(stored.port)", "-T", stored.token,
                       "-d", dataDir.path, "-c", dataDir.appendingPathComponent("server.json").path]
        let log = EngineConfig.supportDir.appendingPathComponent("engine.log")
        if let h = try? PrivateFile.openForAppending(log) { p.standardOutput = h; p.standardError = h }
        do { try p.run() } catch { return .failed(error.localizedDescription) }
        process = p
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if await client.isAlive() { return .running }
        }
        return .failed(L("内核没有响应"))
    }

    /// 仅保留显式传入旧目录时的一次性迁移。默认不探测开发机的私人卷，也不扫描用户的外接盘。
    static func migrateFromDisk(from source: URL?, into destination: URL) {
        guard let source else { return }
        let fm = FileManager.default
        let binary = destination.appendingPathComponent("gopeed")
        let legacyBin = source.appendingPathComponent("gopeed")
        guard !fm.fileExists(atPath: binary.path), fm.fileExists(atPath: legacyBin.path) else { return }
        try? fm.createDirectory(at: destination.appendingPathComponent("data"), withIntermediateDirectories: true)
        for f in ["data/gopeed.db", "data/server.json"] {
            let src = source.appendingPathComponent(f)
            if fm.fileExists(atPath: src.path) { try? fm.copyItem(at: src, to: destination.appendingPathComponent(f)) }
        }
        try? fm.copyItem(at: legacyBin, to: binary)
    }

    /// 内核进程有没有开着这块盘上的文件（lsof 只查内核一个进程，很快）
    func holdsFiles(on volume: String) -> Bool {
        let pg = Process()
        pg.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pg.arguments = ["-f", EngineConfig.binary.path]
        let pipe = Pipe(); pg.standardOutput = pipe
        try? pg.run(); pg.waitUntilExit()
        let pids = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .split(separator: "\n").map(String.init) ?? []
        guard !pids.isEmpty else { return false }
        let ls = Process()
        ls.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        ls.arguments = ["-Fn", "-p", pids.joined(separator: ",")]
        let out = Pipe(); ls.standardOutput = out; ls.standardError = FileHandle.nullDevice
        try? ls.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ls.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { $0.hasPrefix("n" + volume + "/") }
    }

    /// 结束内核进程（不管是不是这次启动的），等它退出：推出硬盘前用，内核退了文件才关
    func kill() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", EngineConfig.binary.path]
        try? p.run(); p.waitUntilExit()
        for _ in 0..<20 {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            check.arguments = ["-f", EngineConfig.binary.path]
            check.standardOutput = FileHandle.nullDevice
            try? check.run(); check.waitUntilExit()
            if check.terminationStatus != 0 { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// 退出 App 时只暂停任务，内核留着：内核一重启就要把没下完的部分整个重新校验（见 CLAUDE.md），
    /// 留着它下次打开能直接接着下。暂停时内核会关掉文件，不挡移动硬盘推出
    func suspend() {
        let done = DispatchSemaphore(value: 0)
        Task { try? await client.pauseAll(); done.signal() }
        _ = done.wait(timeout: .now() + 3)
    }
}

// MARK: - 下载设置（与 script/engine.sh configure 保持一致，改值两边一起改）

extension EngineClient {
    private func rawConfig() async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "config", relativeTo: base)!)
        req.setValue(token, forHTTPHeaderField: "X-Api-Token")
        let (data, _) = try await session.data(for: req)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj?["data"] as? [String: Any] ?? [:]
    }

    /// 全局代理关（HTTP 任务按域名单独走代理）、HTTP 8 连接（国内镜像 16 线程会被封）、BT 固定端口 6881、每次启动更新 tracker（拉取失败保留旧列表）
    func applySettings(defaultDir: String) async {
        guard var cfg = try? await rawConfig() else { return }
        cfg["downloadDir"] = defaultDir
        cfg["maxRunning"] = Prefs.maxRunning
        // 限速（闪电全能下载给内核加的，BT 和直链共用），0 为不限
        var extra = cfg["extra"] as? [String: Any] ?? [:]
        extra["shandianDownloadLimit"] = Prefs.downloadLimit
        cfg["extra"] = extra
        // 全局代理关：开着时 BT 连接也走 Clash（见 LocalProxy 说明）；HTTP 任务各自带代理设置
        cfg["proxy"] = ["enable": false, "system": false, "scheme": "http", "host": "", "usr": "", "pwd": ""]
        var proto = cfg["protocolConfig"] as? [String: Any] ?? [:]
        var http = proto["http"] as? [String: Any] ?? [:]; http["connections"] = 8
        // 不冒充浏览器：Go 的 TLS 握手配 Chrome UA 会被识别为伪装爬虫 403（10-27 中科大实测，内核默认 Chrome 116 / 改 141 都 403，
        // 如实写下载工具名则 200）。需要浏览器身份的下载（网盘、登录站）由浏览器插件/LinkSwift 带上真实 UA 和 Cookie
        http["userAgent"] = Self.userAgent
        proto["http"] = http
        var bt = proto["bt"] as? [String: Any] ?? [:]; bt["listenPort"] = 6881
        let trackers = await Self.fetchTrackers()
        if !trackers.isEmpty { bt["trackers"] = trackers }
        proto["bt"] = bt; cfg["protocolConfig"] = proto
        var req = URLRequest(url: URL(string: "config", relativeTo: base)!)
        req.httpMethod = "PUT"
        req.setValue(token, forHTTPHeaderField: "X-Api-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: cfg)
        _ = try? await session.data(for: req)
    }

    static let userAgent = "ShandianDownload/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") (Macintosh)"

    static func fetchTrackers() async -> [String] {
        let sources = ["https://cf.trackerslist.com/best.txt",
                       "https://cdn.jsdelivr.net/gh/ngosang/trackerslist@master/trackers_best.txt"]
        var out: [String] = []
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = LocalProxy.sessionDictionary  // jsDelivr 在国内时好时坏，有代理就走代理
        cfg.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: cfg)
        for s in sources {
            guard let (data, _) = try? await session.data(from: URL(string: s)!),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.contains("announce"), !out.contains(t) { out.append(t) }
            }
        }
        return out
    }
}
