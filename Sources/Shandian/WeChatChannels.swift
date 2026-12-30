import Foundation

/// 临时播放地址和密钥只存在于内存，不写入任务记录。
enum WeChatChannels {
    enum Failure: LocalizedError {
        case invalid, unavailable, download, format, feedData, videoHost
        case feedHTTP(Int)
        var errorDescription: String? {
            switch self {
            case .invalid: return L("视频号解析结果无效，请重新解析")
            case .unavailable: return L("视频号播放地址已失效，请重新解析")
            case .feedHTTP(let code): return String(localized: "获取视频信息失败（HTTP \(code)），请稍后重新解析")
            case .feedData: return L("未获取到视频信息，请重新解析")
            case .videoHost: return L("视频地址不在腾讯域名内，已停止下载")
            case .download: return L("视频下载失败，请重新解析后重试")
            case .format: return L("视频格式无法识别，未保存文件")
            }
        }
    }
    static func trusted(_ url: URL, exact: String? = nil) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return false }
        if let exact { return host == exact }
        return host == "qq.com" || host.hasSuffix(".qq.com")
    }
    static func resolveTitle(provided: String, feed: [String: Any], payload: [String: Any], now: Date = Date()) -> String {
        func clean(_ raw: String?) -> String {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return "" }
            // 去掉换行和刷屏 #话题 标签（若去掉后为空则保留原文字去掉 # 号）
            let noNewlines = s.components(separatedBy: .newlines).joined(separator: " ")
            let withoutTags = noNewlines.replacingOccurrences(of: #"#[^\s#]+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            s = withoutTags.isEmpty ? noNewlines.replacingOccurrences(of: "#", with: "") : withoutTags
            s = s.replacingOccurrences(of: #"[\\/:*?"<>|]"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return String(s.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let generic: Set<String> = ["微信视频号", "WeChat Channels", L("微信视频号")]
        let providedClean = clean(provided)
        if !providedClean.isEmpty && !generic.contains(providedClean) { return providedClean }

        func deepSearch(_ obj: Any, keys: [String], depth: Int = 0) -> String? {
            guard depth < 5 else { return nil }
            if let dict = obj as? [String: Any] {
                for key in keys {
                    if let s = dict[key] as? String {
                        let c = clean(s)
                        if !c.isEmpty && !generic.contains(c) { return c }
                    }
                }
                for value in dict.values {
                    if let hit = deepSearch(value, keys: keys, depth: depth + 1) { return hit }
                }
            } else if let arr = obj as? [Any] {
                for value in arr {
                    if let hit = deepSearch(value, keys: keys, depth: depth + 1) { return hit }
                }
            }
            return nil
        }

        let descKeys = ["description", "desc", "title", "feedDesc", "videoTitle", "caption"]
        if let found = deepSearch(feed, keys: descKeys) ?? deepSearch(payload, keys: descKeys) {
            return found
        }

        let authorKeys = ["nickname", "author", "authorName", "finderNickname", "userName"]
        if let author = deepSearch(feed, keys: authorKeys) ?? deepSearch(payload, keys: authorKeys) {
            return "\(author) - \(L("微信视频号"))"
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmm"
        return "\(L("微信视频号"))_\(df.string(from: now))"
    }

    struct DownloadProgress: Sendable {
        let title: String?
        let thumbnailURL: String?
        let downloaded: Int64
        let total: Int64
        let speed: Int64
    }

    static func resolveCoverURL(feed: [String: Any], payload: [String: Any]) -> String? {
        func search(_ obj: Any, depth: Int = 0) -> String? {
            guard depth < 5 else { return nil }
            let keys = ["coverUrl", "fullCoverUrl", "thumbUrl", "fullThumbUrl", "posterUrl", "cover_url", "thumb_url", "cover"]
            if let dict = obj as? [String: Any] {
                for key in keys {
                    if let s = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       (s.hasPrefix("https://") || s.hasPrefix("http://")),
                       URL(string: s) != nil {
                        return s
                    }
                }
                for value in dict.values {
                    if let hit = search(value, depth: depth + 1) { return hit }
                }
            } else if let arr = obj as? [Any] {
                for value in arr {
                    if let hit = search(value, depth: depth + 1) { return hit }
                }
            }
            return nil
        }
        return search(feed) ?? search(payload)
    }

    static func download(playable: String, title: String, directory: URL,
                         onProgress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws -> URL {
        guard let page = URL(string: playable), trusted(page, exact: "channels.weixin.qq.com"),
              let components = URLComponents(url: page, resolvingAgainstBaseURL: false),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value, !token.isEmpty,
              let eid = components.queryItems?.first(where: { $0.name == "eid" })?.value, !eid.isEmpty else { throw Failure.invalid }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 60
        let feedSession = URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
        defer { feedSession.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://channels.weixin.qq.com/finder-preview/api/feed/get_feed_info")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://channels.weixin.qq.com", forHTTPHeaderField: "Origin")
        request.setValue(playable, forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["baseReq": ["generalToken": token], "exportId": eid])
        let (data, response) = try await feedSession.data(for: request)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else { throw Failure.feedHTTP((response as? HTTPURLResponse)?.statusCode ?? 0) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any], let feed = payload["feedInfo"] as? [String: Any],
              let rawURL = [(feed["videoUrl"] as? String), ((feed["h264VideoInfo"] as? [String: Any])?["videoUrl"] as? String), (feed["originVideoUrl"] as? String)].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { throw Failure.feedData }
        guard let videoURL = URL(string: rawURL), trusted(videoURL) else { throw Failure.videoHost }
        let key: UInt64?
        if let number = feed["decodeKey"] as? NSNumber { key = UInt64(number.stringValue) }
        else if let string = feed["decodeKey"] as? String { key = UInt64(string) }
        else { key = nil }
        if feed["decodeKey"] != nil && key == nil { throw Failure.invalid }

        let base = resolveTitle(provided: title, feed: feed, payload: payload)
        let coverURL = resolveCoverURL(feed: feed, payload: payload)
        onProgress?(DownloadProgress(title: base, thumbnailURL: coverURL, downloaded: 0, total: 0, speed: 0))

        var videoRequest = URLRequest(url: videoURL)
        videoRequest.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        videoRequest.setValue("https://channels.weixin.qq.com/", forHTTPHeaderField: "Referer")
        let (temp, videoResponse) = try await downloadWithProgress(videoRequest, title: base, thumbnailURL: coverURL, onProgress: onProgress)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (videoResponse as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.download }
        let handle = try FileHandle(forUpdating: temp)
        defer { try? handle.close() }
        var head = try handle.read(upToCount: 131_072) ?? Data()
        if let key, key != 0 { var cipher = WeChatCipher(seed: key); cipher.apply(to: &head); try handle.seek(toOffset: 0); try handle.write(contentsOf: head) }
        guard head.count > 12, String(data: head[4..<8], encoding: .ascii) == "ftyp" else { throw Failure.format }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appendingPathComponent(base + ".mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) { destination = directory.appendingPathComponent("\(base) (\(suffix)).mp4"); suffix += 1 }
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    private static func downloadWithProgress(_ request: URLRequest, title: String, thumbnailURL: String?,
                                             onProgress: (@Sendable (DownloadProgress) -> Void)?) async throws -> (URL, URLResponse) {
        let delegate = ProgressDownloadDelegate(title: title, thumbnailURL: thumbnailURL, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                let task = session.downloadTask(with: request)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
            session.invalidateAndCancel()
        }
    }

    private final class ProgressDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let title: String
        let thumbnailURL: String?
        let onProgress: (@Sendable (DownloadProgress) -> Void)?
        private let lock = NSLock()
        var continuation: CheckedContinuation<(URL, URLResponse), Error>?
        weak var task: URLSessionDownloadTask?
        private var lastTick = Date.distantPast
        private var lastBytes: Int64 = 0
        private var movedFile: URL?

        init(title: String, thumbnailURL: String?, onProgress: (@Sendable (DownloadProgress) -> Void)?) {
            self.title = title
            self.thumbnailURL = thumbnailURL
            self.onProgress = onProgress
        }

        func cancel() {
            lock.withLock {
                task?.cancel()
            }
        }

        private func finish(_ result: Result<(URL, URLResponse), Error>, session: URLSession) {
            let cont: CheckedContinuation<(URL, URLResponse), Error>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            session.finishTasksAndInvalidate()
            cont?.resume(with: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { WeChatChannels.trusted($0) } == true ? request : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            let now = Date()
            let report: (Int64, Int64, Int64)? = lock.withLock {
                let dt = now.timeIntervalSince(lastTick)
                guard dt >= 0.2 || lastTick == .distantPast else { return nil }
                let speed = dt > 0.05 && lastTick != .distantPast
                    ? max(0, Int64(Double(totalBytesWritten - lastBytes) / dt))
                    : 0
                lastTick = now
                lastBytes = totalBytesWritten
                let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : 0
                return (totalBytesWritten, expected, speed)
            }
            if let (downloaded, total, speed) = report {
                onProgress?(DownloadProgress(title: title, thumbnailURL: thumbnailURL, downloaded: downloaded, total: total, speed: speed))
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("wechat-\(UUID().uuidString).tmp")
            do {
                try FileManager.default.moveItem(at: location, to: temp)
                lock.withLock { movedFile = temp }
            } catch {
                finish(.failure(Failure.download), session: session)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let moved: URL? = lock.withLock {
                let f = movedFile
                movedFile = nil
                return f
            }
            if let error {
                if let moved { try? FileManager.default.removeItem(at: moved) }
                finish(.failure(error), session: session)
                return
            }
            guard let moved, let response = task.response else {
                if let moved { try? FileManager.default.removeItem(at: moved) }
                finish(.failure(Failure.download), session: session)
                return
            }
            finish(.success((moved, response)), session: session)
        }
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { WeChatChannels.trusted($0) } == true ? request : nil)
        }
    }
}
