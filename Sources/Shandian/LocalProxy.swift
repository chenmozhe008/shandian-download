import Foundation

/// 不假定用户安装了任何代理工具。未检测到可用系统代理时不注入个人端口。
enum LocalProxy {
    struct Route: Sendable {
        let endpoint: URL?
        init(_ settings: [String: Any] = [:]) {
            for key in ["HTTPS", "HTTP"] {
                guard (settings[key + "Enable"] as? Int) == 1,
                      let host = settings[key + "Proxy"] as? String, !host.isEmpty,
                      !host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }),
                      let port = settings[key + "Port"] as? Int, (1...65535).contains(port)
                else { continue }
                var c = URLComponents()
                c.scheme = "http"; c.host = host; c.port = port
                guard let url = c.url, url.host != nil, url.port == port else { continue }
                endpoint = url
                return
            }
            endpoint = nil
        }

        func checked(_ probe: (URL) async -> Bool) async -> Route {
            guard let endpoint, await probe(endpoint) else { return Route() }
            return self
        }

        var sessionDictionary: [AnyHashable: Any] {
            guard let host = endpoint?.host, let port = endpoint?.port else { return [:] }
            return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                    "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
        }

        func engineRequest(for link: String) -> [String: Any] {
            guard LocalProxy.isOverseas(link), let host = endpoint?.host, let port = endpoint?.port else {
                return ["mode": "none"]
            }
            return ["mode": "custom", "scheme": "http", "host": "\(host):\(port)", "usr": "", "pwd": ""]
        }

        var arguments: [String] { endpoint.map { ["--proxy", $0.absoluteString] } ?? [] }
        func arguments(for link: String) -> [String] { LocalProxy.isOverseas(link) ? arguments : [] }
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var detected = Route()
    private static var route: Route { lock.withLock { detected } }

    private static func systemRoute() -> Route {
        Route(CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:])
    }

    /// 仅返回布尔状态供脱敏诊断使用，绝不暴露代理地址或端口。
    static var isSystemProxyEnabled: Bool { systemRoute().endpoint != nil }

    /// YouTube 进程每次启动时都重新读取系统配置，不使用过期的端口。
    static func youtubeYtdlpArguments() -> [String] { systemRoute().arguments }

    /// Preview metadata should use the same current route as the video, even before background route detection runs.
    static func youtubePreviewRoute(system: Route, env: [String: String]) -> Route {
        if system.endpoint != nil { return system }
        for key in ["https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY"] {
            guard let raw = env[key], let proxy = URLComponents(string: raw),
                  proxy.scheme?.lowercased() == "http", proxy.user == nil, proxy.password == nil,
                  proxy.query == nil, proxy.fragment == nil, proxy.path.isEmpty || proxy.path == "/",
                  let host = proxy.host, !host.isEmpty, let port = proxy.port, (1...65535).contains(port)
            else { continue }
            return Route(["HTTPSProxy": host, "HTTPSPort": port, "HTTPSEnable": 1])
        }
        return system
    }

    static var youtubePreviewSessionDictionary: [AnyHashable: Any] {
        youtubePreviewRoute(system: systemRoute(), env: ProcessInfo.processInfo.environment).sessionDictionary
    }

    static func check() async {
        let checked = await systemRoute().checked { endpoint in
            var req = URLRequest(url: endpoint)
            req.timeoutInterval = 1.5
            let cfg = URLSessionConfiguration.ephemeral
            cfg.connectionProxyDictionary = [:]
            return (try? await URLSession(configuration: cfg).data(for: req)) != nil
        }
        lock.withLock { detected = checked }
    }

    static var sessionDictionary: [AnyHashable: Any] { route.sessionDictionary }
    static func sessionDictionary(for link: String) -> [AnyHashable: Any] { isOverseas(link) ? sessionDictionary : [:] }
    static func engineRequest(for link: String) -> [String: Any] { route.engineRequest(for: link) }
    static func ytdlpArguments(for link: String) -> [String] { route.arguments(for: link) }

    /// 国内站点：后缀命中就直连。没列到的境外站交给 Clash 规则再判断一次，国内 IP 仍会直连
    static let domesticSuffixes = [
        ".cn", "baidu.com", "bdstatic.com", "bcebos.com", "baidupcs.com", "aliyun.com", "aliyuncs.com", "alicdn.com", "aliyundrive.com", "alipan.com",
        "quark.cn", "qq.com", "gtimg.com", "myqcloud.com", "tencent-cloud.com", "weiyun.com", "163.com", "126.net", "netease.com",
        "bilibili.com", "bilivideo.com", "bilivideo.cn", "hdslb.com", "b23.tv", "weibo.com", "sinaimg.cn", "sina.com",
        "douyin.com", "douyinvod.com", "douyincdn.com", "zjcdn.com", "amemv.com", "snssdk.com", "ixigua.com", "bytedance.com", "byteimg.com", "volces.com", "xiaohongshu.com", "xhscdn.com",
        "kuaishou.com", "kwaicdn.com", "kwimgs.com", "yximgs.com", "iqiyi.com", "youku.com", "mgtv.com", "sohu.com", "xunlei.com", "115.com", "123pan.com", "lanzou.com", "lanzoui.com",
        "huaweicloud.com", "myhuaweicloud.com", "ctyun.cn", "jd.com", "taobao.com", "tmall.com", "zhihu.com", "csdn.net", "gitee.com",
        "dytt89.com", "btsj6.com",
    ]

    /// 请求根本没连上（不是服务器拒绝）：境外服务多半是当前网络访问不到
    nonisolated static func isUnreachable(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
                .secureConnectionFailed, .notConnectedToInternet].contains(error.code)
    }

    /// 不在国内名单里的站。连不上时靠它决定要不要提示科学上网
    static func isOverseas(_ link: String) -> Bool {
        guard let host = URL(string: link)?.host?.lowercased() else { return false }
        if host == "localhost" || host.hasPrefix("127.") || host.hasPrefix("192.168.") || host.hasPrefix("10.") { return false }
        return !domesticSuffixes.contains { host == $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) || host.hasSuffix($0.hasPrefix(".") ? $0 : "." + $0) }
    }
}
