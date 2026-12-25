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

    // 只识别独立的斜杠命令，避开网址、文件路径、日期和普通斜杠。
    private static let commandPattern = try! NSRegularExpression(
        pattern: #"(?<!\S)/[a-zA-Z][a-zA-Z0-9_-]{1,30}(?=$|[\s,;:!?]|\.(?:\s|$))"#
    )
    static func commands(in source: String) -> [String] {
        commandPattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            Range($0.range, in: source).map { String(source[$0]) }
        }
    }

    static func restoreCommand(_ target: String, source: String) -> String {
        let tokens = commands(in: source)
        guard tokens.count == 1, let command = tokens.first, !target.contains(command) else { return target }
        let name = String(command.dropFirst())
        guard !SubtitleTerminology.containsTerm(name, in: source.replacingOccurrences(of: command, with: "")) else { return target }
        let pattern = #"(?<![A-Za-z0-9_./-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z0-9_/-])"#
        guard let range = target.range(of: pattern, options: .regularExpression),
              !target.contains("://"), !target.contains("@"),
              target[range.upperBound...].range(of: pattern, options: .regularExpression) == nil else { return target }
        return target.replacingCharacters(in: range, with: command)
    }

    /// Significant figures absent from the target. Exclude ordinary spelled-out small numbers
    /// and scaled quantities that legitimately change units in Chinese.
    private static let preciseFigure = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:\d+(?:\.\d+)?%|\d+\.\d+|\d{2,})(?![A-Za-z0-9])"#
    )
    static func missingFigures(in target: String, source: String) -> Set<String> {
        guard source.contains(where: \.isNumber),
              target.range(of: #"\d\s*[千百萬万亿億]|百分之|[零一二三四五六七八九十]{2}"#, options: .regularExpression) == nil else { return [] }
        let normalized = target.replacingOccurrences(of: "％", with: "%").replacingOccurrences(of: " %", with: "%")
        func matches(_ text: String) -> Set<String> {
            let text = text.replacingOccurrences(of: #"(?<=\d),(?=\d{3}(?!\d))"#, with: "", options: .regularExpression)
            return Set(preciseFigure.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range, in: text).map { String(text[$0]) }
            })
        }
        // In "10 to 15%" both endpoints can carry the percent sign in Chinese.
        let range = source.replacingOccurrences(of: #"(\d+)\s*(?:to|[-–])\s*(\d+)%"#, with: "$1% to $2%", options: .regularExpression)
        let expanded = normalized.replacingOccurrences(of: #"(\d+)\s*(?:到|至|[-–])\s*(\d+)%"#, with: "$1% 到 $2%", options: .regularExpression)
        return matches(range).subtracting(matches(expanded))
    }

    static func repeatedTail(previous: String, current: String) -> Bool {
        let n = min(24, previous.count, current.count)
        guard n >= 4 else { return false }
        return (4...n).contains { length in
            let tail = previous.suffix(length)
            return tail == current.prefix(length) && (length >= 7 || tail.allSatisfy { !$0.isASCII })
        }
    }

    static func flags(sources: [String], translations: [String]) -> [Bool] {
        let normalized = sources.map(normalize)
        return zip(sources.indices, translations).map { index, translation in
            let source = sources[index].lowercased()
            let target = translation.lowercased()
            if !missingFigures(in: target, source: source).isEmpty ||
                SubtitleComparison.missingDirection(source: source, target: target) { return true }
            if index > 0, normalized[index] != normalized[index - 1],
               !normalized[index].isEmpty, !normalized[index-1].isEmpty,
               !normalized[index].hasPrefix(normalized[index-1]), !normalized[index-1].hasSuffix(normalized[index]),
               repeatedTail(previous: normalize(translations[index - 1]).replacingOccurrences(of: " ", with: ""), current: normalize(target).replacingOccurrences(of: " ", with: "")) {
                return true
            }
            if commands(in: sources[index]).contains(where: { command in
                let pattern = NSRegularExpression.escapedPattern(for: command) + #"(?![a-zA-Z0-9_-])"#
                return translation.range(of: pattern, options: .regularExpression) == nil
            }) { return true }
            if source.range(of: #"\bwithout\s+(?:dropping|removing|skipping)\s+(?:a single|any)\s+tests?\b"#, options: .regularExpression) != nil,
               target.contains("失败") || target.contains("通过") || target.contains("降低") { return true }
            if source.range(of: #"\bwithout\s+(?:dropping|removing|deleting|losing|skipping)\s+(?:a single|any)\b"#,
                            options: .regularExpression) != nil,
               !["不", "没", "无", "未", "保留", "全都", "照常", "完整", "照旧", "照跑", "全在", "全数", "零"].contains(where: target.contains) {
                return true
            }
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
