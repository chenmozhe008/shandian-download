import Foundation

/// Inspects the bytes destined for the player, without changing line wrapping, sizes or timing.
enum SubtitleASSAudit {
    private static let scale = try! NSRegularExpression(pattern: #"\\fscx([0-9]+)"#)

    private static let pointSizeOverride = try! NSRegularExpression(pattern: #"\\fs(?:[+-]?[0-9]|(?=[}\\]))"#)

    static func reviewTimes(in content: String, expected: [SubtitlePolisher.Cue]) -> [Int] {
        let allLines = content.split(whereSeparator: \.isNewline)
        let rows = allLines.filter { $0.hasPrefix("Dialogue: ") }
        let playWidth = allLines.first { $0.hasPrefix("PlayResX: ") }.flatMap { Int($0.dropFirst("PlayResX: ".count)) }
        let compact = (playWidth ?? 1920) < 1080
        let topStyle = "Style: Default,PingFang SC,\(compact ? 40 : 70),"
        let bottomStyle = "Style: Secondary,Helvetica Neue,\(compact ? 27 : 44),"
        guard playWidth != nil, allLines.contains("WrapStyle: 2"),
              allLines.contains(where: { $0.hasPrefix(topStyle) }),
              allLines.contains(where: { $0.hasPrefix(bottomStyle) }),
              rows.count == expected.count else { return expected.first.map { [$0.startMs] } ?? [] }
        var needsReview: [Int] = []
        for (row, cue) in zip(rows, expected) {
            let columns = row.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard columns.count == 10,
                  columns[1] == SubtitlePolisher.formatASSTimestamp(cue.startMs),
                  columns[2] == SubtitlePolisher.formatASSTimestamp(max(cue.endMs, cue.startMs + 10)) else {
                needsReview.append(cue.startMs)
                continue
            }
            guard let second = cue.secondaryText, !second.isEmpty else { continue }
            let text = String(columns[9])
            // Width-driven line breaks are deliberate; the language switch
            // stays unique and both styles keep their original font geometry.
            let languages = text.components(separatedBy: #"\N{\rSecondary}"#)
            let distorted = scale.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { hit in
                guard let r = Range(hit.range(at: 1), in: text), let value = Int(text[r]) else { return false }
                return value != 100
            }
            if languages.count != 2 || text.components(separatedBy: #"\N"#).count > 2 || languages.contains(where: { text in
                let wrapped = text.components(separatedBy: #"\N"#)
                return wrapped.count > 2 || wrapped.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            })
                || distorted
                || pointSizeOverride.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                needsReview.append(cue.startMs)
            }
        }
        return needsReview
    }
}
