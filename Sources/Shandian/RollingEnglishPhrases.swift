import Foundation

/// Rolling SRT often displays several consecutive, non-repeated fragments at once.
/// Join only demonstrated continuations before translation; both languages
/// then use the same original speech window. Leave ordinary tracks alone.
enum RollingEnglishPhrases {
    /// A model can leak its own command suffix into plain translation.
    /// Keep it if it was actually spoken as part of the source.
    static func cleanModelControlSuffix(_ output: String, source: String) -> String {
        var value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        for token in ["/no/translate", "/no_think", "/think", "/不思考", "/no think"] {
            guard !source.localizedCaseInsensitiveContains(token),
                  value.lowercased().hasSuffix(" " + token) else { continue }
            value.removeLast(token.count + 1)
            return value.trimmingCharacters(in: .whitespaces)
        }
        return value
    }

    static func join(_ cleaned: [SubtitlePolisher.Cue], original: [SubtitlePolisher.Cue]) -> (cues: [SubtitlePolisher.Cue], didJoin: Bool) {
        guard original.count >= 6, cleaned.count >= 4 else { return (cleaned, false) }
        var overlappingStarts = Set<Int>()
        for (a, b) in zip(original, original.dropFirst()) {
            guard (a.alignment ?? 2) == 2, (b.alignment ?? 2) == 2,
                  b.startMs > a.startMs, a.endMs - b.startMs >= 650 else { continue }
            overlappingStarts.insert(a.startMs)
        }
        guard overlappingStarts.count >= 5, overlappingStarts.count * 2 >= original.count - 1 else {
            return (cleaned, false)
        }

        let hardStop = try! NSRegularExpression(pattern: #"[.!?…][”’"')\]]*$"#)
        let initials = try! NSRegularExpression(pattern: #"(?i)(?:\b(?:mr|mrs|ms|dr|prof|st|vs|etc)\.|\b[A-Z]\.)$"#)
        let speaker = try! NSRegularExpression(pattern: #"(?m)^\s*(?:[-–—>]|\[[^]]+\]|[\p{Lu}][\p{Lu} .'-]{1,24}:)"#)
        func matches(_ re: NSRegularExpression, _ value: String) -> Bool {
            re.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        func plain(_ cue: SubtitlePolisher.Cue) -> Bool {
            (cue.alignment ?? 2) == 2 && cue.secondaryText == nil
            && !cue.text.contains("\n") && !matches(speaker, cue.text)
        }
        func endsSentence(_ text: String) -> Bool { matches(hardStop, text) && !matches(initials, text) }

        var result: [SubtitlePolisher.Cue] = []
        var joined = false
        for (i, cue) in cleaned.enumerated() {
            if i > 0, let previous = result.last,
               plain(cleaned[i - 1]), plain(cue), plain(previous),
               overlappingStarts.contains(cleaned[i - 1].startMs),
               cue.startMs > previous.startMs,
               (0...180).contains(cue.startMs - previous.endMs),
               !endsSentence(previous.text),
               cue.endMs - previous.startMs <= 13_400,
               previous.text.count + 1 + cue.text.count <= 224 {
                result[result.count - 1].text += " " + cue.text
                result[result.count - 1].endMs = cue.endMs
                joined = true
            } else {
                result.append(cue)
            }
        }
        return (result, joined)
    }
}
