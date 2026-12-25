import Foundation

/// 闪电简中默认规范。参考 Netflix 简中指南，不等同平台交付认证。
enum SubtitleStyleStandard {
    static let chineseLineTarget = 16
    static let adultCharactersPerSecond = 9
    static let translationGuidance = "简中排版以每行 \(chineseLineTarget) 字、成年人每秒 \(adultCharactersPerSecond) 字为目标。可按语境意译或精简；不要为了达标删掉事实或改弱语气，不拆数字、专名与网址；按原格式返回，不自行改时间。并列可用顿号，逗号和句号改为空格。"

    /// Half-width units keep fractional lengths exact, including spaces and punctuation.
    static func halfUnits(_ text: String) -> Int {
        text.reduce(0) { $0 + ($1.isNewline ? 0 : ($1.isASCII ? 1 : 2)) }
    }

    static func visibleCount(_ text: String) -> Int {
        (halfUnits(text) + 1) / 2
    }

    static func isChinese(_ text: String) -> Bool {
        text.range(of: #"\p{Script=Han}"#, options: .regularExpression) != nil
    }

    /// 仅在已有可信断点可分为两行时调整。无安全断点、双人对白、长网址均留给终审提示。
    static func wrapChineseOnly(_ text: String) -> String {
        guard isChinese(text), !text.contains(where: \.isNewline), visibleCount(text) > chineseLineTarget else { return text }
        let choices = text.indices.compactMap { i -> (String, String)? in
            guard text[i].isWhitespace || "，；。？！".contains(text[i]) else { return nil }
            let split = text[i].isWhitespace ? i : text.index(after: i)
            let lhs = String(text[..<split]).trimmingCharacters(in: .whitespaces)
            let rhs = String(text[split...]).trimmingCharacters(in: .whitespaces)
            let a = visibleCount(lhs), b = visibleCount(rhs)
            guard (4...chineseLineTarget).contains(a), (4...chineseLineTarget).contains(b),
                  rhs.first.map({ !"，、；。？！：）】》".contains($0) }) == true,
                  lhs.last.map({ !"（【《".contains($0) }) == true,
                  lhs.range(of: #"\d$"#, options: .regularExpression) == nil else { return nil }
            return (lhs, rhs)
        }
        guard let choice = choices.min(by: { score($0) < score($1) }) else {
            return SubtitlePhraseLayout.chineseLines(text, target: chineseLineTarget) ?? text
        }
        return choice.0 + "\n" + choice.1
    }

    private static func score(_ pair: (String, String)) -> Int {
        let a = visibleCount(pair.0), b = visibleCount(pair.1)
        return abs(a - b) * 2 + (a > b ? 1 : 0)
    }

    static func exceedsLineTarget(_ text: String) -> Bool {
        guard isChinese(text) else { return false }
        let lines = text.split(whereSeparator: \.isNewline)
        return lines.count > 2 || lines.contains { visibleCount(String($0)) > chineseLineTarget }
    }
}
