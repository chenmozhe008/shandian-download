import Foundation

/// Detect a two-way inversion, not a missing translation. Keep all timing and source text intact.
enum SubtitleCueAlignment {
    typealias Cue = SubtitlePolisher.Cue
    private static let identifier = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\d_/])(?:[A-Z][A-Za-z0-9-]{2,}|[A-Z]{2}|\d{2,}(?:\.\d+)?%?)(?![A-Za-z0-9_-])"#
    )
    private static let technical: [(String, String)] = [
        ("scripts?", "脚本"), ("layouts?", "布局"), ("menus?", "菜单"), ("buttons?", "按钮"),
        ("batter(?:y|ies)", "电池"), ("databases?", "数据库"), ("files?", "文件"), ("folders?", "文件夹"),
        ("images?", "图像"), ("videos?", "视频"), ("browsers?", "浏览器"), ("compilers?", "编译器"),
        ("servers?", "服务器"), ("codebase", "代码库"), ("prompts?", "提示词"), ("tests?", "测试")
    ]

    private static func markers(_ text: String, source: Bool, technicalDemo: Bool) -> Set<String> {
        var values = Set(identifier.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        })
        if technicalDemo {
            for (term, translation) in technical {
                if source ? text.range(of: #"(?i)\b"# + term + #"\b"#, options: .regularExpression) != nil
                    : text.contains(translation) {
                    values.insert(translation)
                }
            }
        }
        return values
    }

    static func repair(_ cues: inout [Cue], sources: [String], genre: SubtitleGenre) {
        guard genre != .dialogue, sources.count == cues.count, cues.count > 1 else { return }
        let demo = genre == .tutorial
        let original = sources.map { markers($0, source: true, technicalDemo: demo) }
        let translated = cues.map { markers($0.text, source: false, technicalDemo: demo) }
        var corrected = -1
        for i in 1..<cues.count {
            let j = i - 1
            guard corrected != j, (0...180).contains(cues[i].startMs - cues[j].endMs),
                  [i, j].allSatisfy({ k in
                      cues[k].alignment == nil && !sources[k].contains(where: \.isNewline)
                      && sources[k].range(of: #"^\s*[-–—>]|https?://|[\[\]♪]"#, options: .regularExpression) == nil
                      && !cues[k].text.contains(where: \.isNewline) && SubtitleStyleStandard.isChinese(cues[k].text)
                      && translated[k].isDisjoint(with: original[k])
                  }) else { continue }
            let left = original[j].intersection(translated[i])
            let right = original[i].intersection(translated[j])
            // Two independent directions, at least one verbatim identifier or several matching terms.
            guard !left.isEmpty, !right.isEmpty,
                  left.count + right.count >= 3 || left.union(right).contains(where: { $0.first?.isASCII == true }) else { continue }
            let first = cues[j].text
            cues[j].text = cues[i].text
            cues[i].text = first
            corrected = i
        }
    }
}
