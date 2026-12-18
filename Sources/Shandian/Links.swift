import Foundation

/// 链接分到哪个引擎、落到哪个目录
enum LinkKind: Equatable {
    case magnet, torrentFile, ed2k, videoSite, http

    static let videoHosts = ["bilibili.com", "b23.tv", "youtube.com", "youtu.be", "douyin.com", "xiaohongshu.com",
                             "xhslink.com", "kuaishou.com", "weibo.com", "ixigua.com", "vimeo.com", "xinpianchang.com"]

    /// 抖音网页由浏览器扩展解析；真正的媒体直链并不属于 douyin.com。
    static func douyinBrowserURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              host == "douyin.com" || host.hasSuffix(".douyin.com") else { return nil }
        if host == "v.douyin.com",
           url.path.range(of: #"^/[a-zA-Z0-9]+/?$"#, options: .regularExpression) != nil { return url }
        if url.path.range(of: #"^/(?:video|note|share/video|share/note)/[0-9]+/?$"#, options: .regularExpression) != nil { return url }
        let context = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let items = context?.queryItems, items.contains(where: {
            ["modal_id", "vid"].contains($0.name) && ($0.value?.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil)
        }) { return url }
        return nil
    }

    /// 识别明确指向具体直播间的链接（如 live.bilibili.com/25929837），排除直播首页大厅（live.bilibili.com/）。
    static func isLiveStreamURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased() else { return false }
        if host == "live.bilibili.com" || host.hasSuffix(".live.bilibili.com") {
            let segs = url.path.split(separator: "/").map(String.init)
            if let first = segs.first, first.allSatisfy(\.isNumber), !first.isEmpty { return true }
            if segs.count >= 2, segs[0].lowercased() == "blanc", segs[1].allSatisfy(\.isNumber), !segs[1].isEmpty { return true }
            return false
        }
        return false
    }

    /// B 站直播首页/分区页（没有具体房间号，不能直接下载）。
    static func isBilibiliLiveHomePage(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              host == "live.bilibili.com" || host.hasSuffix(".live.bilibili.com") else { return false }
        return !isLiveStreamURL(raw)
    }

    static func isWeChatChannelShare(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.lowercased() == "weixin.qq.com" else { return false }
        let path = url.path.split(separator: "/")
        return path.count == 2 && path[0].lowercased() == "sph" && !path[1].isEmpty
    }

    static func isFacebookFeed(_ raw: String) -> Bool {
        guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), host == "facebook.com" || host.hasSuffix(".facebook.com")
        else { return false }
        return url.path.isEmpty || url.path == "/" || url.path == "/home.php"
    }

    static func facebookVideoID(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), host == "facebook.com" || host.hasSuffix(".facebook.com")
        else { return nil }
        let parts = url.path.lowercased().split(separator: "/")
        let id: String?
        if parts.count == 1 && ["watch", "video.php"].contains(parts[0]) {
            let keys = (url.queryItems ?? []).filter { $0.name == "v" }
            id = keys.count == 1 ? keys[0].value : nil
        } else if (2...3).contains(parts.count), ["reel", "reels", "videos"].contains(parts[parts.count - 2]) {
            id = String(parts[parts.count - 1])
        } else { id = nil }
        return id?.range(of: #"^[0-9]{1,24}$"#, options: .regularExpression) == nil ? nil : id
    }

    private static func isFacebookVideo(host: String, path: [Substring], query: String?) -> Bool {
        if host == "fb.watch" || host.hasSuffix(".fb.watch") { return !path.isEmpty }
        guard host == "facebook.com" || host.hasSuffix(".facebook.com") else { return false }
        let segs = path.map { $0.lowercased() }
        guard let first = segs.first else { return false }
        if first == "watch" || first == "video.php" { return true }
        if (first == "reel" || first == "reels" || first == "videos") && segs.count >= 2 { return true }
        if first == "share", segs.count >= 3, ["v", "r"].contains(segs[1]) { return true }
        if segs.count >= 3 && (segs[1] == "videos" || segs[1] == "reel" || segs[1] == "reels") { return true }
        if first == "story.php", (query ?? "").contains("story_fbid=") { return true }
        return false
    }

    private static func isInstagramVideo(host: String, path: [Substring]) -> Bool {
        guard host == "instagram.com" || host.hasSuffix(".instagram.com") else { return false }
        let segs = path.map { $0.lowercased() }
        guard segs.count >= 2 else { return false }
        if ["reel", "reels", "p", "tv"].contains(segs[0]) { return true }
        if segs.count >= 3 && ["reel", "reels", "p", "tv"].contains(segs[1]) { return true }
        return false
    }

    /// 识别 X / Twitter 的具体帖子或直播链接（排除主页、搜索页等非视频页面）。
    private static func isXStatus(host: String, path: [Substring]) -> Bool {
        guard host == "x.com" || host.hasSuffix(".x.com") || host == "twitter.com" || host.hasSuffix(".twitter.com") else { return false }
        let segs = path.map { $0.lowercased() }
        if segs.count >= 3 && segs[0] == "i" && segs[1] == "broadcasts" { return true }
        return extractXStatusID(from: segs) != nil
    }

    static func xStatusID(_ raw: String) -> String? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              host == "x.com" || host.hasSuffix(".x.com") || host == "twitter.com" || host.hasSuffix(".twitter.com") else { return nil }
        return extractXStatusID(from: url.path.split(separator: "/").map { $0.lowercased() })
    }

    static func xHandle(_ raw: String) -> String? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              host == "x.com" || host.hasSuffix(".x.com") || host == "twitter.com" || host.hasSuffix(".twitter.com") else { return nil }
        let segs = url.path.split(separator: "/").map(String.init)
        guard segs.count >= 3,
              ["status", "statuses"].contains(segs[1].lowercased()),
              !["i", "web"].contains(segs[0].lowercased()),
              !segs[0].isEmpty else { return nil }
        return segs[0]
    }

    private static func extractXStatusID(from segs: [String]) -> String? {
        // /<user>/status/<digits> | /i/status/<digits> | /i/web/status/<digits>
        for i in 0..<segs.count {
            if (segs[i] == "status" || segs[i] == "statuses"), i + 1 < segs.count {
                let candidate = segs[i + 1]
                if !candidate.isEmpty && candidate.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func baiduShareURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), ["pan.baidu.com", "yun.baidu.com"].contains(host),
              url.user == nil, url.password == nil else { return nil }
        let path = "/" + url.path.lowercased().split(separator: "/").joined(separator: "/")
        if path.hasPrefix("/s/") || ["/s", "/share/link", "/share/init", "/wap/link"].contains(path) {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
            parts.fragment = nil
            return parts.url ?? url
        }
        return nil
    }

    static func quarkShareURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), host == "pan.quark.cn",
              url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/")
        if parts.count >= 2, parts[0].lowercased() == "s", !parts[1].isEmpty { return url }
        return nil
    }

    static func alipanShareURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              ["www.alipan.com", "alipan.com", "www.aliyundrive.com", "aliyundrive.com"].contains(host),
              url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/")
        if parts.count >= 2, parts[0].lowercased() == "s", !parts[1].isEmpty { return url }
        return nil
    }

    static func xunleiShareURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), host == "pan.xunlei.com",
              url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/")
        if parts.count >= 2, parts[0].lowercased() == "s", !parts[1].isEmpty {
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
            comps.fragment = nil
            return comps.url ?? url
        }
        return nil
    }

    static func sharePasscode(in url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let raw = items.first(where: { ["pwd", "passcode", "code"].contains($0.name.lowercased()) })?.value else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func withSharePasscode(_ url: URL, passcode: String) -> URL {
        let code = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.fragment = nil
        parts.queryItems = (parts.queryItems ?? []).filter { !["pwd", "passcode", "code"].contains($0.name.lowercased()) }
            + [URLQueryItem(name: "pwd", value: code)]
        return parts.url ?? url
    }

    static func of(_ raw: String) -> LinkKind? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        if lower.hasPrefix("magnet:?") { return .magnet }
        if lower.hasPrefix("ed2k://") { return .ed2k }
        if lower.hasSuffix(".torrent"), FileManager.default.fileExists(atPath: s) { return .torrentFile }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), ["http", "https", "ftp"].contains(scheme),
              let host = url.host?.lowercased() else { return nil }
        // HLS / DASH 清单需要视频下载器解析分片，不能当成普通文件下载。
        if ["http", "https"].contains(scheme), ["m3u8", "mpd"].contains(url.pathExtension.lowercased()) { return .videoSite }
        // 豆瓣电影页与预告片页共用域名，只有具体预告片交给视频下载器。
        let path = url.path.split(separator: "/")
        if host == "movie.douban.com", path.count == 2, path[0].lowercased() == "trailer",
           !path[1].isEmpty, path[1].allSatisfy({ $0.isASCII && $0.isNumber }) { return .videoSite }
        if isFacebookVideo(host: host, path: path, query: url.query)
            || isInstagramVideo(host: host, path: path)
            || isXStatus(host: host, path: path) {
            return .videoSite
        }
        if isBilibiliLiveHomePage(s) { return .http }
        if videoHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return .videoSite }
        if url.path.lowercased().hasSuffix(".torrent") { return .torrentFile }  // 网页上的种子链接，按种子处理（存影片目录、只选正片）
        return .http
    }

    var label: String {
        switch self {
        case .magnet: L("磁力")
        case .torrentFile: L("种子文件")
        case .ed2k: "ed2k"
        case .videoSite: L("视频网站")
        case .http: L("直链")
        }
    }

    static let fileExtensions: Set<String> = ["zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "dmg", "pkg", "exe", "msi", "iso", "img", "apk", "ipa",
                                               "mp4", "mkv", "avi", "mov", "m4v", "ts", "flv", "wmv", "rmvb", "webm", "mp3", "flac", "wav", "m4a", "aac"]

    /// 复制后提示可下载的链接，以及需要引导的分享页。
    static func worthPopup(_ link: String) -> Bool {
        if isWeChatChannelShare(link) || baiduShareURL(link) != nil
            || quarkShareURL(link) != nil || alipanShareURL(link) != nil { return true }
        guard let kind = of(link) else { return false }
        if kind != .http { return true }
        guard let url = URL(string: link) else { return false }
        let host = url.host?.lowercased() ?? ""
        if host == "pcs.baidu.com" || host.hasSuffix(".pcs.baidu.com") { return true }
        if ["pan.xunlei.com", "pan.quark.cn", "www.alipan.com", "alipan.com", "www.aliyundrive.com", "aliyundrive.com"].contains(host) {
            return false
        }
        if DownloadStore.panHosts.contains(where: { domain, _ in domain != "baidu.com" && host.contains(domain) }) { return true }
        return fileExtensions.contains(url.pathExtension.lowercased())
    }

    static func pastedLinks(from text: String) -> [String] {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !input.contains(where: \.isWhitespace), of(input) != nil { return [input] }
        if input.lowercased().hasSuffix(".torrent"), FileManager.default.fileExists(atPath: input) { return [input] }
        return extract(from: input)
    }

    private static func extract(from text: String) -> [String] {
        let pattern = #"(magnet:\?[^\s"'<>]+|ed2k://[^\s"'<>]+|https?://[^\s"'<>]+)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        return matches.enumerated().compactMap { index, match in
            var s = ns.substring(with: match.range)
                .trimmingCharacters(in: CharacterSet(charactersIn: "）)】》」』,，。.;；!！"))
            if let url = baiduShareURL(s) ?? quarkShareURL(s) ?? alipanShareURL(s) ?? xunleiShareURL(s),
               var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
               sharePasscode(in: url) == nil {
                let start = NSMaxRange(match.range)
                let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
                let tail = ns.substring(with: NSRange(location: start, length: min(end - start, 160)))
                if let pattern = try? NSRegularExpression(pattern: #"(?s)^.{0,80}?(?:提取码|访问码|密码|口令)\s*[:：]?\s*([A-Za-z0-9]{4})(?![A-Za-z0-9])"#),
                   let code = pattern.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
                   let range = Range(code.range(at: 1), in: tail) {
                    parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "pwd", value: String(tail[range]))]
                    s = parts.string ?? s
                }
            }
            return seen.insert(s).inserted ? s : nil
        }
    }
}

enum Category: String, CaseIterable, Identifiable {
    case movie = "电影", video = "视频", cloud = "网盘", other = "其他文件"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .movie: "film"
        case .video: "play.rectangle"
        case .cloud: "cloud"
        case .other: "doc"
        }
    }
}

enum Folders {
    static let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    /// 三类默认位置，偏好设置里可改（存 UserDefaults 的 dir.movie / dir.video / dir.other）
    static var movies: URL { custom("dir.movie") ?? downloads }
    static var videos: URL { custom("dir.video") ?? downloads }   // 10-28 用户定：视频网站的直接放「下载」，不单建「视频」
    static var others: URL { custom("dir.other") ?? downloads }
    private static func custom(_ key: String) -> URL? { UserDefaults.standard.string(forKey: key).map { URL(fileURLWithPath: $0) } }
    /// 界面上说的位置名：移动硬盘 › movies、下载、下载 › 某文件夹
    static func displayName(_ d: URL) -> String {
        if d == downloads { return L("下载") }
        if d.deletingLastPathComponent() == downloads { return "下载 › " + d.lastPathComponent }
        let c = d.pathComponents
        if c.count > 3, c[1] == "Volumes" { return c[2] + " › " + d.lastPathComponent }  // 其他硬盘：盘名 › 文件夹
        return FileManager.default.displayName(atPath: d.path)
    }

    static func directory(for kind: LinkKind) -> URL {
        switch kind {
        case .magnet, .torrentFile, .ed2k: movies
        case .videoSite: videos
        case .http: others
        }
    }
}

/// 种子里该勾哪些文件：主视频（最大的那个）＋ 体积相近的其他视频（剧集合集）＋ 字幕。
/// 样片、海报、同一部片的低清副本、说明文件都不下。没有视频的种子全选。
enum FileSelection {
    static let videoExt: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "ts", "m2ts", "webm", "wmv", "flv", "rmvb", "mpg", "mpeg", "ogv"]
    static let subtitleExt: Set<String> = ["srt", "ass", "ssa", "sub", "idx", "vtt", "sup"]

    static func pick(_ files: [EngineTask.Meta.File]) -> [Int]? {
        let ext = files.map { ($0.name as NSString).pathExtension.lowercased() }
        let videos = files.indices.filter { videoExt.contains(ext[$0]) && !isSample(files[$0].name) }
        guard let biggest = videos.map({ files[$0].size }).max(), biggest > 0 else { return nil }
        let big = videos.filter { Double(files[$0].size) >= Double(biggest) * 0.4 }
        // 同一部片的多个格式/码率（Jungle_Book.avi / .mp4 / _512kb.mp4）只留一个；剧集文件名各不相同，照样全留
        let keepVideos = Dictionary(grouping: big) { stem(files[$0].name) }.values.compactMap { group in
            group.max { (rank(ext[$0]), files[$0].size) < (rank(ext[$1]), files[$1].size) }
        }
        let subs = files.indices.filter { subtitleExt.contains(ext[$0]) }
        let picked = (keepVideos + subs).sorted()
        return picked.count == files.count ? nil : picked
    }

    /// 去掉扩展名和码率/画质后缀，用来判断是不是同一部片的不同版本
    private static func stem(_ name: String) -> String {
        var n = ((name as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        n = n.replacingOccurrences(of: #"[._\- ]?(512kb|256kb|1024kb|hq|lq|ia|low|high)$"#, with: "", options: .regularExpression)
        return n
    }

    /// 格式偏好：mp4/mkv 兼容最好，其次 avi/mov 等，ogv/webm/flv 最后
    private static func rank(_ ext: String) -> Int {
        switch ext {
        case "mp4", "mkv", "m4v": 3
        case "mov", "avi", "ts", "m2ts", "mpg", "mpeg", "wmv", "rmvb": 2
        default: 1
        }
    }

    private static func isSample(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("sample") || n.contains("预告") || n.contains("trailer")
    }
}

extension Int64 {
    /// 1.09 GB / 680 MB / 42 KB
    var bytesText: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.isAdaptive = true
        return f.string(fromByteCount: self).replacingOccurrences(of: "字节", with: "B")
    }
    var speedText: String { self < 1024 ? "0 KB/s" : bytesText + "/s" }
}

func remainingText(_ seconds: Double) -> String {
    // 极慢或无稳定速度时不显示荒谬的剩余时间，也避免浮点转整数溢出。
    guard seconds.isFinite, seconds > 0, seconds < 7 * 24 * 3600 else { return "" }
    let s = max(1, Int(seconds.rounded(.up)))
    if s < 60 { return String(localized: "剩余 \(s) 秒") }
    if s < 3600 { return String(localized: "剩余 \(s / 60) 分钟") }
    return String(localized: "剩余 \(s / 3600) 小时 \(s % 3600 / 60) 分")
}

/// 把发布名整理成人能读的片名：Conclave.2024.1080p.AMZN.WEBRip-GalaxyRG → Conclave 2024
enum PrettyTitle {
    private static let junk = try! NSRegularExpression(pattern:
        #"(?i)\b(2160p|1080p|720p|480p|4k|uhd|hdr10?\+?|dv|blu-?ray|bdrip|brrip|web-?dl|webrip|web|hdtv|hr-hdtv|dvdrip|remux|x26[45]|h\.?26[45]|hevc|avc|10bit|8bit|aac(2\.0)?|ac3|dts(-hd)?( ma)?|ddp?5\.1|dd2\.0|truehd|atmos|5\.1|7\.1|2\.0|amzn|nf|hmax|hbomax|ddp|dsnp|proper|repack|extended|remastered|imax|chs|cht|eng|chs-eng|中英双字|国英双语|双语字幕|esub|multi)\b"#)

    static func clean(_ raw: String) -> String {
        var s = raw
        for ext in FileSelection.videoExt where s.lowercased().hasSuffix("." + ext) { s = String(s.dropLast(ext.count + 1)) }
        s = s.replacingOccurrences(of: #"\[[^\]]*\]|【[^】]*】"#, with: " ", options: .regularExpression)  // [YTS.MX] 【电影天堂】
        if !s.contains(" ") { s = s.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ") }
        // 年份之后基本都是技术参数，截到年份（片名开头的数字不算，如「2001太空漫游」）
        let yearRe = try! NSRegularExpression(pattern: #"(?<![0-9])(19[2-9][0-9]|20[0-4][0-9])(?![0-9])"#)
        let full = NSRange(location: 0, length: (s as NSString).length)
        if let m = yearRe.matches(in: s, range: full).last(where: { $0.range.location > 0 }),
           let r = Range(m.range, in: s) {
            s = String(s[..<r.upperBound])
            s = s.replacingOccurrences(of: #"\(\s*([0-9]{4})$"#, with: "$1", options: .regularExpression)  // Dreams (1990 → Dreams 1990
        }
        let ns = s as NSString
        let hadJunk = junk.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
        s = junk.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        s = s.replacingOccurrences(of: #"\b[0-9]{3,4}[xX×][0-9]{3,4}\b"#, with: " ", options: .regularExpression)  // 1024X576
        if hadJunk { s = s.replacingOccurrences(of: #"-[^\s\-0-9][^\s\-]*$"#, with: "", options: .regularExpression) }  // 结尾的 -GalaxyRG / -人人影视制作
        s = s.replacingOccurrences(of: #"[\s\-\.]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\(\s*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-·.")))
        if !s.contains(" ") { s = s.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression) }  // JungleBook → Jungle Book
        if s == s.lowercased(), s.range(of: #"[a-z]"#, options: .regularExpression) != nil { s = s.capitalized }       // his girl friday → His Girl Friday
        return s.isEmpty ? raw : s
    }
}
