import Foundation
import Testing
@testable import Shandian

struct SubtitleTerminologyTests {
    @Test func repeatedIntroducedSpellingUsesTitleWithoutChangingUnrelatedWords() throws {
        let title = "Today, we’re launching Wondy - the powerful learning assistant"
        let cues = ["Today we're launching Wandi.", "And with Wandi you can do three things.",
                    "It's a powerful learning assistant on Wondering."]
        let hint = try #require(SubtitleTerminology.titleSpelling(title: title, cues: cues))
        #expect(hint.glossaryLine == "Wandi = Wondy")
        #expect(hint.applying(to: "在 Wandi 里学习", source: cues[1]) == "在 Wondy 里学习")
        #expect(hint.applying(to: "WandiTogether", source: cues[1]) == "WandiTogether")
        #expect(hint.applying(to: "Wondering", source: cues[2]) == "Wondering")
        #expect(SubtitleTerminology.titleSpelling(title: "An unrelated documentary", cues: cues) == nil)
        #expect(SubtitleTerminology.titleSpelling(title: title, cues: [cues[0]]) == nil)
        #expect(SubtitleTerminology.titleSpelling(title: title, cues: cues + ["We're introducing Wandy.", "Try Wandy."]) == nil)
    }

    @Test func lookupUsesOneBoundedQueryAndRejectsUnverifiedPages() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TerminologyURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let input = ["the entire transcript ends here", "https://example.org", "World Trade Organization",
                     "Test Ambiguity", "Wrong Language", "Unknown Entry", "Never Queried"]
        #expect(SubtitleTerminology.queryTerms(input) == ["World Trade Organization", "Test Ambiguity", "Wrong Language", "Unknown Entry"])
        let matches = await SubtitleTerminology.lookup(input, session: session)
        #expect(matches.map(\.glossaryLine) == ["World Trade Organization = 世界贸易组织"])
        #expect(matches.first?.sourceURL?.absoluteString == "https://en.wikipedia.org/?curid=33873")
        #expect(await SubtitleTerminology.lookup(["Test Timeout"], session: session).isEmpty)
        #expect(await SubtitleTerminology.lookup(["there are only whole sentences here"], session: session).isEmpty)
    }

    @Test func absentLookupPreferenceFromExistingSettingsKeepsItOff() throws {
        let config = SubtitlePolishConfig()
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        #expect(object["verifiesPublicSubtitleTerms"] == nil)
        let decoded = try JSONDecoder().decode(SubtitlePolishConfig.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.verifiesPublicSubtitleTerms != true)
    }
}

private final class TerminologyURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "en.wikipedia.org",
              let titles = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "titles" })?.value
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if titles == "Test Timeout" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        guard titles == "World Trade Organization|Test Ambiguity|Wrong Language|Unknown Entry",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data = Data(#"""
          {"query":{"pages":[
            {"pageid":33873,"ns":0,"title":"World Trade Organization","langlinks":[{"lang":"zh","title":"世界贸易组织"}]},
            {"pageid":2,"ns":0,"title":"Test Ambiguity","pageprops":{"disambiguation":""},"langlinks":[{"lang":"zh","title":"不会采用"}]},
            {"pageid":3,"ns":0,"title":"Wrong Language","langlinks":[{"lang":"de","title":"错误语言"}]},
            {"ns":0,"title":"Unknown Entry","missing":true}
          ]}}
        """#.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
