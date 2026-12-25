import Foundation

/// Advisory only. Does not modify the subtitle, task status, protection settings or completion sound.
enum SubtitleExportCaution {
    static func appending(to message: String, sources: [String], cues: [SubtitlePolisher.Cue], renderTimes: [Int] = [], details: Bool = false) -> String {
        guard sources.count == cues.count else { return message }
        var times = Set(renderTimes)
        for (source,cue) in zip(sources,cues) where needsReview(source:source,target:cue.text) || readingTooFast(cue) || SubtitleStyleStandard.exceedsLineTarget(cue.text) {
            times.insert(cue.startMs)
        }
        var semantic = Set<Int>()
        if details {
            let flags = SubtitleReviewEvidence.flags(sources: sources, translations: cues.map(\.text))
            for i in cues.indices where flags[i] || needsReview(source: sources[i], target: cues[i].text) {
                semantic.insert(cues[i].startMs)
            }
            times.formUnion(semantic)
        }
        guard !times.isEmpty else { return message }
        let note = message + " · " + L("建议核对字幕")
        guard details else { return note }
        // Keep the first line of the task list small. Its existing hover text carries the details.
        let samples = (semantic.sorted() + times.subtracting(semantic).sorted()).prefix(3).map {
            SubtitlePolisher.formatSRTTimestamp($0).prefix(8)
        }
        let description = semantic.isEmpty ? L("阅读速度或排版") : L("译意或数字优先")
        return note + "\n" + description + " · \(times.count) · " + samples.joined(separator: " / ")
    }

    /// 清掉已保存的旧版提示的时间点，不截掉其他结果文字或进度。
    static func compactDisplay(_ message: String) -> String {
        let timing = #"(?:\d{1,3}:)?\d{1,3}:\d{2}(?:、(?:\d{1,3}:)?\d{1,3}:\d{2}){0,2}"#
        let legacy = #"(?i)(?:建议核对字幕\s+"# + timing + #"(?:\s+等\s+\d+\s+处)?|Check captions at\s+"#
            + timing + #"(?:\s+\(\d+ places\))?)\s*$"#
        guard let old = message.range(of: legacy, options: .regularExpression) else { return message }
        return message.replacingCharacters(in: old, with: L("建议核对字幕"))
    }

    static func readingTooFast(_ cue: SubtitlePolisher.Cue) -> Bool {
        guard cue.endMs > cue.startMs, SubtitleStyleStandard.isChinese(cue.text) else { return false }
        return SubtitleStyleStandard.halfUnits(cue.text) * 500
            > SubtitleStyleStandard.adultCharactersPerSecond * (cue.endMs - cue.startMs)
    }

    static func needsReview(source: String, target: String) -> Bool {
        guard source != target, !target.isEmpty else { return false }
        if SubtitleSpokenURL.needsAddressCheck(source: source, target: target) { return true }
        let srcAmounts=amounts(source), outAmounts=amounts(target)
        if !srcAmounts.isEmpty, srcAmounts.count == outAmounts.count, srcAmounts.sorted() != outAmounts.sorted() { return true }
        let src=measurements(source,englishUnit), out=measurements(target,chineseUnit)
        guard !src.isEmpty, src.count == out.count,
              src.map(\.dimension).sorted()==out.map(\.dimension).sorted() else { return false }
        let values=src.map(\.standard), output=out.map(\.standard)
        if values.sorted() != output.sorted() { return true }
        return values != output && source.range(of:#"(?i)\bnot\b"#,options:.regularExpression) != nil && target.contains("不是")
    }

    private static let monetary=try! NSRegularExpression(pattern:#"(?<![A-Za-z0-9_.])([$€£])\s*((?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?)[ \t]*([万萬千亿億])?"#)
    private static let englishUnit=try! NSRegularExpression(pattern:#"(?i)\b([0-9]+(?:\.[0-9]+)?)\s*(micrograms?|milligrams?|kilograms?|grams?|milliliters?|liters?|mcg|mg|kg|g|ml|l)\b"#)
    private static let chineseUnit=try! NSRegularExpression(pattern:#"(?i)(?<![0-9.])([0-9]+(?:\.[0-9]+)?)\s*(微克|毫克|毫升|千克|公斤|克|毫升|升|mcg|mg|kg|g|ml|l)(?![a-z])"#)
    private static let units: [String:(String,Decimal)] = [
        "microgram":("mass",1),"micrograms":("mass",1),"微克":("mass",1),"mcg":("mass",1),
        "milligram":("mass",1000),"milligrams":("mass",1000),"毫克":("mass",1000),"mg":("mass",1000),
        "gram":("mass",1_000_000),"grams":("mass",1_000_000),"克":("mass",1_000_000),"g":("mass",1_000_000),
        "kilogram":("mass",1_000_000_000),"kilograms":("mass",1_000_000_000),"公斤":("mass",1_000_000_000),"千克":("mass",1_000_000_000),"kg":("mass",1_000_000_000),
        "milliliter":("volume",1),"milliliters":("volume",1),"毫升":("volume",1),"ml":("volume",1),
        "liter":("volume",1000),"liters":("volume",1000),"升":("volume",1000),"l":("volume",1000)]
    private static let scales:[String:Decimal] = ["万":10_000,"萬":10_000,"千":1000,"亿":100_000_000,"億":100_000_000]
    private static func captures(_ regex:NSRegularExpression,_ x:String)->[[String]] {
        regex.matches(in:x,range:NSRange(x.startIndex...,in:x)).map { m in
            (1..<m.numberOfRanges).map { i in Range(m.range(at:i),in:x).map{String(x[$0])} ?? "" }
        }
    }
    private static func amounts(_ x:String)->[String] {
        guard x.contains("$") || x.contains("€") || x.contains("£") else { return [] }
        return captures(monetary,x).compactMap { a in
            guard let d=Decimal(string:a[1].replacingOccurrences(of:",",with:""),locale:Locale(identifier:"en_US_POSIX")) else { return nil }
            return a[0]+NSDecimalNumber(decimal:d*(scales[a[2]] ?? 1)).stringValue
        }
    }
    private static func measurements(_ x:String,_ extraction:NSRegularExpression)->[(dimension:String,standard:String)] {
        guard x.utf8.contains(where:{(48...57).contains($0)}) else { return [] }
        return captures(extraction,x).compactMap { a in
            guard let d=Decimal(string:a[0],locale:Locale(identifier:"en_US_POSIX")),let unit=units[a[1].lowercased()] else { return nil }
            return (unit.0,unit.0+":"+NSDecimalNumber(decimal:d*unit.1).stringValue)
        }
    }
}
