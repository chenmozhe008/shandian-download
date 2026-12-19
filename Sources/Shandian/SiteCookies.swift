import Foundation

/// 抖音、小红书、新片厂、Vimeo 等站点不登录拿不到视频地址。用户在浏览器里登录着，浏览器扩展下载时把这些站点的 Cookie 一起带来，
/// 存成 yt-dlp 认的 cookies.txt（每家一个，600 权限，只给本机 yt-dlp 用），下载时带上。
enum SiteCookies {
    static let domains = ["douyin.com", "iesdouyin.com", "xiaohongshu.com", "xhslink.com", "xinpianchang.com", "vimeo.com"]

    static func site(of link: String) -> String? {
        guard let host = URL(string: link)?.host?.lowercased() else { return nil }
        if host == "douyin.com" || host.hasSuffix(".douyin.com") { return "douyin" }
        if host == "xiaohongshu.com" || host.hasSuffix(".xiaohongshu.com") || host == "xhslink.com" || host.hasSuffix(".xhslink.com") { return "xhs" }
        if host == "xinpianchang.com" || host.hasSuffix(".xinpianchang.com") { return "xpc" }   // 新片厂有防爬检查，带上浏览器里过了检查的 Cookie
        if host == "vimeo.com" || host.hasSuffix(".vimeo.com") { return "vimeo" }   // Vimeo 网页接口现要求登录态 Cookie
        return nil
    }

    static func file(for site: String) -> URL { EngineConfig.supportDir.appendingPathComponent("cookies-\(site).txt") }
    static var youtubeFile: URL { file(for: "youtube") }
    static var hasYouTubeCookies: Bool { FileManager.default.fileExists(atPath: youtubeFile.path) }
    static func clearYouTube() { try? FileManager.default.removeItem(at: youtubeFile) }

    /// 仅在用户显式开启 YouTube 登录态辅助且已同步本机登录态时，作为人机验证失败后的兜底参数返回。
    static func youtubeFallbackArguments() -> [String] {
        guard Prefs.youtubeLoginAssist, hasYouTubeCookies else { return [] }
        return ["--cookies", youtubeFile.path]
    }

    /// 扩展传来的 Cookie：[{domain, path, secure, expires, name, value}]
    static func save(_ cookies: [[String: Any]], for link: String) {
        let targetSite: String
        if VideoSiteRunner.isYouTube(link) {
            guard Prefs.youtubeLoginAssist else { return }
            targetSite = "youtube"
        } else if let s = site(of: link) {
            targetSite = s
        } else {
            return
        }
        guard !cookies.isEmpty else { return }
        var lines = ["# Netscape HTTP Cookie File", "# 闪电全能下载：浏览器扩展带来的登录信息，供 yt-dlp 使用"]
        for c in cookies {
            guard let name = c["name"] as? String, let value = c["value"] as? String, var domain = c["domain"] as? String else { continue }
            if !domain.hasPrefix(".") { domain = "." + domain }
            let expiry = Int((c["expires"] as? Double) ?? Date().addingTimeInterval(86400 * 30).timeIntervalSince1970)
            lines.append([domain, "TRUE", c["path"] as? String ?? "/", (c["secure"] as? Bool ?? false) ? "TRUE" : "FALSE", "\(expiry)", name, value]
                .joined(separator: "\t"))
        }
        let f = file(for: targetSite)
        if let data = (lines.joined(separator: "\n") + "\n").data(using: .utf8) { try? PrivateFile.write(data, to: f) }
    }

    static func ytdlpArguments(for link: String) -> [String] {
        guard let site = site(of: link) else { return [] }
        let f = file(for: site)
        return FileManager.default.fileExists(atPath: f.path) ? ["--cookies", f.path] : []
    }
}
