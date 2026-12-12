import Foundation

/// High-confidence signals used to shortlist a cue for review, never as replacements.
enum SubtitleReviewEvidence {
    private struct Term: Sendable {
        let english: String
        let accepted: [String]
    }

    private static let terms: [Term] = [
        .init(english: "fomalhaut", accepted: ["北落师门", "北落師門", "fomalhaut"]),
        .init(english: "grand theft auto", accepted: ["侠盗猎车手", "俠盜獵車手", "俠盜獵車", "grand theft auto", "gta"]),
        .init(english: "resident evil", accepted: ["生化危机", "生化危機", "恶灵古堡", "惡靈古堡", "resident evil"]),
    ]

    private static let qualifiers: [(pattern: String, accepted: [String])] = [
        (#"\b(?:up to|at most|no more than)\s+(?:\d|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b)"#,
         ["最多", "至多", "最高", "上限", "不超过", "高达", "多达", "可达", "能达", "多到", "顶多", "頂多", "不超過"]),
        (#"\b(?:at least|no less than)\s+(?:\d|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b)"#,
         ["至少", "最少", "不低于", "不低於", "不下于", "不下於", "起码", "起碼", "以上", "逾"]),
        (#"\b(?:by|in|during|before|through)\s+(?:the\s+)?summer\s+of\b"#, ["夏"]),
    ]

    static func flags(sources: [String], translations: [String]) -> [Bool] {
        let normalized = sources.map(normalize)
        return zip(sources.indices, translations).map { index, translation in
            let source = sources[index].lowercased()
            let target = translation.lowercased()
            if qualifiers.contains(where: {
                source.range(of: $0.pattern, options: .regularExpression) != nil &&
                    !$0.accepted.contains(where: target.contains)
            }) { return true }

            let hasQuestionTransition = source.range(
                of: #"\b(?:it|him|her)[,.]?\s+did you (?:notice|see|hear|know|think)\b"#,
                options: .regularExpression
            ) != nil
            if hasQuestionTransition, target.range(of: #"[它他她]你(?:注意到|看到|听到|知道|觉得|有没有)"#,
                                                 options: .regularExpression) != nil { return true }

            let own = normalized[index]
            let previous = index > 0 ? normalized[index - 1] : ""
            let next = index + 1 < sources.count ? normalized[index + 1] : ""
            return terms.contains { term in
                let carriesTerm = has(term.english, in: own)
                    || (has(term.english, in: previous + " " + own) && !has(term.english, in: previous))
                let nextHasTerm = has(term.english, in: next)
                let mentionsTerm = term.accepted.contains {
                    $0 == "gta" ? has("gta", in: normalize(target)) : target.contains($0)
                }
                return (carriesTerm && !mentionsTerm) || (!carriesTerm && nextHasTerm && mentionsTerm)
            }
        }
    }

    static func glossary(source: String, previous: String?) -> [String] {
        let current = normalize(source)
        let before = normalize(previous ?? "")
        let properNames: [String] = terms.compactMap { term in
            let present = has(term.english, in: current)
                || (has(term.english, in: before + " " + current) && !has(term.english, in: before))
            guard present, let preferred = term.accepted.first else { return nil }
            return "\(term.english) = \(preferred)"
        }
        let termsForQualifiers: [(String, String)] = [
            ("up to", "最多（数量上限，不是固定数量）"),
            ("at most", "至多"),
            ("no more than", "不超过"),
            ("at least", "至少"),
            ("no less than", "不少于"),
            ("summer", "夏季"),
        ]
        let isQualified = qualifiers.contains { source.lowercased().range(of: $0.pattern, options: .regularExpression) != nil }
        guard isQualified else { return properNames }
        return properNames + termsForQualifiers.compactMap { phrase, translation in
            has(phrase, in: current) ? "\(phrase) = \(translation)" : nil
        }
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func has(_ phrase: String, in text: String) -> Bool {
        (" " + text + " ").contains(" " + phrase + " ")
    }
}
