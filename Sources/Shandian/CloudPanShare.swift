import Foundation

/// 支持内嵌官方网页登录 + 带提取码直链解析的国内主流网盘。
enum CloudPanProvider: String, Codable, Sendable, CaseIterable {
    case quark
    case alipan

    var displayName: String {
        switch self {
        case .quark: return L("夸克网盘")
        case .alipan: return L("阿里云盘")
        }
    }

    var loginURL: URL {
        switch self {
        case .quark: return URL(string: "https://pan.quark.cn/")!
        case .alipan: return URL(string: "https://www.alipan.com/drive")!
        }
    }

    static func detect(url: URL) -> CloudPanProvider? {
        if LinkKind.quarkShareURL(url.absoluteString) != nil { return .quark }
        if LinkKind.alipanShareURL(url.absoluteString) != nil { return .alipan }
        return nil
    }
}

/// 预览阶段展示给用户勾选的单个文件条目（不触发转存或下载）。
struct CloudPanPreviewItem: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let relativeFolder: String?
    /// 夸克专用：分享内文件 ID、父目录 ID、share_fid_token
    let quarkFid: String?
    let quarkPdirFid: String?
    let quarkShareFidToken: String?
    /// 阿里云盘专用：文件 ID
    let alipanFileID: String?
}

struct CloudPanPreviewResult: Sendable {
    let provider: CloudPanProvider
    let shareURL: URL
    let shareID: String
    let passcode: String
    let shareTitle: String
    let shareToken: String
    let items: [CloudPanPreviewItem]
}

struct CloudPanResolvedFile: Sendable, Equatable {
    let name: String
    let size: Int64
    let downloadURL: String
    let headers: [String: String]
    let relativeFolder: String?
}

struct CloudPanResolveResult: Sendable {
    let provider: CloudPanProvider
    let shareTitle: String?
    let files: [CloudPanResolvedFile]
    let tempCleanupFids: [String]
}

enum CloudPanError: LocalizedError, Sendable {
    case notLoggedIn(CloudPanProvider)
    case passcodeRequired(CloudPanProvider)
    case wrongPasscode(CloudPanProvider)
    case sessionExpired(CloudPanProvider)
    case expiredOrUnavailable(CloudPanProvider, String)
    case apiError(CloudPanProvider, String)

    var errorDescription: String? {
        switch self {
        case .notLoggedIn(let p):
            return String(format: L("请先登录%@账号，再解析下载分享链接。"), p.displayName)
        case .passcodeRequired(let p):
            return String(format: L("这个%@分享需要提取码，请输入后继续。"), p.displayName)
        case .wrongPasscode(let p):
            return String(format: L("%@提取码不正确，请重新输入。"), p.displayName)
        case .sessionExpired(let p):
            return String(format: L("%@登录已过期，请重新登录账号。"), p.displayName)
        case .expiredOrUnavailable(let p, let detail):
            return detail.isEmpty ? String(format: L("%@分享已过期或已取消。"), p.displayName) : detail
        case .apiError(let p, let detail):
            return String(format: L("%@解析失败：%@"), p.displayName, detail)
        }
    }
}

/// 夸克网盘 + 阿里云盘统一会话存储与两阶段分享解析（先只读预览文件清单，用户勾选并确认位置后再取直链）。
@MainActor
final class CloudPanManager: ObservableObject {
    static let shared = CloudPanManager()

    struct QuarkSession: Codable, Sendable {
        var cookie: String
        var nickname: String
        var updatedAt: Date
    }

    struct AlipanSession: Codable, Sendable {
        var accessToken: String
        var refreshToken: String
        var nickname: String
        var defaultDriveId: String?
        var updatedAt: Date
    }

    @Published private(set) var quarkSession: QuarkSession?
    @Published private(set) var alipanSession: AlipanSession?

    static let autoCleanQuarkTempKey = "cloudPanAutoCleanQuarkTemp"
    static var autoCleanQuarkTemp: Bool {
        get { UserDefaults.standard.object(forKey: autoCleanQuarkTempKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoCleanQuarkTempKey) }
    }

    private struct PendingQuarkCleanup {
        var remainingLinkKeys: Set<String>
        let fids: [String]
    }
    private var pendingQuarkCleanups: [PendingQuarkCleanup] = []

    private static var storageDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("ShandianDownload", isDirectory: true)
    }

    private static var quarkFile: URL { storageDir.appendingPathComponent("quark.json") }
    private static var alipanFile: URL { storageDir.appendingPathComponent("alipan.json") }

    private init() {
        quarkSession = Self.load(QuarkSession.self, from: Self.quarkFile)
        alipanSession = Self.load(AlipanSession.self, from: Self.alipanFile)
    }

    func isLoggedIn(_ provider: CloudPanProvider) -> Bool {
        switch provider {
        case .quark: return quarkSession != nil
        case .alipan: return alipanSession != nil
        }
    }

    func accountLabel(_ provider: CloudPanProvider) -> String? {
        switch provider {
        case .quark: return quarkSession?.nickname
        case .alipan: return alipanSession?.nickname
        }
    }

    func saveQuarkSession(cookie: String, nickname: String) {
        let s = QuarkSession(cookie: cookie, nickname: nickname.isEmpty ? L("夸克账号") : nickname, updatedAt: Date())
        quarkSession = s
        Self.save(s, to: Self.quarkFile)
    }

    func saveAlipanSession(accessToken: String, refreshToken: String, nickname: String, defaultDriveId: String?) {
        let s = AlipanSession(accessToken: accessToken, refreshToken: refreshToken,
                              nickname: nickname.isEmpty ? L("阿里云盘账号") : nickname,
                              defaultDriveId: defaultDriveId, updatedAt: Date())
        alipanSession = s
        Self.save(s, to: Self.alipanFile)
    }

    func logout(_ provider: CloudPanProvider) {
        switch provider {
        case .quark:
            quarkSession = nil
            try? FileManager.default.removeItem(at: Self.quarkFile)
        case .alipan:
            alipanSession = nil
            try? FileManager.default.removeItem(at: Self.alipanFile)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) {
        try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - 阶段一：只读预览分享文件列表（不转存、不开下）

    func previewShare(url: URL, passcode: String?) async throws -> CloudPanPreviewResult {
        guard let provider = CloudPanProvider.detect(url: url) else {
            throw CloudPanError.apiError(.quark, L("不支持的网盘分享链接"))
        }
        let code = passcode?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? LinkKind.sharePasscode(in: url)
            ?? ""
        switch provider {
        case .quark:
            guard let session = quarkSession else { throw CloudPanError.notLoggedIn(.quark) }
            return try await QuarkShareAPI.preview(url: url, passcode: code, cookie: session.cookie)
        case .alipan:
            guard alipanSession != nil else { throw CloudPanError.notLoggedIn(.alipan) }
            return try await AlipanShareAPI.preview(url: url, passcode: code)
        }
    }

    // MARK: - 阶段二：只为用户勾选的文件换取下载直链

    func resolveSelected(preview: CloudPanPreviewResult, selected: [CloudPanPreviewItem]) async throws -> CloudPanResolveResult {
        guard !selected.isEmpty else {
            throw CloudPanError.apiError(preview.provider, L("请至少选择一个文件"))
        }
        switch preview.provider {
        case .quark:
            guard let session = quarkSession else { throw CloudPanError.notLoggedIn(.quark) }
            return try await QuarkShareAPI.resolveSelected(preview: preview, selected: selected, cookie: session.cookie)
        case .alipan:
            guard var session = alipanSession else { throw CloudPanError.notLoggedIn(.alipan) }
            do {
                return try await AlipanShareAPI.resolveSelected(preview: preview, selected: selected, accessToken: session.accessToken)
            } catch CloudPanError.sessionExpired(.alipan) where !session.refreshToken.isEmpty {
                let refreshed = try await AlipanShareAPI.refreshToken(session.refreshToken)
                session.accessToken = refreshed.accessToken
                if !refreshed.refreshToken.isEmpty { session.refreshToken = refreshed.refreshToken }
                session.updatedAt = Date()
                alipanSession = session
                Self.save(session, to: Self.alipanFile)
                return try await AlipanShareAPI.resolveSelected(preview: preview, selected: selected, accessToken: session.accessToken)
            }
        }
    }

    /// 登记一批夸克临时转存记录：当对应的全部本地下载任务完成后，自动删除 `Shandian_Temp` 里的该批临时副本。
    func registerQuarkCleanup(linkKeys: [String], fids: [String]) {
        let keys = Set(linkKeys.filter { !$0.isEmpty })
        guard !keys.isEmpty, !fids.isEmpty else { return }
        pendingQuarkCleanups.append(PendingQuarkCleanup(remainingLinkKeys: keys, fids: fids))
    }

    func markTaskFinished(linkKey: String) {
        guard !linkKey.isEmpty, !pendingQuarkCleanups.isEmpty else { return }
        var readyFids: [String] = []
        pendingQuarkCleanups = pendingQuarkCleanups.compactMap { entry in
            var next = entry
            next.remainingLinkKeys.remove(linkKey)
            if next.remainingLinkKeys.isEmpty {
                readyFids.append(contentsOf: next.fids)
                return nil
            }
            return next
        }
        guard !readyFids.isEmpty, let cookie = quarkSession?.cookie else { return }
        Task.detached(priority: .utility) {
            await QuarkShareAPI.deleteFiles(fids: readyFids, cookie: cookie)
        }
    }

    /// 一键清空夸克网盘「Shandian_Temp」临时转存目录里的所有文件（绝不动其他目录）。
    func clearAllQuarkTemp() async throws -> Int {
        guard let cookie = quarkSession?.cookie else { throw CloudPanError.notLoggedIn(.quark) }
        return try await QuarkShareAPI.clearTempDirectory(cookie: cookie)
    }
}

// MARK: - 夸克网盘 API

enum QuarkShareAPI {
    static let pcUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
    static let referer = "https://pan.quark.cn/"

    static func shareID(from url: URL) -> String? {
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, parts[0].lowercased() == "s" else { return nil }
        return String(parts[1])
    }

    static func preview(url: URL, passcode: String, cookie: String) async throws -> CloudPanPreviewResult {
        guard let pwdID = shareID(from: url) else {
            throw CloudPanError.apiError(.quark, L("无法从链接中识别分享编号"))
        }
        let tokenResp = try await requestJSON(
            method: "POST",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc&uc_param_str=",
            cookie: cookie,
            body: ["pwd_id": pwdID, "passcode": passcode]
        )
        let code = tokenResp["code"] as? Int ?? 0
        let msg = tokenResp["message"] as? String ?? ""
        if code != 0 {
            if [41004, 41008, 41009].contains(code) || msg.contains("提取码") || msg.contains("密码") {
                throw passcode.isEmpty ? CloudPanError.passcodeRequired(.quark) : CloudPanError.wrongPasscode(.quark)
            }
            if [41006, 41010, 41011, 41012].contains(code) || msg.contains("失效") || msg.contains("取消") {
                throw CloudPanError.expiredOrUnavailable(.quark, msg)
            }
            if code == 31001 || code == 401 || msg.contains("登录") {
                throw CloudPanError.sessionExpired(.quark)
            }
            throw CloudPanError.apiError(.quark, msg.isEmpty ? "code \(code)" : msg)
        }
        guard let data = tokenResp["data"] as? [String: Any],
              let stoken = data["stoken"] as? String, !stoken.isEmpty else {
            throw CloudPanError.apiError(.quark, L("未获取到分享令牌"))
        }
        let rawTitle = (data["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var items: [CloudPanPreviewItem] = []
        try await walkShare(pwdID: pwdID, stoken: stoken, pdirFid: "0", folder: nil, depth: 0, cookie: cookie, into: &items)
        guard !items.isEmpty else {
            throw CloudPanError.expiredOrUnavailable(.quark, L("分享里没有可下载的文件"))
        }
        let title = rawTitle.isEmpty ? (items.first?.relativeFolder ?? items.first?.name ?? L("夸克分享")) : rawTitle
        return CloudPanPreviewResult(
            provider: .quark, shareURL: url, shareID: pwdID, passcode: passcode,
            shareTitle: title, shareToken: stoken, items: items
        )
    }

    static func resolveSelected(preview: CloudPanPreviewResult, selected: [CloudPanPreviewItem], cookie: String) async throws -> CloudPanResolveResult {
        let tempDirFid = try await ensureTempDirectory(cookie: cookie)
        // 按原分享内的父目录分组转存，只转存用户勾选的文件
        let grouped = Dictionary(grouping: selected) { $0.quarkPdirFid ?? "0" }
        var allSavedFids: [String] = []
        var fidToMeta: [String: CloudPanPreviewItem] = [:]

        for (pdirFid, group) in grouped {
            let fidList = group.compactMap(\.quarkFid)
            let tokenList = group.compactMap(\.quarkShareFidToken)
            guard !fidList.isEmpty, fidList.count == tokenList.count else { continue }
            let saved = try await saveToTemp(
                pwdID: preview.shareID, stoken: preview.shareToken, pdirFid: pdirFid,
                fidList: fidList, fidTokenList: tokenList, toPdirFid: tempDirFid, cookie: cookie
            )
            allSavedFids.append(contentsOf: saved)
            for (idx, savedFid) in saved.enumerated() where idx < group.count {
                fidToMeta[savedFid] = group[idx]
            }
        }
        guard !allSavedFids.isEmpty else {
            throw CloudPanError.apiError(.quark, L("转存到临时目录未返回文件"))
        }

        let dlResp = try await requestJSON(
            method: "POST",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&uc_param_str=",
            cookie: cookie,
            body: ["fids": allSavedFids]
        )
        let dlCode = dlResp["code"] as? Int ?? 0
        if dlCode != 0 {
            await deleteFiles(fids: allSavedFids, cookie: cookie)
            let dlMsg = dlResp["message"] as? String ?? "code \(dlCode)"
            if dlCode == 31001 || dlCode == 401 { throw CloudPanError.sessionExpired(.quark) }
            throw CloudPanError.apiError(.quark, dlMsg)
        }
        let dlList = dlResp["data"] as? [[String: Any]] ?? []
        let headers = [
            "Cookie": cookie,
            "Referer": referer,
            "User-Agent": pcUserAgent
        ]
        var resolved: [CloudPanResolvedFile] = []
        for item in dlList {
            guard let fid = item["fid"] as? String,
                  let dlURL = item["download_url"] as? String, !dlURL.isEmpty,
                  let name = item["file_name"] as? String, !name.isEmpty else { continue }
            let size = (item["size"] as? Int64) ?? Int64(item["size"] as? Int ?? 0)
            resolved.append(CloudPanResolvedFile(
                name: name, size: size, downloadURL: dlURL,
                headers: headers, relativeFolder: fidToMeta[fid]?.relativeFolder
            ))
        }
        if resolved.isEmpty {
            await deleteFiles(fids: allSavedFids, cookie: cookie)
            throw CloudPanError.apiError(.quark, L("未能获取到文件直链"))
        }
        return CloudPanResolveResult(
            provider: .quark, shareTitle: preview.shareTitle,
            files: resolved, tempCleanupFids: allSavedFids
        )
    }

    private static func walkShare(
        pwdID: String, stoken: String, pdirFid: String, folder: String?, depth: Int, cookie: String,
        into out: inout [CloudPanPreviewItem]
    ) async throws {
        guard depth < 4, out.count < 100 else { return }
        var comps = URLComponents(string: "https://drive-pc.quark.cn/1/clouddrive/share/sharepage/detail")!
        comps.queryItems = [
            URLQueryItem(name: "pr", value: "ucpro"),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "uc_param_str", value: ""),
            URLQueryItem(name: "pwd_id", value: pwdID),
            URLQueryItem(name: "stoken", value: stoken),
            URLQueryItem(name: "pdir_fid", value: pdirFid),
            URLQueryItem(name: "_page", value: "1"),
            URLQueryItem(name: "_size", value: "100"),
            URLQueryItem(name: "_fetch_share", value: "1")
        ]
        let resp = try await requestJSON(method: "GET", urlString: comps.url!.absoluteString, cookie: cookie, body: nil)
        let list = ((resp["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        for item in list {
            guard out.count < 100,
                  let fid = item["fid"] as? String,
                  let token = item["share_fid_token"] as? String,
                  let name = item["file_name"] as? String else { continue }
            let isDir = (item["dir"] as? Bool) ?? ((item["file_type"] as? Int) == 0)
            if isDir {
                let nextFolder = [folder, name].compactMap { $0 }.joined(separator: "/")
                try await walkShare(pwdID: pwdID, stoken: stoken, pdirFid: fid, folder: nextFolder, depth: depth + 1, cookie: cookie, into: &out)
            } else {
                let size = (item["size"] as? Int64) ?? Int64(item["size"] as? Int ?? 0)
                out.append(CloudPanPreviewItem(
                    id: fid, name: name, size: size, relativeFolder: folder,
                    quarkFid: fid, quarkPdirFid: pdirFid, quarkShareFidToken: token, alipanFileID: nil
                ))
            }
        }
    }

    private static func ensureTempDirectory(cookie: String) async throws -> String {
        let folderName = "Shandian_Temp"
        let listResp = try await requestJSON(
            method: "GET",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&uc_param_str=&pdir_fid=0&_page=1&_size=100",
            cookie: cookie, body: nil
        )
        let listCode = listResp["code"] as? Int ?? 0
        if listCode == 31001 || listCode == 401 { throw CloudPanError.sessionExpired(.quark) }
        let list = ((listResp["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        if let existing = list.first(where: { ($0["file_name"] as? String) == folderName && (($0["dir"] as? Bool) == true) }),
           let fid = existing["fid"] as? String {
            return fid
        }
        let createResp = try await requestJSON(
            method: "POST",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file?pr=ucpro&fr=pc&uc_param_str=",
            cookie: cookie,
            body: ["pdir_fid": "0", "file_name": folderName, "dir_path": "", "dir_init_lock": false]
        )
        if let fid = (createResp["data"] as? [String: Any])?["fid"] as? String, !fid.isEmpty {
            return fid
        }
        throw CloudPanError.apiError(.quark, L("无法在夸克网盘创建临时目录"))
    }

    private static func saveToTemp(
        pwdID: String, stoken: String, pdirFid: String,
        fidList: [String], fidTokenList: [String], toPdirFid: String, cookie: String
    ) async throws -> [String] {
        let saveResp = try await requestJSON(
            method: "POST",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc&uc_param_str=",
            cookie: cookie,
            body: [
                "fid_list": fidList,
                "fid_token_list": fidTokenList,
                "to_pdir_fid": toPdirFid,
                "pwd_id": pwdID,
                "stoken": stoken,
                "pdir_fid": pdirFid,
                "scene": "link"
            ]
        )
        let code = saveResp["code"] as? Int ?? 0
        if code != 0 {
            let msg = saveResp["message"] as? String ?? "code \(code)"
            if code == 31001 || code == 401 { throw CloudPanError.sessionExpired(.quark) }
            throw CloudPanError.apiError(.quark, msg)
        }
        guard let taskID = (saveResp["data"] as? [String: Any])?["task_id"] as? String, !taskID.isEmpty else {
            throw CloudPanError.apiError(.quark, L("转存任务未创建"))
        }
        for i in 0..<25 {
            try await Task.sleep(nanoseconds: 400_000_000)
            let poll = try await requestJSON(
                method: "GET",
                urlString: "https://drive-pc.quark.cn/1/clouddrive/task?pr=ucpro&fr=pc&uc_param_str=&task_id=\(taskID)&retry_index=\(i)",
                cookie: cookie, body: nil
            )
            if let data = poll["data"] as? [String: Any], let status = data["status"] as? Int {
                if status == 2 {
                    let saveAs = data["save_as"] as? [String: Any]
                    return saveAs?["save_as_top_fids"] as? [String] ?? []
                }
                if status == 3 {
                    let msg = (data["message"] as? String) ?? L("网盘空间不足或转存失败")
                    throw CloudPanError.apiError(.quark, msg)
                }
            }
        }
        throw CloudPanError.apiError(.quark, L("等待网盘转存超时"))
    }

    static func deleteFiles(fids: [String], cookie: String) async {
        guard !fids.isEmpty else { return }
        _ = try? await requestJSON(
            method: "POST",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file/delete?pr=ucpro&fr=pc&uc_param_str=",
            cookie: cookie,
            body: ["action_type": 2, "filelist": fids, "exclude_fids": []]
        )
    }

    /// 只清空夸克网盘根目录下的 `Shandian_Temp` 临时目录内的文件，不动网盘其他任何内容。
    static func clearTempDirectory(cookie: String) async throws -> Int {
        let rootResp = try await requestJSON(
            method: "GET",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&uc_param_str=&pdir_fid=0&_page=1&_size=100",
            cookie: cookie, body: nil
        )
        let rootCode = rootResp["code"] as? Int ?? 0
        if rootCode == 31001 || rootCode == 401 { throw CloudPanError.sessionExpired(.quark) }
        let rootList = ((rootResp["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        guard let tempDir = rootList.first(where: { ($0["file_name"] as? String) == "Shandian_Temp" && (($0["dir"] as? Bool) == true) }),
              let tempFid = tempDir["fid"] as? String else {
            return 0
        }
        let childResp = try await requestJSON(
            method: "GET",
            urlString: "https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&uc_param_str=&pdir_fid=\(tempFid)&_page=1&_size=100",
            cookie: cookie, body: nil
        )
        let children = ((childResp["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        let fids = children.compactMap { $0["fid"] as? String }
        guard !fids.isEmpty else { return 0 }
        await deleteFiles(fids: fids, cookie: cookie)
        return fids.count
    }

    private static func requestJSON(method: String, urlString: String, cookie: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw CloudPanError.apiError(.quark, L("请求地址无效"))
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = method
        req.setValue(pcUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

// MARK: - 阿里云盘 API

enum AlipanShareAPI {
    static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    static let referer = "https://www.alipan.com/"
    static let origin = "https://www.alipan.com"

    static func shareID(from url: URL) -> String? {
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, parts[0].lowercased() == "s" else { return nil }
        return String(parts[1])
    }

    static func refreshToken(_ refreshToken: String) async throws -> (accessToken: String, refreshToken: String) {
        let (resp, status) = try await requestJSON(
            urlString: "https://auth.alipan.com/v2/account/token",
            headers: [:],
            body: ["grant_type": "refresh_token", "refresh_token": refreshToken]
        )
        guard status == 200, let access = resp["access_token"] as? String, !access.isEmpty else {
            throw CloudPanError.sessionExpired(.alipan)
        }
        let nextRefresh = (resp["refresh_token"] as? String) ?? refreshToken
        return (access, nextRefresh)
    }

    static func preview(url: URL, passcode: String) async throws -> CloudPanPreviewResult {
        guard let shareID = shareID(from: url) else {
            throw CloudPanError.apiError(.alipan, L("无法从链接中识别分享编号"))
        }
        let (tokResp, tokStatus) = try await requestJSON(
            urlString: "https://api.alipan.com/v2/share_link/get_share_token",
            headers: [:],
            body: ["share_id": shareID, "share_pwd": passcode]
        )
        let errCode = (tokResp["code"] as? String) ?? ""
        let errMsg = (tokResp["message"] as? String) ?? ""
        if tokStatus != 200 || (tokResp["share_token"] as? String)?.isEmpty != false {
            if errCode.contains("SharePwd") || errCode.contains("InvalidPassword") || errMsg.contains("提取码") || errMsg.contains("password") {
                throw passcode.isEmpty ? CloudPanError.passcodeRequired(.alipan) : CloudPanError.wrongPasscode(.alipan)
            }
            if errCode.contains("Cancelled") || errCode.contains("Expired") || errCode.contains("NotFound") || errCode.contains("Forbidden") {
                throw CloudPanError.expiredOrUnavailable(.alipan, L("该阿里云盘分享已过期、已取消或被限制访问。"))
            }
            throw CloudPanError.apiError(.alipan, errMsg.isEmpty ? "HTTP \(tokStatus)" : errMsg)
        }
        let shareToken = tokResp["share_token"] as! String

        var items: [CloudPanPreviewItem] = []
        try await walkShare(shareID: shareID, shareToken: shareToken, parentID: "root", folder: nil, depth: 0, into: &items)
        guard !items.isEmpty else {
            throw CloudPanError.expiredOrUnavailable(.alipan, L("分享里没有可下载的文件"))
        }
        let title = items.first?.relativeFolder?.split(separator: "/").first.map(String.init)
            ?? items.first?.name ?? L("阿里云盘分享")
        return CloudPanPreviewResult(
            provider: .alipan, shareURL: url, shareID: shareID, passcode: passcode,
            shareTitle: title, shareToken: shareToken, items: items
        )
    }

    static func resolveSelected(preview: CloudPanPreviewResult, selected: [CloudPanPreviewItem], accessToken: String) async throws -> CloudPanResolveResult {
        let dlHeaders = [
            "Referer": referer,
            "User-Agent": webUserAgent
        ]
        var resolved: [CloudPanResolvedFile] = []
        for item in selected {
            guard let fileID = item.alipanFileID else { continue }
            let (dlResp, dlStatus) = try await requestJSON(
                urlString: "https://api.alipan.com/v2/file/get_share_link_download_url",
                headers: [
                    "Authorization": "Bearer \(accessToken)",
                    "x-share-token": preview.shareToken
                ],
                body: ["share_id": preview.shareID, "file_id": fileID]
            )
            if dlStatus == 401 {
                throw CloudPanError.sessionExpired(.alipan)
            }
            if let dlURL = (dlResp["download_url"] as? String) ?? (dlResp["url"] as? String), !dlURL.isEmpty {
                resolved.append(CloudPanResolvedFile(
                    name: item.name, size: item.size, downloadURL: dlURL,
                    headers: dlHeaders, relativeFolder: item.relativeFolder
                ))
            }
        }
        guard !resolved.isEmpty else {
            throw CloudPanError.apiError(.alipan, L("未能获取到阿里云盘下载直链"))
        }
        return CloudPanResolveResult(provider: .alipan, shareTitle: preview.shareTitle, files: resolved, tempCleanupFids: [])
    }

    private static func walkShare(
        shareID: String, shareToken: String, parentID: String, folder: String?, depth: Int,
        into out: inout [CloudPanPreviewItem]
    ) async throws {
        guard depth < 4, out.count < 100 else { return }
        let (resp, _) = try await requestJSON(
            urlString: "https://api.alipan.com/adrive/v2/file/list_by_share",
            headers: ["x-share-token": shareToken],
            body: ["share_id": shareID, "parent_file_id": parentID, "limit": 100, "order_by": "name", "order_direction": "ASC"]
        )
        let items = resp["items"] as? [[String: Any]] ?? []
        for item in items {
            guard out.count < 100,
                  let fileID = item["file_id"] as? String,
                  let name = item["name"] as? String,
                  let type = item["type"] as? String else { continue }
            if type == "folder" {
                let nextFolder = [folder, name].compactMap { $0 }.joined(separator: "/")
                try await walkShare(shareID: shareID, shareToken: shareToken, parentID: fileID, folder: nextFolder, depth: depth + 1, into: &out)
            } else {
                let size = (item["size"] as? Int64) ?? Int64(item["size"] as? Int ?? 0)
                out.append(CloudPanPreviewItem(
                    id: fileID, name: name, size: size, relativeFolder: folder,
                    quarkFid: nil, quarkPdirFid: nil, quarkShareFidToken: nil, alipanFileID: fileID
                ))
            }
        }
    }

    private static func requestJSON(urlString: String, headers: [String: String], body: [String: Any]) async throws -> ([String: Any], Int) {
        guard let url = URL(string: urlString) else {
            throw CloudPanError.apiError(.alipan, L("请求地址无效"))
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (obj, status)
    }
}
