import Foundation

enum SubtitleComparison {
    private static let comparison = try! NSRegularExpression(
        pattern: #"(?i)\b\d+(?:\.\d+)?\s*%\s+(less|fewer|more)\b"#
    )
    private static let fragment = try! NSRegularExpression(
        pattern: #"^(?i:(almost|nearly|about|approximately)\s+)?(\d+(?:\.\d+)?)\s*%\s+(less|fewer|more)\s+([A-Z][A-Za-z0-9-]{1,18})[.!]?$"#
    )
    static func missingDirection(source: String, target: String) -> Bool {
        guard source.contains("%"),
              let match = comparison.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let word = Range(match.range(at: 1), in: source) else { return false }
        let increase = source[word].lowercased() == "more"
        let accepted = increase ? ["增", "多", "提高", "提升", "高出", "上升", "上涨", "扩充", "加了", "升至"]
            : ["减", "少", "低", "降", "节省", "缩短", "省下", "缩减", "节约", "下跌", "压缩"]
        return !accepted.contains(where: target.contains)
    }

    /// Only a standalone comparative fragment with the exact same number, qualifier and
    /// unambiguous Latin identifier may be repaired without asking the model.
    static func restoreDirection(_ target: String, source: String) -> String {
        guard source.contains("%"),
              let hit = fragment.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) else { return target }
        func part(_ index: Int) -> String {
            Range(hit.range(at: index), in: source).map { String(source[$0]) } ?? ""
        }
        let noun = part(4)
        guard noun.filter(\.isUppercase).count >= 2 else { return target }
        let qualifier: String
        switch part(1).lowercased() {
        case "almost", "nearly": qualifier = "近"
        case "about", "approximately": qualifier = "约"
        default: qualifier = ""
        }
        let amount = part(2) + "%"
        let compact = target.filter { !$0.isWhitespace }.replacingOccurrences(of: "％", with: "%")
        let suffix = String(compact.dropFirst((qualifier + amount + "的").count))
        guard compact == qualifier + amount + "的" + suffix,
              [noun, noun + "代码", noun + "文件", noun + "数据"].contains(suffix) else { return target }
        let label = noun + (suffix == noun ? "" : " " + suffix.dropFirst(noun.count))
        let verb = part(3) == "more" ? "增加了" : "减少了"
        return label + verb + qualifier + " " + amount
    }
}
