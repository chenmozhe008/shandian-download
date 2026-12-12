import Foundation
import Testing
@testable import Shandian

struct SubtitleDiscoveryTests {
    private typealias Lookup = MovieSubtitleLookup
    private static let name = "Disclaimer.S01E06.1080p.ATVP.WEB-DL.DDP5.1.H264-NTb"

    private actor Trace {
        var urls: [URL] = []
        func append(_ url: URL) { urls.append(url) }
    }

    @Test func discoveryQueriesByTitleAndEpisodeOnlyAndNeverDownloads() async throws {
        let release = try #require(Lookup.Release(Self.name + ".mkv"))
        let html = """
        <html>
          <a title="免责声明.Disclaimer.S01E06.1080p.ATVP.WEB-DL.DDP5.1.H264-NTb" href="/xml/sub/101/101001.xml">correct</a>
          <a title="Disclaimer.S01E06.720p.ATVP.WEB-DL.H264-DIFFERENT" href="/xml/sub/101/101002.xml">related</a>
          <a title="Disclaimer.S01E05.1080p.ATVP.WEB-DL.DDP5.1.H264-NTb" href="/xml/sub/101/101003.xml">bad episode</a>
          <a title="False Disclaimer.S01E06.1080p.ATVP.WEB-DL.DDP5.1.H264-NTb" href="/xml/sub/101/101004.xml">other title</a>
          <a title="\(Self.name)" href="http://assrt.net/xml/sub/101/101005.xml">HTTP</a>
          <a title="\(Self.name)" href="https://assrt.net.evil.invalid/xml/sub/101/101006.xml">cross-site</a>
          <a title="\(Self.name)" href="https://assrt.net@evil.invalid/xml/sub/101/101007.xml">userinfo</a>
          <a title="\(Self.name)" href="https://me:secret@assrt.net/xml/sub/101/101008.xml">userinfo on provider</a>
          <a title="\(Self.name)" href="https://assrt.net:444/xml/sub/101/101009.xml">other port</a>
          <a title="\(Self.name)" href="/xml/sub/101/101010.xml?open=https://evil.invalid">query</a>
          <a title="\(Self.name)" href="/download/actual.srt">subtitle file</a>
          <a title="\(Self.name)" href="/xml/sub/101/101001.xml">duplicate</a>
        </html>
        """
        let trace = Trace()
        let result = await Lookup.discover(release, fetch: { url in
            await trace.append(url)
            return url.host == "assrt.net" ? .html(Data(html.utf8)) : .blocked
        })
        #expect(result.status[.assrt] == .found)
        #expect(result.status[.subhd] == .blocked)
        #expect(result.candidates.map { $0.browserURL?.path } == ["/xml/sub/101/101001.xml", "/xml/sub/101/101002.xml"])
        #expect(result.candidates.map(\.matchesReleaseName) == [true, false])
        let requests = await trace.urls
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { url in
            url.scheme == "https" && (url.query?.removingPercentEncoding == "searchword=Disclaimer S01E06"
                  || url.path == "/search/Disclaimer S01E06") && !url.absoluteString.contains("1080p")
        })
    }

    @Test func discoveryDistinguishesNoResultFromFailureAndChallenge() async throws {
        let release = try #require(Lookup.Release(Self.name + ".mkv"))
        let empty = await Lookup.discover(release, fetch: {
            $0.host == "assrt.net" ? .html(Data("<html><body>No matching release</body></html>".utf8)) : .unavailable
        })
        #expect(empty.status == [.assrt: .noMatch, .subhd: .unavailable])
        let challenge = await Lookup.discover(release, fetch: { _ in
            .html(Data("<html>Just a moment. 请输入验证码</html>".utf8))
        })
        #expect(challenge.status == [.assrt: .blocked, .subhd: .blocked])
        #expect(challenge.candidates.isEmpty)
    }

    @Test func discoveryReturnsReadySitesWithoutWaitingForLateResponses() async throws {
        let release = try #require(Lookup.Release(Self.name + ".mkv"))
        let start = ContinuousClock.now
        let report = await Lookup.discover(release, deadline: .milliseconds(45), fetch: { url in
            if url.host == "assrt.net" {
                return .html(Data("<html><a href='/xml/sub/99/99001.xml' title='\(Self.name)'>Result</a></html>".utf8))
            }
            await withCheckedContinuation { c in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { c.resume() }
            }
            return .html(Data("<html>late</html>".utf8))
        })
        #expect(start.duration(to: .now) < .milliseconds(900))
        #expect(report.status == [.assrt: .found, .subhd: .timedOut])
        #expect(report.candidates.count == 1)
    }

    @Test func unrelatedYearsAndTutorialsAreNotRecognizedAsCandidates() async throws {
        #expect(Lookup.Release("My tutorial 2026.mp4") == nil)
        let release = try #require(Lookup.Release("Sample.Film.2025.1080p.WEB-DL.H264-X.mkv"))
        let report = await Lookup.discover(release, fetch: { url in
            if url.host != "subhd.tv" { return .unavailable }
            let html = """
            <html><a href="/a/AA00" title="Sample.Film.2024.1080p.WEB-DL.H264-X">wrong year</a>
            <a href="/a/BB00" title="Sample.Film.2025.720p.WEB-DL.H264-X">related release</a></html>
            """
            return .html(Data(html.utf8))
        })
        #expect(report.candidates.count == 1)
        #expect(report.candidates.first?.browserURL?.path == "/a/BB00")
        #expect(report.candidates.first?.matchesReleaseName == false)
    }
}
