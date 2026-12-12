import CoreFoundation
import Foundation
import OSLog

/// The automated ASSRT/SubHD search-card and download-link rules are adapted
/// from MovieDownloadCore/SubtitleSearch.swift (movie-download 6cbc45f).
/// Playback reuse applies a separate, stricter release and timing check.
struct MovieSubtitleLookup: Sendable {
    struct Payload: Sendable {
        let data: Data
        let filename: String
    }

    typealias Fetch = @Sendable (URL, URL?) async -> Payload?
    var deadline: Duration = .seconds(3)
    var fetch: Fetch

    static let live = Self(fetch: fetchFromSite)

    struct Release: Equatable, Sendable {
        let signature: String
        let searchTitle: String

        init?(_ filename: String) {
            // Only scene-style release names with identity, medium and release group
            // participate. Titles such as “My tutorial 2026.mp4” stay local.
            let stem = filename.replacingOccurrences(
                of: #"(?i)(?:\.(?:mkv|mp4|mov|m4v|srt|ass|vtt|zip)|[ ._-]+(?:chs|cht|chi|zh-hans|zh-hant|zh-cn|zh-tw|zh&en|cht&eng|简体|繁体|中英双语|中文字幕))+$"#,
                with: "", options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let scene = #"(?i)^(.+?)[. _-]+((?:19|20)\d{2}|s\d{1,2}e\d{1,3})[. _-]+(.*(?:480p|576p|720p|1080p|2160p).*(?:web[. _-]?dl|webrip|web(?=[. _-])|bluray|blu-ray|bdrip|brrip|hdtv|dvdrip).*)-([a-z0-9]+)$"#
            guard let groups = Self.groups(scene, in: stem) else { return nil }
            let title = groups[1].replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard title.count >= 2, title.count <= 100 else { return nil }
            signature = stem.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: ".")
            searchTitle = title + " " + groups[2].uppercased()
        }

        fileprivate static func groups(_ pattern: String, in text: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            else { return nil }
            return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    enum Site: String, CaseIterable, Sendable {
        var label: String { self == .assrt ? "ASSRT" : "SubHD" }

        case assrt = "assrt.net"
        case subhd = "subhd.tv"

        func contains(_ url: URL) -> Bool {
            guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
            return host == rawValue || host.hasSuffix("." + rawValue)
        }

        func searchURL(_ title: String) -> URL? {
            guard let path = title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
            return URL(string: self == .assrt ? "https://assrt.net/sub/?searchword=" + path : "https://subhd.tv/search/" + path)
        }

        func isDetail(_ url: URL) -> Bool {
            contains(url) && url.path.range(of: self == .assrt ? #"^/xml/sub/\d+/\d+\.xml$"# : #"^/a/[a-zA-Z0-9]+$"#,
                                            options: .regularExpression) != nil
        }
    }

    private struct Candidate {
        let page: URL
        let direct: URL?
        let title: String
        let exact: Bool
    }

    struct DiscoveryCandidate: Equatable, Identifiable, Sendable {
        let site: Site
        let url: URL
        let title: String
        let matchesReleaseName: Bool
        var id: URL { url }
        var browserURL: URL? { site.isDetail(url) && url.query == nil && url.fragment == nil ? url : nil }
    }

    enum DiscoveryStatus: String, Equatable, Sendable {
        case found, noMatch, blocked, unavailable, timedOut
    }

    struct DiscoveryReport: Equatable, Sendable {
        let candidates: [DiscoveryCandidate]
        let status: [Site: DiscoveryStatus]
    }

    enum DiscoveryPage: Sendable { case html(Data), blocked, unavailable }
    typealias DiscoveryFetch = @Sendable (URL) async -> DiscoveryPage
    private enum DiscoveryEvent: Sendable {
        case finished(Site, [DiscoveryCandidate], DiscoveryStatus)
        case timeout
    }
    private static let discoveryLog = Logger(subsystem: "io.github.chenmozhe008.shandian", category: "subtitle-discovery")

    /// Manual lookup: query only the release's title and year/episode. Never
    /// request the subtitle file, use the automatic match result or adopt data.
    static func discover(_ release: Release, deadline: Duration = .seconds(3),
                         fetch: @escaping DiscoveryFetch = fetchDiscoveryPage) async -> DiscoveryReport {
        let (stream, emitter) = AsyncStream.makeStream(of: DiscoveryEvent.self)
        let timer = Task {
            do { try await Task.sleep(for: deadline); emitter.yield(.timeout) } catch {}
        }
        let workers = Site.allCases.map { site in
            Task.detached(priority: .utility) {
                let (candidates, status) = await discover(on: site, release: release, fetch: fetch)
                emitter.yield(.finished(site, candidates, status))
            }
        }
        defer {
            timer.cancel()
            workers.forEach { $0.cancel() }
            emitter.finish()
        }
        var states: [Site: DiscoveryStatus] = [:]
        var rows: [DiscoveryCandidate] = []
        for await event in stream {
            if case .finished(let site, let candidates, let status) = event {
                states[site] = status
                rows.append(contentsOf: candidates)
                if states.count == Site.allCases.count { break }
            } else {
                break
            }
        }
        for site in Site.allCases {
            let status = states[site] ?? .timedOut
            states[site] = status
            if !Task.isCancelled {
                discoveryLog.info("provider=\(site.label, privacy: .public) result=\(status.rawValue, privacy: .public)")
            }
        }
        rows.sort {
            if $0.matchesReleaseName != $1.matchesReleaseName { return $0.matchesReleaseName }
            if $0.site != $1.site { return $0.site.rawValue < $1.site.rawValue }
            return $0.url.absoluteString < $1.url.absoluteString
        }
        return DiscoveryReport(candidates: rows, status: states)
    }

    private static func discover(on site: Site, release: Release,
                                 fetch: DiscoveryFetch) async -> ([DiscoveryCandidate], DiscoveryStatus) {
        guard let query = site.searchURL(release.searchTitle) else { return ([], .noMatch) }
        switch await fetch(query) {
        case .blocked: return ([], .blocked)
        case .unavailable: return ([], .unavailable)
        case .html(let bytes):
            guard bytes.count <= 1_000_000, let text = String(data: bytes, encoding: .utf8),
                  text.range(of: #"<(?:html|a|div|body)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            else { return ([], .unavailable) }
            guard readableHTML(bytes) != nil else { return ([], .blocked) }
            let candidates = links(text, site: site, base: query, release: release, discovery: true).map {
                DiscoveryCandidate(site: site, url: $0.page, title: $0.title, matchesReleaseName: $0.exact)
            }.filter { $0.browserURL != nil }
            return (candidates, candidates.isEmpty ? .noMatch : .found)
        }
    }


    private static func links(_ html: String, site: Site, base: URL, release: Release, discovery: Bool = false) -> [Candidate] {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)<a\b([^>]*)>(.*?)</a>"#) else { return [] }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var seen: Set<URL> = []
        var found: [Candidate] = []
        for match in matches.prefix(discovery ? 140 : matches.count) {
            guard let attributes = Range(match.range(at: 1), in: html),
                  let inner = Range(match.range(at: 2), in: html),
                  let href = attribute("href", in: String(html[attributes])),
                  let page = URL(string: href, relativeTo: base)?.absoluteURL,
                  site.isDetail(page) else { continue }
            let title = attribute("title", in: String(html[attributes])) ?? plainText(String(html[inner]))
            // The search card can prefix the exact key with a localized display
            // title. This only nominates a page, never validates its payload.
            let exact = matchesSearchTitle(title, release: release)
            guard exact || (discovery && relatedSearchTitle(title, release: release)) else { continue }
            if discovery && (page.query != nil || page.fragment != nil) { continue }
            guard seen.insert(page).inserted else { continue }
            let start = inner.upperBound
            let end = html.index(start, offsetBy: 3500, limitedBy: html.endIndex) ?? html.endIndex
            let tail = String(html[start..<end])
            let direct = !discovery && site == .assrt
                ? downloadURL(tail.components(separatedBy: "class=\"subitem\"")[0], site: site, base: page) : nil
            let displayTitle = String(title.prefix(180))
                .unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            found.append(Candidate(page: page, direct: direct, title: String(String.UnicodeScalarView(displayTitle)), exact: exact))
            if !discovery && found.count == 2 { break }
        }
        return discovery ? Array((found.filter(\.exact) + found.filter { !$0.exact }).prefix(3)) : found
    }

    /// Only search results may carry a localized display title before the release key.
    /// Never use this narrower discovery rule to validate downloadable file names or ZIP members.
    static func matchesSearchTitle(_ title: String, release: Release) -> Bool {
        if Release(title)?.signature == release.signature { return true }
        guard let groups = Release.groups(#"^([\p{Han}]{2,16})[.·：:]\s*(.+)$"#, in: title),
              !["加长", "未删", "删减", "重剪", "导演", "修复版", "剧场", "重制", "剪辑版", "加料"].contains(where: groups[1].contains)
        else { return false }
        return Release(groups[2])?.signature == release.signature
    }

    private static func relatedSearchTitle(_ title: String, release: Release) -> Bool {
        // Related = a separately parsed release of the same title + year/episode,
        // not a fuzzy substring, an arbitrary web link, or an auto-use vote.
        let candidates = [title] + (Release.groups(#"^[\p{Han}]{2,16}[.·：:]\s*(.+)$"#, in: title).map { [$0[1]] } ?? [])
        func stem(_ s: String) -> [String] {
            s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        }
        return candidates.contains { version in
            guard let parsed = Release(version) else { return false }
            return stem(parsed.searchTitle) == stem(release.searchTitle)
        }
    }

    private static func attribute(_ name: String, in html: String) -> String? {
        guard let groups = Release.groups(#"(?is)\b"# + name + #"\s*=\s*(?:"([^"]*)"|'([^']*)')"#, in: html) else { return nil }
        return plainText(groups[1].isEmpty ? groups[2] : groups[1])
    }

    private static func plainText(_ html: String) -> String {
        html.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func downloadURL(_ html: String, site: Site, base: URL) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)(?:href\s*=\s*|location\.href\s*=\s*)["']([^"']+)["']"#) else { return nil }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let value = Range(match.range(at: 1), in: html),
                  let url = URL(string: plainText(String(html[value])), relativeTo: base)?.absoluteURL,
                  site.contains(url), ["srt", "vtt", "ass", "zip"].contains(url.pathExtension.lowercased())
            else { continue }
            return url
        }
        return nil
    }

    private static func readableHTML(_ data: Data) -> String? {
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        let lower = html.lowercased()
        guard !["just a moment", "cf_chl_opt", "yunsuoautojump", "请输入验证码", "安全验证"].contains(where: lower.contains) else { return nil }
        return html
    }

    private enum Event: Sendable { case finished([SubtitlePolisher.Cue]?); case timeout }

    func matchedChinese(for video: URL, source: [SubtitlePolisher.Cue]) async -> [SubtitlePolisher.Cue]? {
        guard let release = Release(video.lastPathComponent), source.count >= 3, !Task.isCancelled else { return nil }
        let (stream, emitter) = AsyncStream.makeStream(of: Event.self)
        let ticker = Task {
            do {
                try await Task.sleep(for: deadline)
                emitter.yield(.timeout)
            } catch {}
        }
        let workers = Site.allCases.map { site in
            Task.detached(priority: .utility) {
                let matched = await match(site: site, release: release, source: source)
                emitter.yield(.finished(matched))
            }
        }
        defer {
            ticker.cancel()
            workers.forEach { $0.cancel() }
            emitter.finish()
        }
        var remaining = workers.count
        for await event in stream {
            switch event {
            case .timeout: return nil
            case .finished(let cues):
                if let cues { return cues }
                remaining -= 1
                if remaining == 0 { return nil }
            }
        }
        return nil
    }

    private func match(site: Site, release: Release, source: [SubtitlePolisher.Cue]) async -> [SubtitlePolisher.Cue]? {
        guard let search = site.searchURL(release.searchTitle),
              let results = await fetch(search, nil),
              let page = Self.readableHTML(results.data) else { return nil }
        for candidate in Self.links(page, site: site, base: search, release: release) {
            guard !Task.isCancelled else { return nil }
            var address = candidate.direct
            if address == nil, let detail = await fetch(candidate.page, nil),
               let html = Self.readableHTML(detail.data) {
                address = Self.downloadURL(html, site: site, base: candidate.page)
            }
            guard let address, let payload = await fetch(address, candidate.page), !Task.isCancelled else { continue }
            let ext = (payload.filename as NSString).pathExtension.lowercased()
            let files: [Payload]
            if ext == "zip" || payload.data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
                files = Self.zipSubtitles(payload.data, release: release)
            } else {
                // Both the result title and an explicit payload release must
                // agree. Recording only a generic file name supplies no evidence.
                guard Release(payload.filename)?.signature == release.signature else { continue }
                files = [payload]
            }
            for file in files {
                guard !Task.isCancelled, let content = Self.subtitleText(file.data) else { continue }
                let fileExtension = (file.filename as NSString).pathExtension.lowercased()
                let cues = SubtitlePolisher.parseChineseSubtitleTrack(content, fileExtension: fileExtension)
                if let aligned = SubtitlePolisher.alignedChineseSubtitle(cues, with: source) { return aligned }
            }
        }
        return nil
    }

    private static func subtitleText(_ data: Data) -> String? {
        guard data.count <= 800_000 else { return nil }
        let chineseEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let isUTF16 = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
        let text = (isUTF16 ? String(data: data, encoding: .utf16) : String(data: data, encoding: .utf8))
            ?? String(data: data, encoding: chineseEncoding)
        guard let text, !text.lowercased().prefix(1000).contains("<html") else { return nil }
        return text
    }

    private static func zipSubtitles(_ data: Data, release: Release) -> [Payload] {
        guard data.count <= 2_000_000 else { return [] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = folder.appendingPathComponent("subtitles.zip")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch { return [] }
        defer { try? FileManager.default.removeItem(at: folder) }
        guard (try? data.write(to: archive)) != nil,
              let names = runUnzip(["-Z", "-1", archive.path], maximumBytes: 32_000),
              let list = String(data: names, encoding: .utf8) else { return [] }
        // Only a safe literal root member can be sent to unzip. Do not extract
        // an archive onto the filesystem or allow member globs.
        let members = list.components(separatedBy: .newlines).filter { member in
            member.range(of: #"^[\p{L}\p{N} ._()+-]+\.(?i:srt|ass|vtt)$"#, options: .regularExpression) != nil
                && !member.hasPrefix("-") && Release(member)?.signature == release.signature
        }
        return members.prefix(2).compactMap { name in
            runUnzip(["-p", archive.path, name], maximumBytes: 800_000).map { Payload(data: $0, filename: name) }
        }
    }

    private static func runUnzip(_ arguments: [String], maximumBytes: Int) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do {
            try process.run()
            var data = Data()
            while let bytes = try pipe.fileHandleForReading.read(upToCount: 8192), !bytes.isEmpty {
                if Task.isCancelled || data.count + bytes.count > maximumBytes {
                    process.terminate()
                    return nil
                }
                data.append(bytes)
            }
            process.waitUntilExit()
            return process.terminationStatus == 0 ? data : nil
        } catch {
            if process.isRunning { process.terminate() }
            return nil
        }
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let site = task.originalRequest?.url.flatMap { original in Site.allCases.first { $0.contains(original) } }
            completionHandler(request.url.flatMap { site?.contains($0) == true ? request : nil })
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private static let discoverySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private static func fetchDiscoveryPage(_ url: URL) async -> DiscoveryPage {
        guard let site = Site.allCases.first(where: { $0.contains(url) }) else { return .unavailable }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await discoverySession.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  let finalURL = response.url, site.contains(finalURL) else { return .blocked }
            let code = http.statusCode
            if (300..<400).contains(code) || [401, 402, 403, 407, 429, 451].contains(code) { return .blocked }
            guard (code == 200 || code == 503), response.mimeType?.lowercased() == "text/html",
                  response.expectedContentLength <= 1_000_000 else { return .unavailable }
            var data = Data()
            for try await byte in bytes {
                if Task.isCancelled || data.count >= 1_000_000 { return .unavailable }
                data.append(byte)
            }
            return code == 503 && readableHTML(data) != nil ? .unavailable : .html(data)
        } catch { return .unavailable }
    }

    private static func fetchFromSite(_ url: URL, referer: URL?) async -> Payload? {
        guard let site = Site.allCases.first(where: { $0.contains(url) }) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let finalURL = response.url, site.contains(finalURL),
                  response.expectedContentLength <= 2_000_000 else { return nil }
            var data = Data()
            for try await byte in bytes {
                if Task.isCancelled || data.count >= 2_000_000 { return nil }
                data.append(byte)
            }
            return Payload(data: data, filename: response.suggestedFilename ?? url.lastPathComponent)
        } catch { return nil }
    }
}
