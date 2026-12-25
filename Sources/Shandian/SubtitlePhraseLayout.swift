import Foundation
import CoreText
import NaturalLanguage

/// 仅处理不重叠的英文碎片轨。合并使用原有首尾时间，不按字数估算新时间。
enum SubtitlePhraseLayout {
    typealias Cue = SubtitlePolisher.Cue

    static func joinFragments(_ input: [Cue], presentationWidth: Int, cuts: Set<Int> = [], frameMs: Int = 40) -> [Cue] {
        guard input.count >= 12, presentationWidth >= 1400,
              input.allSatisfy({ $0.endMs > $0.startMs }),
              zip(input, input.dropFirst()).allSatisfy({ $0.endMs <= $1.startMs }) else { return input }
        let short = input.filter { $0.endMs - $0.startMs <= 2000 && $0.text.count <= 48 }
        guard short.count * 2 >= input.count else { return input }
        let blocked = input.map {
            $0.alignment != nil || $0.secondaryText != nil || $0.text.contains(where: \.isNewline)
                || $0.text.range(of: #"^\s*[-–—>♪]|[\[\]<>【】]|[:：]|https?://|www\."#, options: .regularExpression) != nil
        }
        func mayJoin(_ i: Int) -> Bool {
            guard i > 0, !blocked[i-1], !blocked[i] else { return false }
            let l = input[i-1], r = input[i]
            guard r.startMs - l.endMs <= min(180, max(80, frameMs * 4)),
                  !r.text.contains(where: \.isNumber), !r.text.contains("/"),
                  r.text.range(of: #"(?i)\b(?:never|without|unless|except|not|cannot|instead)\b"#, options: .regularExpression) == nil, let last = l.text.last, let first = r.text.first,
                  !".?!…;”\"".contains(last), first.isLowercase else { return false }
            return true
        }
        let continuation = input.indices.map(mayJoin)
        guard continuation.filter({ $0 }).count * 3 >= input.count else { return input }

        // 动态规划。优先消除短闪，逗号比词组内部更适合换屏，避免拼出长段落。
        let font = CTFontCreateWithName("Helvetica Neue" as CFString, 44, nil)
        let width = Double(min(1640, presentationWidth - 144))
        var costs = Array(repeating: Double.infinity, count: input.count + 1)
        var next = Array(repeating: 0, count: input.count)
        costs[input.count] = 0
        for i in input.indices.reversed() {
            var text = ""
            for j in i..<min(input.count, i + 3) {
                let duration = input[j].endMs - input[i].startMs
                if j > i && (!continuation[j] || cuts.contains(input[j].startMs) || duration > 4800) { break }
                text += (j == i ? "" : " ") + input[j].text
                if j > i && (text.count > 56 || measured(text, font: font) > width * 0.94) { break }
                let length = Double(text.count)
                var score = 1.0 + abs(Double(duration) - 2600) / 1700.0
                if duration < 1450 { score += 1.8 }
                score += max(0, length - 42) / 8
                if j + 1 < input.count && continuation[j+1] && !input[j].text.hasSuffix(",") {
                    score += 1.6
                    // Keep a relative clause with its noun when either break is possible.
                    if input[j+1].text.range(of: #"^(?:that|which|who|whose)\s"#, options: .regularExpression) != nil {
                        score += 2.5
                    }
                }
                if score + costs[j+1] < costs[i] {
                    next[i] = j + 1
                    costs[i] = score + costs[j+1]
                }
            }
        }
        var result: [Cue] = []
        var i = 0
        while i < input.count {
            let end = next[i]
            guard end > i else { return input }
            var cue = input[i]
            cue.text = input[i..<end].map(\.text).joined(separator: " ")
            cue.endMs = input[end-1].endMs
            result.append(cue)
            i = end
        }
        return result
    }

    static func chineseLines(_ text: String, target: Int) -> String? {
        let font = CTFontCreateWithName("PingFang SC" as CFString, 40, nil)
        return balanced(text, font: font, width: target * 40)?.joined(separator: "\n")
    }

    static func measured(_ text: String, font: CTFont) -> Double {
        let a = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(a), nil, nil, nil)
    }

    /// 只在原字号可排成两行时介入。保留字词和标点，保护链接、数字单位及英文复合专名。
    static func balanced(_ text: String, font: CTFont, width: Int) -> [String]? {
        guard text.count <= 240, text.count >= 6, !text.contains("  /  "),
              !text.contains(where: \.isNewline), !text.contains("://"), !text.lowercased().contains("www.") else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        if SubtitleStyleStandard.isChinese(text) { tokenizer.setLanguage(.simplifiedChinese) }
        tokenizer.string = text
        let tokens = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        var best: (score: Double, lines: [String])?
        for token in tokens.dropFirst() {
            let i = token.lowerBound
            let left = String(text[..<i]).trimmingCharacters(in: .whitespaces)
            let right = String(text[i...]).trimmingCharacters(in: .whitespaces)
            guard left.count >= 3, right.count >= 3, let end = left.last, let begin = right.first,
                  !"《“【（(-/·".contains(end), !"的了着过吗吧呀呢和及、，。！？：》】）".contains(begin) else { continue }
            let spaced = text[text.index(before: i)].isWhitespace
            if !spaced && end.isASCII && begin.isASCII { continue }
            if end.isNumber && (begin.isNumber || "年月日时分秒倍万亿个千米元%".contains(begin) || begin.isASCII) { continue }
            let lastWord = left.split(separator: " ").last ?? ""
            if lastWord.first?.isUppercase == true && lastWord.last?.isLetter == true && begin.isUppercase { continue }
            let a = measured(left, font: font), b = measured(right, font: font)
            guard max(a,b) <= Double(width), min(a,b) >= Double(width) * 0.24 else { continue }
            var score = abs(a-b) / Double(width)
            if "，。？！；,.;!?".contains(end) { score -= 0.36 }
            if spaced && !end.isASCII { score -= 0.25 }
            if ["a","an","the","to","of","in","on","with"].contains(lastWord.lowercased()) { score += 0.45 }
            if score < (best?.score ?? .infinity) { best = (score, [left, right]) }
        }
        return best?.lines
    }
}
