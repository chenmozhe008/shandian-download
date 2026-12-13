import Foundation

enum SubtitleTerminology {
    struct TitleSpelling: Equatable, Sendable {
        let heard: String
        let preferred: String

        var glossaryLine: String { "\(heard) = \(preferred)" }

        func applying(to translation: String, source: String) -> String {
            guard SubtitleTerminology.containsTerm(heard, in: source) else { return translation }
            let word = NSRegularExpression.escapedPattern(for: heard)
            return translation.replacingOccurrences(of: #"(?<![A-Za-z0-9_])"# + word + #"(?![A-Za-z0-9_])"#,
                                                    with: preferred, options: [.regularExpression, .caseInsensitive])
        }
    }

    struct Reference: Equatable, Sendable {
        let original: String
        let preferred: String
        let pageID: Int

        var glossaryLine: String { "\(original) = \(preferred)" }
        var sourceURL: URL? { URL(string: "https://en.wikipedia.org/?curid=\(pageID)") }
    }

    private struct WikipediaResult: Decodable {
        struct Query: Decodable {
            struct Page: Decodable {
                struct Link: Decodable { let lang: String; let title: String }
                let pageid: Int?
                let ns: Int
                let title: String
                let pageprops: [String: String]?
                let langlinks: [Link]?
            }
            let pages: [Page]
        }
        let query: Query?
    }

    /// Prefer a spelling from an explicit product introduction in the local title.
    /// Require the transcript to introduce the near-match by name and use it again.
    static func titleSpelling(title: String, cues: [String]) -> TitleSpelling? {
        func introducedName(_ text: String) -> String? {
            let pattern = #"\b(?i:launching|introducing)\s+([A-Z][A-Za-z]{3,19})(?=$|[\s.,!?—–-])"#
            guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
            return text[range].split(whereSeparator: \.isWhitespace).last.map(String.init)
        }
        guard let preferred = introducedName(title) else { return nil }
        let heard = Set(cues.prefix(20).compactMap(introducedName))
        let candidates = heard.filter { candidate in
            candidate.caseInsensitiveCompare(preferred) != .orderedSame
                && candidate.first == preferred.first
                && editDistance(candidate.lowercased(), preferred.lowercased()) <= 2
                && cues.lazy.filter { containsTerm(candidate, in: $0) }.prefix(2).count == 2
        }
        guard candidates.count == 1, let candidate = candidates.first else { return nil }
        return TitleSpelling(heard: candidate, preferred: preferred)
    }

    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let right = Array(rhs)
        var previous = Array(0...right.count)
        for (i, left) in lhs.enumerated() {
            var row = [i + 1]
            for (j, character) in right.enumerated() {
                row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (left == character ? 0 : 1)))
            }
            previous = row
        }
        return previous[right.count]
    }

    static func containsTerm(_ term: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        return text.range(of: #"(?<![A-Za-z0-9_])"# + escaped + #"(?![A-Za-z0-9_])"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Do not send the filename or full lines. Query at most four entity-shaped
    /// terms in one request. Wikipedia's article titles must match exactly.
    static func lookup(_ terms: [String], session: URLSession = lookupSession) async -> [Reference] {
        let candidates = queryTerms(terms)
        guard !candidates.isEmpty,
              var url = URLComponents(string: "https://en.wikipedia.org/w/api.php") else { return [] }
        url.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"),
            .init(name: "formatversion", value: "2"), .init(name: "prop", value: "langlinks|pageprops"),
            .init(name: "lllang", value: "zh"), .init(name: "ppprop", value: "disambiguation"),
            .init(name: "titles", value: candidates.joined(separator: "|")),
        ]
        guard let target = url.url else { return [] }
        var request = URLRequest(url: target, timeoutInterval: 2.5)
        request.setValue("ShandianSubtitles/1.0 (https://github.com/chenmozhe008/shandian-download)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 100_000 else { return [] }
        return references(from: data, requested: candidates)
    }

    private static let lookupSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 2.5
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func queryTerms(_ terms: [String]) -> [String] {
        let properPhrase = #"^(?:[A-Z][A-Za-z0-9]{1,18} ){1,3}[A-Z][A-Za-z0-9]{1,18}$"#
        let product = #"^[A-Z][a-z]{2,14}(?:[A-Z][A-Za-z0-9]{1,13}){1,2}$"#
        var seen: Set<String> = []
        var candidates: [String] = []
        for term in terms {
            guard term.count <= 48,
                  term.range(of: properPhrase, options: .regularExpression) != nil
                    || term.range(of: product, options: .regularExpression) != nil,
                  seen.insert(term.lowercased()).inserted
            else { continue }
            candidates.append(term)
            if candidates.count == 4 { break }
        }
        return candidates
    }

    static func references(from data: Data, requested: [String]) -> [Reference] {
        guard let pages = (try? JSONDecoder().decode(WikipediaResult.self, from: data))?.query?.pages else { return [] }
        return requested.compactMap { term in
            let exact = pages.filter { $0.ns == 0 && $0.title.caseInsensitiveCompare(term) == .orderedSame }
            guard exact.count == 1, let page = exact.first, let pageID = page.pageid, pageID > 0,
                  page.pageprops?["disambiguation"] == nil,
                  let label = page.langlinks?.first(where: { $0.lang == "zh" })?.title,
                  label.count <= 35, label.range(of: #"^[\p{Han}A-Za-z0-9（）·()・ ,—《》\-]+$"#, options: .regularExpression) != nil,
                  label.range(of: #"\p{Han}"#, options: .regularExpression) != nil,
                  !label.contains("消歧义"), !label.contains("消歧義")
            else { return nil }
            // Parenthetical qualifiers belong to article identity, not dialogue.
            let preferred = label.replacingOccurrences(of: #"\s*[（(][^()（）]+[）)]$"#,
                                                       with: "", options: .regularExpression)
            guard !preferred.isEmpty else { return nil }
            return Reference(original: term, preferred: preferred, pageID: pageID)
        }
    }
}
