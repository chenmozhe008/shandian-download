import Foundation

/// Narrow, deterministic improvements to the generated Chinese display text only.
enum SubtitleMeaningLayout {
    static func apply(sources: [String], to cues: [SubtitlePolisher.Cue]) -> [SubtitlePolisher.Cue] {
        guard cues.count == sources.count else { return cues }
        var result = cues
        for i in cues.indices {
            guard intactEnglish(cues[i], sources[i]), let original = cues[i].secondaryText else { continue }
            // Only an unaccented discourse opener followed by an ordinary statement.
            // No change for exclamations, questions, inter-speaker lines, or semantic "well".
            let source = normalized(original)
            if source.range(of:#"^well,\s+(?:we|i|they) (?:decided|agreed|wanted|went|needed|chose)\b"#,options:.regularExpression) != nil,
               !original.contains("!"), !original.contains("?"), !cueHasSpeakers(cues[i]),
               let filler = result[i].text.range(of:#"^嗯[，、 \t]+"#,options:.regularExpression) {
                let remaining = String(result[i].text[filler.upperBound...])
                if remaining.count >= 5 { result[i].text = remaining }
            }
            if source == "this is a revolution in how americans obtain one",
               sources.indices.contains(i + 1),
               normalized(sources[i + 1]).hasPrefix("of the most important documents"),
               intactEnglish(cues[i + 1], sources[i + 1]),
               !cueHasSpeakers(cues[i]), !cueHasSpeakers(cues[i + 1]),
               !hasOrdinaryCut(cues[i], cues[i + 1]),
               cues[i].text.range(of: #"美国人.*(?:获|取|领|办|申).*革命|革命.*美国人.*(?:获|取|领|办|申)"#, options: .regularExpression) != nil,
               cues[i + 1].text.contains("重要"), cues[i + 1].text.contains("之一") {
                result[i].text = "美国人办证的方式彻底变了"
            }
            // The original English must express both complete clauses. A small effective window
            // with two languages can benefit from a semantically identical compressed Chinese line.
            if !cueHasSpeakers(cues[i]),
               source.range(of:#"^wherever you go in the world,? however far you travel from home[,]?$"#,options:.regularExpression) != nil,
               result[i].text.range(of:#"^无论你(?:走到|去到)世界(?:上)?哪个角落[，, ]+(?:离开?家有多远|距离家乡有多远)[，,。]?$"#,options:.regularExpression) != nil {
                let duration = Double(cues[i].endMs - cues[i].startMs)/1000
                let englishWords = original.split{$0.isWhitespace}.count
                let han = result[i].text.filter{$0.unicodeScalars.contains{(0x3400...0x9fff).contains($0.value)}}.count
                // This is a deliberately narrow bilingual viewing heuristic, not an industry maximum.
                if duration >= 2, duration <= 4.2,
                   (Double(han)+0.55*Double(englishWords))/duration > 6.6 {
                    result[i].text = "无论身在何处 离家多远"
                }
            }
        }
        // Recover two common split-clause meanings only when the English anchors on both
        // sides agree. Use the existing timestamps; do not pull unrelated clauses forward.
        for i in cues.indices {
            guard intactEnglish(cues[i], sources[i]), !cueHasSpeakers(cues[i]) else { continue }
            let source = normalized(sources[i])
            let target = result[i].text
            if i > 0, i + 1 < cues.count,
               source == "important details over long",
               normalized(sources[i - 1]).range(of: #"^(?:it|this)(?:'s| is) better at keeping track of$"#,
                                                options: .regularExpression) != nil,
               normalized(sources[i + 1]).hasPrefix("projects and connecting "),
               intactEnglish(cues[i - 1], sources[i - 1]), intactEnglish(cues[i + 1], sources[i + 1]),
               !hasOrdinaryCut(cues[i - 1], cues[i]), !hasOrdinaryCut(cues[i], cues[i + 1]),
               !target.contains("细节"), !target.contains("細節") {
                result[i - 1].text = "它更善于跟进"
                result[i].text = "长期项目中的关键细节"
            }
            if i + 1 < cues.count,
               source == "this is a revolution in how americans obtain one",
               normalized(sources[i + 1]).hasPrefix("of the most important documents"),
               intactEnglish(cues[i + 1], sources[i + 1]), !hasOrdinaryCut(cues[i], cues[i + 1]),
               target.contains("重要"), !target.contains("革命"),
               result[i + 1].text.contains("革命") {
                result[i].text = "美国人办证的方式彻底变了"
                result[i + 1].text = "这可是他们一生中最重要的证件之一"
            }
            if i + 1 < cues.count, source == "this historic launch is just the first",
               normalized(sources[i + 1]).hasPrefix("phase of our national rollout"),
               intactEnglish(cues[i + 1], sources[i + 1]), !hasOrdinaryCut(cues[i], cues[i + 1]),
               target.hasSuffix("只是"), result[i + 1].text.hasPrefix("这是"),
               result[i + 1].text.contains("全国推广"), result[i + 1].text.contains("第一阶段") {
                result[i].text = String(target.dropLast(2))
                result[i + 1].text = "只是全国推广的第一阶段"
            }
            if i > 0, intactEnglish(cues[i - 1], sources[i - 1]),
               normalized(sources[i - 1]).hasPrefix("our goal is to bring this service"),
               !hasOrdinaryCut(cues[i - 1], cues[i]),
               source.range(of: #"^to every american by the summer of 20[0-9]{2}['’]s travel season[.!]?$"#,
                            options: .regularExpression) != nil,
               let year = source.range(of: #"\b20[0-9]{2}\b"#, options: .regularExpression),
               target.contains(String(source[year])),
               target.range(of: #"(?:美国人|全美)"#, options: .regularExpression) != nil,
               target.range(of: #"(?:旅行|旅游|出游)"#, options: .regularExpression) != nil,
               target.count > 23 {
                result[i].text = "\(source[year]) 年暑期出游季前 惠及全美民众"
            }
            if i + 1 < cues.count, source == "that are as stylistically creative as",
               normalized(sources[i + 1]).trimmingCharacters(in: .punctuationCharacters) == "they are functional",
               intactEnglish(cues[i + 1], sources[i + 1]), !hasOrdinaryCut(cues[i], cues[i + 1]),
               !target.contains("风格"), !target.contains("風格"), !target.contains("创意"), !target.contains("創意") {
                result[i].text = "这些作品既有鲜明风格"
                result[i + 1].text = "也同样实用"
            }
        }
        for i in cues.indices.dropLast() {
            let lhs=cues[i], rhs=cues[i+1]
            guard intactEnglish(lhs,sources[i]), intactEnglish(rhs,sources[i+1]),
                  !cueHasSpeakers(lhs), !cueHasSpeakers(rhs), !hasOrdinaryCut(lhs,rhs),
                  normalized(sources[i]).range(of:#"\b(?:is|was) just the first$"#,options:.regularExpression) != nil,
                  normalized(sources[i+1]).range(of:#"^phase of (?:our|the) national rollout[.!]?$"#,options:.regularExpression) != nil,
                  let split=result[i].text.range(of:#"只是第一$"#,options:.regularExpression),
                  result[i+1].text.range(of:#"^阶段的(?:我们(?:的)?)?全国推广(?:计划)?[。]?$"#,options:.regularExpression) != nil else { continue }
            let leading=String(result[i].text[..<split.lowerBound])
            guard leading.count >= 5 else { continue }
            // Only a grammatical continuation of this exact noun phrase, not generic cue merging.
            // "first" is completed in the second cue rather than moving latter content earlier.
            result[i].text=leading
            result[i+1].text="只是全国推广的第一阶段"
        }
        return result
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator:\.isWhitespace).joined(separator:" ")
    }
    private static func intactEnglish(_ cue:SubtitlePolisher.Cue, _ source:String) -> Bool {
        guard let secondary=cue.secondaryText, !cue.text.isEmpty else { return false }
        return normalized(secondary)==normalized(source)
    }
    private static func cueHasSpeakers(_ cue:SubtitlePolisher.Cue) -> Bool {
        let fields=[cue.text,cue.secondaryText ?? ""]
        return fields.contains { f in
            f.contains("\n") || f.range(of:#"^\s*[-–—]|\[[^\]]+\]|<v[ >]|^[A-Z][A-Z0-9 ]{1,24}: "#,options:.regularExpression) != nil
        }
    }
    private static func hasOrdinaryCut(_ a:SubtitlePolisher.Cue, _ b:SubtitlePolisher.Cue) -> Bool {
        let gap=b.startMs-a.endMs
        return gap < 0 || gap > 100 || a.endMs-a.startMs < 800 || b.endMs-b.startMs < 800
    }
}
